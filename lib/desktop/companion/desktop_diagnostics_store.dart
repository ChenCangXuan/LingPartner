import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show Digest, sha256;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../remote/partner_link/partner_diagnostics_payload.dart';
import '../../core/diagnostics/diagnostic_event.dart';

/// 仅落盘严格结构化诊断的电脑端仓储。目录独立于对话同步与全部资料库，
/// 路径只由本地安装环境、版本通道和匿名设备标记派生，不接受手机侧路径。
final class DesktopDiagnosticsStore {
  DesktopDiagnosticsStore({required this.channel, String? localAppData})
    : _localAppData =
          localAppData ?? Platform.environment['LOCALAPPDATA']?.trim() ?? '';

  final String channel;
  final String _localAppData;

  static final RegExp _id = RegExp(r'^[0-9a-f]{32}$');
  static const _safe = <String>{'personal', 'community'};

  /// 设备短匿名标记：配对会话与设备标识的摘要前 16 位，不含账号或设备名。
  static String deviceTag({
    required String session,
    required String peerDeviceId,
  }) => sha256
      .convert(utf8.encode('diagnostics:$session:$peerDeviceId'))
      .toString()
      .substring(0, 16);

  Directory _root({required String session, required String peerDeviceId}) {
    if (!_safe.contains(channel) ||
        _localAppData.isEmpty ||
        p.isAbsolute(_localAppData) == false ||
        _localAppData.contains(RegExp(r'[\x00-\x1f]'))) {
      throw const FileSystemException('诊断存储位置不可用');
    }
    final tag = deviceTag(session: session, peerDeviceId: peerDeviceId);
    final phones = Directory(
      p.join(
        _localAppData,
        channel == 'personal' ? 'LingPartner' : 'LingPartnerCommunity',
        'diagnostics',
        'phones',
      ),
    );
    final resolved = p.normalize(p.join(phones.path, tag));
    if (!p.isWithin(p.normalize(phones.path), resolved) ||
        p.dirname(resolved) != p.normalize(phones.path) ||
        p.basename(resolved) != tag) {
      throw const FileSystemException('诊断存储路径越界');
    }
    return Directory(resolved);
  }

  /// 校验并原子保存一包诊断。已有相同编号且内容一致时直接返回成功；
  /// 相同编号但内容冲突时拒绝，绝不覆盖。
  Future<String> save({
    required String session,
    required String peerDeviceId,
    required String id,
    required String payload,
  }) async {
    if (!_id.hasMatch(id)) {
      throw const FormatException('诊断编号格式有误');
    }
    final normalized = PartnerDiagnosticsPayload.parse(
      payload,
      id: id,
    ).canonical;
    final bytes = utf8.encode(normalized);
    if (bytes.length > PartnerDiagnosticsPayload.maxBytes) {
      throw const FormatException('诊断包过大');
    }
    final root = _root(session: session, peerDeviceId: peerDeviceId);
    if (root.existsSync() &&
        FileSystemEntity.typeSync(root.path, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw const FileSystemException('诊断目录异常');
    }
    await root.create(recursive: true);
    final directory = root.resolveSymbolicLinksSync();
    final phones = p.normalize(
      _root(session: session, peerDeviceId: peerDeviceId).parent.path,
    );
    if (p.dirname(p.normalize(directory)) != phones ||
        !p.isWithin(phones, p.normalize(directory))) {
      throw const FileSystemException('诊断目录被重定向');
    }
    final part = DiagnosticPart.parse(jsonDecode(normalized), id: id);
    final batch = part.batch;
    // Only acknowledge the last part when every earlier one is present
    // under the same pairing and carries the same immutable manifest.
    if (batch != null && part.index == part.parts - 1) {
      var received = part.events.length;
      final hashes = <Digest>[];
      for (var index = 0; index < part.index; index++) {
        final priorId = DiagnosticPart.partId(batch, index);
        final prior = File(p.join(directory, '$priorId.json'));
        if (await FileSystemEntity.type(prior.path, followLinks: false) !=
                FileSystemEntityType.file ||
            await prior.length() > DiagnosticPart.maxBytes) {
          throw const FileSystemException('缺少前序记录');
        }
        final saved = DiagnosticPart.parse(
          jsonDecode(await prior.readAsString()),
          id: priorId,
        );
        if (saved.batch != batch ||
            saved.parts != part.parts ||
            saved.index != index ||
            saved.total != part.total ||
            saved.digest != part.digest) {
          throw const FormatException();
        }
        received += saved.events.length;
        hashes.add(saved.contentHash);
      }
      hashes.add(part.contentHash);
      if (received != part.total ||
          DiagnosticPart.manifest(hashes) != part.digest) {
        throw const FormatException();
      }
    }
    final target = File(p.join(directory, '$id.json'));
    if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FileSystemException('诊断文件异常');
      }
      if (await target.length() != bytes.length) {
        throw const FileSystemException('诊断编号冲突');
      }
      final existing = await target.readAsBytes();
      if (existing.length != bytes.length) {
        throw const FileSystemException('诊断编号冲突');
      }
      var same = true;
      for (var index = 0; index < bytes.length; index++) {
        if (existing[index] != bytes[index]) {
          same = false;
          break;
        }
      }
      if (!same) throw const FileSystemException('诊断编号冲突');
      return sha256.convert(bytes).toString();
    }
    // A crashed write never blocks the next attempt. The destination is
    // still keyed by the immutable part ID and verified after rename.
    final temp = File(p.join(directory, '.$id.${const Uuid().v4()}.tmp'));
    await temp.create(exclusive: true);
    try {
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(target.path);
      final expected = sha256.convert(bytes);
      if (await target.length() != bytes.length ||
          sha256.convert(await target.readAsBytes()) != expected) {
        throw const FileSystemException('诊断保存未通过校验');
      }
      return expected.toString();
    } finally {
      if (temp.existsSync()) await temp.delete();
    }
  }
}
