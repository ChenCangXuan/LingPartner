import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../../core/partner/persona_keys.dart';
import '../../remote/partner_link/partner_chat_attachment.dart';
import '../../remote/partner_link/partner_link_base.dart'
    show PartnerLinkRefusal;
import '../local_rpc.dart';
import '../storage_root.dart' show DesktopChannel;
import 'desktop_chat_attachments.dart';

/// 已认证本机窗口的原件暂存。只在内存保留一份上传，不写盘，也不建立远端授权。
final class DesktopLocalChatUpload {
  final DesktopChannel channel;
  DesktopLocalChatUpload({
    this.channel = DesktopChannel.personal,
    this.idleTimeout = const Duration(minutes: 2),
  }) {
    if (idleTimeout <= Duration.zero) {
      throw ArgumentError.value(idleTimeout, 'idleTimeout');
    }
  }

  static const int chunkBytes = 32768;
  static const int _encodedChunkBytes = ((chunkBytes + 2) ~/ 3) * 4;
  static const int maxWireBytes =
      ((PartnerChatAttachment.maxBatchBytes + 2) ~/ 3) * 4 + 8192;
  static final _identifier = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static final _digestPattern = RegExp(r'^[0-9a-f]{64}$');

  final Duration idleTimeout;
  _StagedUpload? _pending;
  bool _disposed = false;

  RpcValues stage(LocalRpcIdentity caller, RpcValues params) {
    if (_disposed) throw LocalRpcError.unavailable;
    if (caller.channel != channel) {
      throw LocalRpcError.denied;
    }
    const keys = {'personaId', 'uploadId', 'offset', 'data'};
    final personaId = params['personaId'];
    final uploadId = params['uploadId'];
    final offset = params['offset'];
    final data = params['data'];
    if (params.length != keys.length ||
        !keys.containsAll(params.keys) ||
        personaId is! String ||
        !PartnerPersonaKeys.productionPersonas.contains(personaId) ||
        uploadId is! String ||
        !_identifier.hasMatch(uploadId) ||
        offset is! int ||
        offset < 0 ||
        data is! String) {
      throw LocalRpcError.invalidParams;
    }
    final chunk = _decodeChunk(data);
    if (offset > maxWireBytes || chunk.length > maxWireBytes - offset) {
      throw LocalRpcError.tooLarge;
    }

    final pending = _pending;
    if (offset == 0) {
      if (pending != null && !_sameCaller(pending.caller, caller)) {
        throw LocalRpcError.denied;
      }
      _clear();
      final next = _StagedUpload(caller, personaId, uploadId);
      next.bytes.add(chunk);
      _pending = next;
      _touch(next);
      return {'received': chunk.length};
    }
    if (pending == null) throw LocalRpcError.conflict;
    if (!_sameCaller(pending.caller, caller)) {
      throw LocalRpcError.denied;
    }
    if (pending.personaId != personaId || pending.uploadId != uploadId) {
      throw LocalRpcError.conflict;
    }
    if (offset != pending.bytes.length) throw LocalRpcError.conflict;
    pending.bytes.add(chunk);
    _touch(pending);
    return {'received': offset + chunk.length};
  }

  DesktopChatUpload take(LocalRpcIdentity caller, RpcValues params) {
    if (_disposed) throw LocalRpcError.unavailable;
    if (caller.channel != channel) {
      throw LocalRpcError.denied;
    }
    const allowed = {
      'personaId',
      'operationId',
      'expectedVersion',
      'text',
      'uploadDigest',
      'chatId',
      'preferences',
    };
    final hasPreferences = params.containsKey('preferences');
    final personaId = params['personaId'];
    final operationId = params['operationId'];
    final version = params['expectedVersion'];
    final text = params['text'];
    final uploadDigest = params['uploadDigest'];
    final chatId = params['chatId'];
    final preferences = params['preferences'];
    if (!allowed.containsAll(params.keys) ||
        params.length !=
            (hasPreferences ? allowed.length : allowed.length - 1) ||
        personaId is! String ||
        !PartnerPersonaKeys.productionPersonas.contains(personaId) ||
        operationId is! String ||
        !_identifier.hasMatch(operationId) ||
        version is! int ||
        version < 0 ||
        text is! String ||
        text.trim().isEmpty ||
        text.length > 32768 ||
        uploadDigest is! String ||
        !_digestPattern.hasMatch(uploadDigest) ||
        chatId != 'main' ||
        (hasPreferences &&
            (preferences is! String || preferences.length > 8192))) {
      throw LocalRpcError.invalidParams;
    }

    final pending = _pending;
    if (pending == null) throw LocalRpcError.conflict;
    if (!_sameCaller(pending.caller, caller) ||
        pending.personaId != personaId) {
      throw LocalRpcError.denied;
    }
    if (pending.uploadId != operationId) throw LocalRpcError.conflict;

    final body = pending.bytes.toBytes();
    if (sha256.convert(body).toString() != uploadDigest) {
      throw LocalRpcError.conflict;
    }
    late final List<PartnerChatAttachment> files;
    try {
      final raw = utf8.decode(body);
      final decoded = jsonDecode(raw);
      if (jsonEncode(decoded) != raw) throw const FormatException();
      files = PartnerChatAttachment.decode(decoded, draft: true);
    } on FormatException {
      throw LocalRpcError.invalidParams;
    } on PartnerLinkRefusal {
      throw LocalRpcError.invalidParams;
    }

    final digest = PartnerChatAttachment.requestDigest(
      sessionId: caller.scope,
      persona: personaId,
      operationId: operationId,
      version: version,
      text: text,
      files: files,
    );
    final owner = pending.caller;
    _clear();
    return DesktopChatUpload(
      digest: digest,
      files: files,
      recheck: () async {
        if (_disposed) throw LocalRpcError.unavailable;
        if (owner.channel != channel) {
          throw LocalRpcError.denied;
        }
        if (!_sameCaller(caller, owner)) throw LocalRpcError.denied;
      },
      authorizeReply: () async {},
    );
  }

  void dispose() {
    _disposed = true;
    _clear();
  }

  static Uint8List _decodeChunk(String data) {
    if (data.isEmpty || data.length > _encodedChunkBytes) {
      throw LocalRpcError.invalidParams;
    }
    try {
      final Uint8List bytes = base64Decode(data);
      if (bytes.isEmpty ||
          bytes.length > chunkBytes ||
          base64Encode(bytes) != data) {
        throw LocalRpcError.invalidParams;
      }
      return bytes;
    } on FormatException {
      throw LocalRpcError.invalidParams;
    }
  }

  static bool _sameCaller(LocalRpcIdentity left, LocalRpcIdentity right) =>
      left.user == right.user &&
      left.channel == right.channel &&
      left.instanceId == right.instanceId &&
      left.clientId == right.clientId &&
      left.serverPid == right.serverPid &&
      left.clientPid == right.clientPid;

  void _touch(_StagedUpload pending) {
    pending.expiry?.cancel();
    pending.expiry = Timer(idleTimeout, () {
      if (identical(_pending, pending)) _clear();
    });
  }

  void _clear() {
    final pending = _pending;
    _pending = null;
    pending?.expiry?.cancel();
    pending?.bytes.clear();
  }
}

final class _StagedUpload {
  _StagedUpload(this.caller, this.personaId, this.uploadId);

  final LocalRpcIdentity caller;
  final String personaId;
  final String uploadId;
  final BytesBuilder bytes = BytesBuilder(copy: false);
  Timer? expiry;
}
