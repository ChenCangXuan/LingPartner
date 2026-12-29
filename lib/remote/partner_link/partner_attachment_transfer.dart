import 'dart:convert';
import 'dart:math' show min;
import 'dart:typed_data';

import '../../core/partner/persona_keys.dart';
import 'partner_chat_attachment.dart';
import 'partner_desktop_chat_protocol.dart';
import 'partner_link_base.dart';
import 'partner_link_channel.dart';

/// desktop.chat.upload 的原件阶段。调用方已在独占的配对连接内传完小清单。
/// 每片核对双方授权。电脑核实后按文件和偏移索取下一片，至多在途一片。
/// 只编码当前分片。原件不拼入 JSON，不通过文件系统或资料同步寻找内容。
final class PartnerAttachmentTransfer {
  const PartnerAttachmentTransfer(this.channel, this.sessionId, this.authorize);

  final PartnerLinkChannel channel;
  final String sessionId;
  final Future<void> Function() authorize;

  static const lifetime = Duration(minutes: 2);
  static const _idle = Duration(seconds: 12);
  static const _chunk = partnerLinkMaxFrameBytes ~/ 4 * 3;

  static void _validate(Map<String, Object?> request) {
    final version = request['version'];
    if (request.length != 5 ||
        !request.containsKey('attachments') ||
        !PartnerPersonaKeys.productionPersonas.contains(request['personaId']) ||
        !PartnerDesktopChatProtocol.validId(request['operationId']) ||
        !PartnerDesktopChatProtocol.validText(request['text']) ||
        version is! int ||
        version < 0) {
      partnerLinkInvalid();
    }
  }

  static Map<String, Object?> describe(Map<String, Object?> request) {
    _validate(request);
    final files = request['attachments'];
    if (files is! List<PartnerChatAttachment> ||
        PartnerChatAttachment.checkBatch(files) <=
            PartnerChatAttachment.maxBytes) {
      partnerLinkInvalid();
    }
    return {
      ...request,
      'attachments': [for (final f in files) f.metadata],
    };
  }

  String _digest(
    Map<String, Object?> request,
    List<PartnerChatAttachment> files,
  ) => PartnerChatAttachment.requestDigest(
    sessionId: sessionId,
    persona: request['personaId'] as String,
    operationId: request['operationId'] as String,
    version: request['version'] as int,
    text: request['text'] as String,
    files: files,
  );

  Future<void> send(Map<String, Object?> request) async {
    final files = request['attachments'] as List<PartnerChatAttachment>;
    for (final (index, file) in files.indexed) {
      final bytes = file.bytes;
      for (var at = 0; at < bytes.length; at += _chunk) {
        if (await channel.receive(_idle) != 'file $index $at') {
          partnerLinkInvalid();
        }
        await authorize();
        final part = Uint8List.sublistView(
          bytes,
          at,
          min(at + _chunk, bytes.length),
        );
        await channel.send(base64Encode(part)).timeout(_idle);
      }
    }
    // 电脑完成原件校验后才允许提交。业务受理仍要等桌面对话返回原消息回执。
    final digest = _digest(request, files);
    if (await channel.receive(_idle) != 'checked $digest') partnerLinkInvalid();
    await authorize();
    await channel.send('commit $digest').timeout(_idle);
  }

  Future<Map<String, Object?>> receive(Map<String, Object?> request) async {
    _validate(request);
    final manifest = PartnerChatAttachment.manifest(request['attachments']);
    final files = <PartnerChatAttachment>[];
    for (final (index, info) in manifest.indexed) {
      final bytes = Uint8List(info.size);
      for (var at = 0; at < bytes.length; at += _chunk) {
        await authorize();
        await channel.send('file $index $at').timeout(_idle);
        final frame = await channel.receive(_idle);
        final Uint8List part;
        try {
          part = base64Decode(frame);
        } on FormatException {
          partnerLinkInvalid();
        }
        if (part.length != min(_chunk, bytes.length - at) ||
            base64Encode(part) != frame) {
          partnerLinkInvalid();
        }
        bytes.setAll(at, part);
      }
      final file = PartnerChatAttachment.pick(info.name, info.mime, bytes);
      if (file.mime != info.mime || file.digest != info.digest) {
        partnerLinkInvalid();
      }
      files.add(file);
    }
    final digest = _digest(request, files);
    await authorize();
    await channel.send('checked $digest').timeout(_idle);
    if (await channel.receive(_idle) != 'commit $digest') partnerLinkInvalid();
    return {
      ...request,
      'attachments': List<PartnerChatAttachment>.unmodifiable(files),
    };
  }
}
