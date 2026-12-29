import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import 'partner_device_exchange.dart';
import 'partner_link_base.dart';
import 'partner_diagnostics_payload.dart';
import 'partner_link_runtime.dart';
import 'partner_link_transport.dart';
import 'partner_work_preview.dart';

export 'partner_diagnostics_payload.dart';

/// 手机与已配对电脑之间的诊断专用传输。只复用 PartnerLink 加密链路与本人
/// 全权限设备配对，不进入聊天发送、不扩大授权、不创建离线队列。
final class PartnerDiagnostics {
  PartnerDiagnostics._();

  static final PartnerLinkTransportConnector _connector =
      const PartnerLinkTcpTransportConnector();

  /// 只读当前手机真实装配的本地已授权配对。未配对、跨渠道或明确撤销返回
  /// null；凭据损坏或身份异常等临时错误向上抛出，供离线队列保留。
  static Future<String?> session() async => (await target())?.session;
  static Future<({String session, String label})?> target() async {
    final account = await PartnerLinkRuntime.accountProvider();
    if (account == null) return null;
    final service = PartnerLinkRuntime.service;
    final credential = await service.current(
      account: account.account,
      origin: account.origin,
    );
    if (credential == null ||
        credential.channel != service.appChannel ||
        !credential.scopes.containsAll(PartnerLinkScopes.all)) {
      return null;
    }
    final fingerprint = credential.peerFingerprint;
    final suffix = fingerprint.substring(0, fingerprint.length.clamp(0, 6));
    return (session: credential.sessionId, label: '配对电脑 · $suffix');
  }

  /// 发送一包严格结构化诊断。成功须收到电脑校验并持久保存后的回执；
  /// 任一校验或保存失败均抛 [PartnerLinkRefusal]。
  static Future<void> send({
    required String session,
    required String id,
    required String payload,
  }) async {
    if (!PartnerDiagnosticsPayload.validId.hasMatch(id)) {
      throw const PartnerLinkRefusal(PartnerLinkCode.invalidFrame, '诊断编号格式有误。');
    }
    final account = await PartnerLinkRuntime.accountProvider();
    if (account == null) {
      throw const PartnerLinkRefusal(PartnerLinkCode.notLinked, '当前没有可用的本人配对。');
    }
    final service = PartnerLinkRuntime.service;
    final credential = await service.current(
      account: account.account,
      origin: account.origin,
    );
    if (credential == null ||
        credential.sessionId != session ||
        credential.channel != service.appChannel ||
        !credential.scopes.containsAll(PartnerLinkScopes.all)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '配对已撤销、更换或不是本人全权限设备。',
      );
    }
    final preview = PartnerWorkPreview(
      service,
      credential,
      accountProvider: PartnerLinkRuntime.presenceProvider,
    );
    await submit(preview, session: session, id: id, payload: payload);
  }

  static Future<void> submit(
    PartnerWorkPreview preview, {
    required String session,
    required String id,
    required String payload,
  }) async {
    if (preview.credential.sessionId != session ||
        !preview.credential.scopes.containsAll(PartnerLinkScopes.all)) {
      throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '当前配对已变更。');
    }
    final normalized = PartnerDiagnosticsPayload.parse(payload, id: id);
    final reply = await PartnerDeviceExchange(preview).call(
      _connector,
      PartnerDeviceExchange.diagnosticsMethod,
      <String, Object?>{
        'action': 'submit',
        'id': id,
        'payload': normalized.canonical,
      },
    );
    if (reply['saved'] != true ||
        reply['id'] != id ||
        reply['session'] != session ||
        reply['sha256'] !=
            sha256.convert(utf8.encode(normalized.canonical)).toString()) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '电脑未确认保存这次诊断。',
      );
    }
  }
}
