import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../remote/partner_link/partner_result_origin.dart';
import '../../remote/partner_link/partner_results.dart';
import '../local_rpc.dart';
import 'desktop_delivery.dart';
import 'desktop_documents.dart';

/// Serve immutable bytes from the checked current revision. The window
/// receives neither a filesystem path nor a capability to open another file.
class DesktopResultReader {
  DesktopResultReader(this.delivery);
  final DesktopDelivery delivery;
  final _files = <String, Uint8List>{};
  String? _workId;
  int _generation = 0;

  void invalidate(String workId) {
    if (workId != _workId) return;
    _generation++;
    _files.clear();
    _workId = null;
  }

  /// 选中的当前原件只进入本轮上下文。确认改稿时再按内容核对一次。
  Future<String> originals(String workId, List<String> ids) async {
    final data = await _material(workId, ids);
    if (data.length > 32768) throw LocalRpcError.invalidParams;
    return data;
  }

  /// 桌面确认后在本机直接读取一份原件，沿用 DesktopDocuments 的文稿和表格上限。
  /// 正文不通过窗口消息、手机请求或提案存储，不截断原稿。
  Future<String> revisionOriginal(String workId, String fileId) =>
      _material(workId, [fileId]);

  Future<String> _material(String workId, List<String> ids) async {
    if (ids.isEmpty || ids.length > 8 || ids.toSet().length != ids.length) {
      throw LocalRpcError.invalidParams;
    }
    final files = await delivery.results(workId);
    final material = <Map<String, String>>[];
    for (final (index, item) in files.indexed) {
      final digest = sha256.convert(await item.file.readAsBytes());
      if (!ids.contains('file_${index}_$digest')) continue;
      final text = await DesktopDocuments.read(item.file);
      if (sha256.convert(await item.file.readAsBytes()) != digest) {
        throw LocalRpcError.conflict;
      }
      material.add({'name': item.name, 'content': text});
    }
    if (material.length != ids.length) throw LocalRpcError.conflict;
    return jsonEncode(material);
  }

  /// 手机只持有副本摘要。只接受当前已核对清单中唯一匹配的一份，
  /// 不依赖桌面窗口还开着，也不把重查的文件写进窗口预览缓存。
  Future<({String name, String id})?> matchOriginal(
    String workId,
    String digest,
  ) async {
    final files = await delivery.results(workId);
    ({String name, String id})? match;
    for (final (index, item) in files.indexed) {
      if (sha256.convert(await item.file.readAsBytes()).toString() != digest) {
        continue;
      }
      if (match != null) return null;
      match = (name: item.name, id: 'file_${index}_$digest');
    }
    return match;
  }

  Future<void> offer(
    DesktopResultOutbox outbox,
    String title,
    String workId,
    List<String> ids, {
    PartnerResultOrigin? origin,
    Future<bool> Function()? currentVersion,
  }) async {
    if (_workId != workId ||
        ids.isEmpty ||
        ids.any((id) => !_files.containsKey(id))) {
      throw LocalRpcError.conflict;
    }
    final generation = _generation;
    final current = await delivery.results(workId);
    final selected = [
      for (final (index, file) in current.indexed)
        if (ids.contains(
          'file_${index}_${sha256.convert(await file.file.readAsBytes())}',
        ))
          file,
    ];
    if (selected.length != ids.length || generation != _generation) {
      throw LocalRpcError.conflict;
    }
    await outbox.offer(
      title: title,
      files: selected,
      origin: origin,
      localWorkId: workId,
      stillCurrent: () async {
        if (currentVersion != null && !await currentVersion()) return false;
        final latest = await delivery.results(workId);
        return selected.every(
          (x) =>
              latest.any((y) => y.name == x.name && y.file.path == x.file.path),
        );
      },
    );
  }

  Future<RpcValues> handle(String method, RpcValues params) async {
    final workId = params['workId'] as String;
    if (method == 'results.list') {
      final generation = ++_generation;
      _workId = workId;
      _files.clear();
      final items = <RpcValues>[];
      final files = await delivery.results(workId);
      for (final file in files) {
        final bytes = await file.file.readAsBytes();
        if (generation != _generation) throw LocalRpcError.conflict;
        final hash = sha256.convert(bytes).toString();
        final id = 'file_${items.length}_$hash';
        _files[id] = bytes;
        items.add({
          'id': id,
          'name': file.name,
          'size': bytes.length,
          'sha256': hash,
        });
      }
      return {'items': items};
    }
    if (method != 'results.read') throw LocalRpcError.forbidden;
    final bytes = _files[params['fileId']];
    if (_workId != workId || bytes == null) throw LocalRpcError.conflict;
    final start = params['offset'] as int;
    final length = params['length'] as int;
    if (start < 0 || start >= bytes.length || length < 1 || length > 32768) {
      throw LocalRpcError.invalidParams;
    }
    return {
      'data': base64Encode(
        Uint8List.sublistView(
          bytes,
          start,
          (start + length).clamp(start, bytes.length),
        ),
      ),
    };
  }
}
