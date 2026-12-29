import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../data/db/db_names.dart' show PartnerPaths;
import '../../data/sync/blob_manifest.dart';
import 'blob_transfer.dart' show PartnerLinkChannelBlobSender;
import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_link_transport.dart';
import 'partner_result_origin.dart';
import 'partner_work_action.dart';
import 'partner_work_preview.dart';

part 'partner_results_inbox.dart';
part 'partner_results_outbox.dart';

const _prefix = 'lingpartner.work.results.v1 ';
const _timeout = Duration(seconds: 12);
const _limit = 8 * 1024 * 1024;
// Base64 加控制字段不超过 8 KiB。每四帧等一次回执，避免填满通道的待收队列。
const _slice = 6000;
const _window = 4;
const _chunk = _slice * _window * 10;
// 旧电脑只认识 list/get/ack。新手机直接发 list-origin；旧电脑按坏帧拒绝后
// 才回退原 list。来源字段只出现在 *-origin 扩展帧，旧协议帧保持原样。
const _listBatchesOp = 'list-batches';
const _listOriginOp = 'list-origin';
const _previewOriginOp = 'preview-origin';
const _getOriginOp = 'get-origin';
const _ackOriginOp = 'ack-origin';
const _stale = PartnerLinkRefusal(
  PartnerLinkCode.staleSession,
  '这次发送已失效，请在电脑上重新选择成品。',
);
const _mismatch = PartnerLinkRefusal(
  PartnerLinkCode.invalidFrame,
  '成品内容与所选版本不一致，请重新核对。',
);
const _unavailable = PartnerLinkRefusal(
  PartnerLinkCode.unavailable,
  '未能确认接收，请检查连接和文件后重试。',
);

String _hash(Object value) => blobSha256Hex(utf8.encode(jsonEncode(value)));

String _title(Object? value) =>
    workDisplayLabel(value, max: 120) ?? partnerLinkInvalid('请用简短的工作名称。');

String _name(Object? value) {
  final name = partnerLinkLabel(value, max: 255);
  if (name == null ||
      name.trim() != name ||
      name.endsWith('.') ||
      utf8.encode(name).length > 255 ||
      utf8.decode(utf8.encode(name)) != name ||
      p.basename(name) != name ||
      RegExp(r'[\\/:*?"<>|\x7f-\x9f\u202a-\u202e\u2066-\u2069]|%[0-9a-fA-F]{2}')
          .hasMatch(name) ||
      RegExp(
        r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
        caseSensitive: false,
      ).hasMatch(name)) {
    partnerLinkInvalid('请选择只有文件名的成品。');
  }
  return name;
}

/// 手机列表的一行。仅从当次配对收到的清单生成，不接受调用方拼装文件地址。
final class PartnerResultItem {
  PartnerResultItem._(
    this._pair,
    this.id,
    this.title,
    this.name,
    this.bytes,
    this.sha256,
    this.origin,
  );

  final String _pair;
  final String id, title, name, sha256;
  final int bytes;
  final PartnerResultOrigin? origin;

  String get _legacyVersion => _hash([_pair, id, title, name, bytes, sha256]);

  String get _originVersion => origin == null
      ? _legacyVersion
      : _hash([_pair, id, title, name, bytes, sha256, origin!.toJson()]);

  String get _version => _originVersion;

  String _versionFor({required bool withOrigin}) =>
      withOrigin ? _originVersion : _legacyVersion;

  // 仅保留已回读、尚未收到电脑最终回执的文件。重试时再校验一次。
  ({File file, String ticket})? _pending;
  bool _busy = false;
  bool _received = false;

  Map<String, Object> _row({required bool withOrigin}) => {
    'id': id,
    'name': name,
    'bytes': bytes,
    'sha256': sha256,
    if (withOrigin && origin != null) 'origin': origin!.toJson(),
  };

  static PartnerResultItem _parse(
    String pair,
    String title,
    Object? raw, {
    bool allowOrigin = false,
  }) {
    final row = partnerLinkObject(raw, {
      'id',
      'name',
      'bytes',
      'sha256',
      if (allowOrigin) 'origin',
    });
    if (!const {
      'id',
      'name',
      'bytes',
      'sha256',
    }.every((key) => row.containsKey(key))) {
      partnerLinkInvalid();
    }
    final id = partnerLinkSessionId(row['id']);
    final length = row['bytes'];
    final digest = row['sha256'];
    if (id == null ||
        length is! int ||
        length < 1 ||
        length > _limit ||
        digest is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      partnerLinkInvalid();
    }
    return PartnerResultItem._(
      pair,
      id,
      title,
      _name(row['name']),
      length,
      digest,
      allowOrigin && row.containsKey('origin')
          ? PartnerResultOrigin.parse(row['origin'])
          : null,
    );
  }
}

Map<String, Object?> _exact(Object? raw, Set<String> keys) {
  final map = partnerLinkObject(raw, keys);
  if (map.length != keys.length) partnerLinkInvalid();
  return map;
}

Future<void> _send(PartnerLinkChannel channel, Map<String, Object?> frame) =>
    PartnerLinkChannelBlobSender(channel)
        .sendBlobFrame(frame)
        .timeout(_timeout);

Future<Map<String, Object?>> _read(
  PartnerLinkChannel channel,
  Set<String> keys,
) async {
  final data = decodePartnerLinkJson(await channel.receive(_timeout));
  if (data is Map && data.length == 1 && data['error'] is String) {
    throw switch (data['error']) {
      PartnerLinkCode.staleSession => _stale,
      PartnerLinkCode.invalidFrame => _mismatch,
      _ => partnerLinkRefusalFromReason(
        data['error'] as String,
        fallbackMessage: '电脑未确认这次接收，请重新核对。',
      ),
    };
  }
  return _exact(data, keys);
}

Future<void> _regular(FileSystemEntity entity) async {
  final path = entity.path;
  if (!p.isAbsolute(path) ||
      p.split(path).contains('..') ||
      await FileSystemEntity.type(path, followLinks: false) !=
          (entity is File
              ? FileSystemEntityType.file
              : FileSystemEntityType.directory) ||
      !p.equals(await entity.resolveSymbolicLinks(), path)) {
    partnerLinkInvalid('文件或保存位置不可用。');
  }
}

Future<void> _verify(File file, PartnerResultItem item) async {
  await _regular(file);
  if (p.basename(file.path) != item.name ||
      await file.length() != item.bytes ||
      (await sha256.bind(file.openRead(0, item.bytes)).first).toString() !=
          item.sha256 ||
      await file.length() != item.bytes) {
    throw _mismatch;
  }
  await _regular(file);
}

// 不把存储路径、登录态、业务回调的原始错误送到界面或对端。
Future<T> _guard<T>(Future<T> Function() body) async {
  try {
    return await body();
  } on PartnerLinkRefusal catch (error) {
    if (!partnerLinkKnownCodes.contains(error.code)) throw _unavailable;
    rethrow;
  } on Object {
    throw _unavailable;
  }
}
