/// Windows 发起配对的真实生产会话。
///
/// 只显示一次性邀请与当面核对码，不提供自动同意。监听只接一次，超时、
/// 断流、撤销、换代或某一步失败时整轮关闭，不留下「已配对」的假象。
library;

import 'dart:async';

import 'partner_link_base.dart';
import 'partner_link_frames.dart';
import 'partner_link_identity.dart';
import 'partner_link_channel.dart';
import 'partner_link_service.dart';
import 'partner_link_session.dart';
import 'partner_link_transport.dart';

/// 一次 Windows 发起的配对会话。
final class PartnerLinkHostSession implements PartnerLinkSessionControl {
  PartnerLinkHostSession._(
    this._service,
    this._offer,
    this._listener,
    this._store,
    this._deviceLabel,
    this._devicePlatform,
  );

  final PartnerLinkService _service;
  final PartnerLinkOffer _offer;
  final PartnerLinkListener _listener;
  final PartnerLinkSecretStore _store;
  final String _deviceLabel;
  final String _devicePlatform;

  bool _closed = false;
  PartnerLinkTransport? _connecting;

  /// 给界面显示的配对码：只含会话、挑战与拨号提示，不含密钥。
  @override
  String get code => _offer.encode();

  /// 给界面显示的当面核对码。握手完成后才有真实值。
  String? get sas => _sas;
  String? _sas;

  /// 由配对服务在生成邀请后创建监听，再交给本会话等待一次接入。
  static Future<PartnerLinkHostSession> bind({
    required PartnerLinkService service,
    required PartnerLinkOffer offer,
    Duration ttl = const Duration(minutes: 3),
    String? address,
  }) async {
    final PartnerLinkListener listener = await PartnerLinkListener.bind(
      address: address,
      ttl: ttl,
    );
    final PartnerLinkOffer bound = PartnerLinkOffer(
      versions: offer.versions,
      sessionId: offer.sessionId,
      challenge: offer.challenge,
      issuedAtMs: offer.issuedAtMs,
      expiresAtMs: offer.expiresAtMs,
      origin: offer.origin,
      account: offer.account,
      host: offer.host,
      scopes: offer.scopes,
      endpoint: listener.endpoint,
    );
    return PartnerLinkHostSession._(
      service,
      bound,
      listener,
      service.secretStore,
      service.deviceLabel,
      service.devicePlatform,
    );
  }

  /// 当前拨号提示。监听关闭后返回 null。
  @override
  PartnerLinkEndpoint? get endpoint => _closed ? null : _listener.endpoint;

  /// 当前会话的本机身份。没有已保存身份时不临时造一个。
  Future<PartnerLinkIdentity?> currentIdentity() =>
      PartnerLinkIdentity.readExisting(
        store: _store,
        label: _deviceLabel,
        platform: _devicePlatform,
      );

  Future<PartnerLinkCredential?> currentCredential(
    PartnerLinkAccountContext account,
  ) =>
      _service.current(
        account: account.account,
        origin: account.origin,
      );

  /// 等待手机接入并完成配对。
  ///
  /// [approved] 必须是本人看过当面码后给出的明确同意；这里不接受缓存结果。
  @override
  Future<PartnerLinkResult> complete({
    required String account,
    required String origin,
    required Set<PartnerLinkScope> scopes,
    required Future<bool> Function(String sas, Set<PartnerLinkScope>) approve,
    Duration timeout = const Duration(minutes: 3),
  }) async {
    if (_closed) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.expired,
        '这次配对邀请已经结束，请重新发起。',
      );
    }
    final PartnerLinkTransport transport = await _listener.accept(
      timeout: timeout,
    );
    if (_closed) {
      await transport.close();
      throw const PartnerLinkRefusal(PartnerLinkCode.cancelled, '配对已取消。');
    }
    _connecting = transport;
    try {
      // 先由底层完成 Noise 握手，握手失败直接拒绝；同意发生在看见当面码之后。
      final PartnerLinkResult result = await _service.invite(
        transport,
        offer: _offer,
        account: account,
        expectedOrigin: origin,
        scopes: scopes,
        approved: true,
        manualApproval: (String sas, Set<PartnerLinkScope> agreed) async {
          if (_closed) {
            throw const PartnerLinkRefusal(PartnerLinkCode.cancelled, '配对已取消。');
          }
          _connecting = null;
          _sas = sas;
          if (await approve(sas, agreed) != true) {
            throw const PartnerLinkRefusal(
              PartnerLinkCode.undecided,
              '没有核对当面码，本次配对已取消。',
            );
          }
          return true;
        },
      );
      _sas = result.sas;
      return result;
    } finally {
      _connecting = null;
      await close();
    }
  }

  @override
  Future<void> cancel() async {
    _closed = true;
    final pending = _connecting;
    _connecting = null;
    await _listener.close();
    // 已进入本人核对或提交的会话，由原决定完成保存和报告。
    await pending?.close();
  }

  Future<void> close() async {
    _closed = true;
    await _listener.close();
  }
}
