/// Windows 后台配对控制器。
///
/// 监听与会话只留在后台进程，窗口只拿到配对码与当面码。SAS、本人决定和
/// 保存结果分别等待，任何失败都关闭会话，不返回假成功。
library;

import 'dart:async';

import '../remote/partner_link/partner_link_identity.dart'
    show PartnerLinkCredential, PartnerLinkSecretStore;
import '../remote/partner_link/partner_link_base.dart';
import '../remote/partner_link/partner_link_frames.dart';
import '../remote/partner_link/partner_link_host_session.dart';
import '../remote/partner_link/partner_link_transport.dart';
import '../remote/partner_link/partner_link_service.dart';
import '../remote/partner_link/partner_link_session.dart'
    show
        PartnerLinkHostSessionFactory,
        PartnerLinkResult,
        PartnerLinkSessionControl;
import 'local_rpc.dart';
import 'desktop_work_share.dart';
import 'desktop_partner_gateway.dart';
import 'desktop_account.dart';

final class DesktopPartnerLinkControl {
  DesktopPartnerLinkControl({
    PartnerLinkService? service,
    required PartnerLinkSecretStore store,
    required this.accountProvider,
    this._createOffer,
    this.workShare,
    this.hostAccount,
    PartnerLinkHostSessionFactory? sessionFactory,
  }) : _service = service,
       _sessionFactory =
           sessionFactory ??
           (({required PartnerLinkOffer offer}) async {
             final PartnerLinkService? active = service;
             if (active == null) {
               throw LocalRpcError.invalidParams;
             }
             return PartnerLinkHostSession.bind(service: active, offer: offer);
           });

  final DesktopWorkShare? workShare;
  final DesktopAccount? hostAccount;
  DesktopPartnerGateway? _enrollment;
  int _epoch = 0;

  Future<void> _stopEnrollment() async {
    _epoch++;
    final old = _enrollment;
    _enrollment = null;
    await old?.close();
  }

  Future<void> _startEnrollment(PartnerLinkAccountContext context) async {
    final account = hostAccount;
    if (_closed ||
        context.nearby ||
        account == null ||
        _session != null ||
        _enrollment?.active == true) {
      return;
    }
    final epoch = ++_epoch;
    final registration = await DesktopPartnerGateway.register(
      account,
      _requireService,
      context,
      () async {
        if (_closed || epoch != _epoch) {
          return;
        }
        await _stopEnrollment();
        await restore();
      },
    );
    if (_closed || epoch != _epoch) {
      await registration?.close();
      return;
    }
    _enrollment = registration;
  }

  final PartnerLinkService? _service;
  bool _closed = false;
  final Future<PartnerLinkOffer> Function(PartnerLinkAccountContext account)?
  _createOffer;
  final PartnerLinkHostSessionFactory _sessionFactory;
  final PartnerLinkAccountProvider accountProvider;

  PartnerLinkSessionControl? _session;
  PartnerLinkAccountContext? _account;
  Completer<RpcValues>? _sas;
  Completer<bool>? _decision;
  Future<PartnerLinkResult>? _result;
  Future<void>? _settling;

  static const Set<String> method = <String>{'partnerLink.control'};

  // The local pipe accepts one request at a time. Release it between polls
  // while the phone scans or the other person confirms the matching digits.
  Future<RpcValues>? _listening;
  Future<RpcValues>? _saving;

  List<String> _addresses = const [];
  final _options = <PartnerLinkScope>{};
  Set<PartnerLinkScope> _offered = PartnerLinkScopes.workOnly;

  Future<RpcValues> poll(String action, {int? network}) async {
    // 现有窗口管道串行传递操作。可选项只供紧接着的 begin 消费，
    // 查询、退出、失败及重试均不沿用上一轮的选择。
    if (action == 'offer.owner') {
      _options
        ..clear()
        ..addAll(PartnerLinkScopes.all);
      return {'ok': true};
    }
    if (partnerLinkOfferActions.contains(action)) {
      final option = PartnerLinkScopes.parse(action.substring('offer.'.length));
      if (option == null || !_options.add(option)) {
        _options.clear();
        throw LocalRpcError.invalidParams;
      }
      return {'ok': true};
    }
    final scopes = <PartnerLinkScope>{PartnerLinkScope.work, ..._options};
    _options.clear();
    if (action == 'status') {
      final status = await _status();
      if (status['ok'] != true || status['linked'] == true) {
        return status;
      }
      final choices = await PartnerLinkListener.networks();
      _addresses = [for (final choice in choices) choice.address.address];
      return {
        ...status,
        'networks': [
          for (final choice in choices)
            '${choice.name} · ${choice.address.address}',
        ],
      };
    }
    if (action == 'cancel' || action == 'begin' || action == 'revoke') {
      _listening = null;
      _saving = null;
    }
    if (action == 'begin') {
      if (!PartnerLinkScopes.validWorkSelection(scopes) ||
          network != null && (network < 0 || network >= _addresses.length)) {
        throw LocalRpcError.invalidParams;
      }
      return _begin(
        address: network == null ? null : _addresses[network],
        scopes: Set.unmodifiable(scopes),
      );
    }
    if (action != 'listen' && action != 'complete') {
      return handle(action);
    }
    final pending = action == 'listen'
        ? (_listening ??= handle(action))
        : (_saving ??= handle(action));
    return pending.timeout(
      const Duration(milliseconds: 450),
      onTimeout: () => <String, Object?>{'ok': true, 'pending': true},
    );
  }

  Future<void> restore() async {
    try {
      await _status();
    } on Object {
      // Local work remains available while phone pairing is unavailable.
    }
  }

  /// A pending visual confirmation expires with its window. An established
  /// connection belongs to the open store and continues serving the phone.
  Future<void> detachWindow() async {
    _options.clear();
    _addresses = const [];
    _listening = null;
    _saving = null;
    await _close();
  }

  Future<void> close() async {
    _closed = true;
    await _stopEnrollment();
    await workShare?.close();
    await _close();
  }

  Future<RpcValues> handle(String action) async {
    if (action != 'begin' &&
        action != 'listen' &&
        action != 'cancel' &&
        action != 'complete' &&
        action != 'status' &&
        action != 'revoke') {
      throw LocalRpcError.invalidParams;
    }
    return switch (action) {
      'begin' => _begin(),
      'listen' => _listen(),
      'cancel' => _finish(false),
      'complete' => _finish(true),
      'status' => _status(),
      'revoke' => _revoke(),
      _ => throw LocalRpcError.invalidParams,
    };
  }

  PartnerLinkService get _requireService {
    final PartnerLinkService? service = _service;
    if (service == null) {
      throw LocalRpcError.invalidParams;
    }
    return service;
  }

  // 本机已保存的配对与工作监听分开处理。监听失败后，下次查状态仍可重试。
  Future<bool> _resumeWork(
    PartnerLinkCredential? credential, {
    PartnerLinkEndpoint? endpoint,
  }) async {
    final share = workShare;
    if (share == null) {
      return false;
    }
    if (_closed ||
        credential == null ||
        !credential.scopes.contains(PartnerLinkScope.work)) {
      await share.close();
      return false;
    }
    try {
      await share.resume(credential, endpoint: endpoint);
      return !_closed && share.available;
    } on Object {
      return false;
    }
  }

  Future<RpcValues> _status() async {
    final PartnerLinkAccountContext? account = await accountProvider();
    if (account == null) {
      await _stopEnrollment();
      await workShare?.close();
      return <String, Object?>{
        'ok': false,
        'reason': 'account-unavailable',
        'linked': false,
      };
    }
    final PartnerLinkService? service = _service;
    if (service == null) {
      return <String, Object?>{
        'ok': true,
        'accountKnown': true,
        'linked': false,
      };
    }
    final PartnerLinkCredential? credential = await service.current(
      account: account.account,
      origin: account.origin,
      accountProvider: accountProvider,
    );
    if (credential != null || account.nearby) {
      await _stopEnrollment();
    }
    final workAvailable = await _resumeWork(credential);
    if (credential == null && !account.nearby) {
      await _startEnrollment(account);
    }
    return <String, Object?>{
      'ok': true,
      'linked': credential != null,
      'ownerPairing': true,
      if (account.nearby) 'accountKnown': false,
      if (workShare != null) 'workAvailable': workAvailable,
      if (credential != null) ...<String, Object?>{
        'peerFingerprint': PartnerLinkService.formatFingerprint(
          credential.peerFingerprint,
        ),
        'scopes': credential.scopes
            .map((PartnerLinkScope s) => s.name)
            .toList(growable: false),
      },
    };
  }

  Future<RpcValues> _revoke() async {
    await _stopEnrollment();
    await hostAccount?.delete('phoneEnrollment');
    await workShare?.close();
    await _close();
    final PartnerLinkAccountContext? account = await accountProvider();
    if (account == null) {
      return <String, Object?>{'ok': false, 'reason': 'account-unavailable'};
    }
    final PartnerLinkService service = _requireService;
    final PartnerLinkCredential? existing = await service.current(
      account: account.account,
      origin: account.origin,
      accountProvider: accountProvider,
    );
    if (existing == null) {
      await hostAccount?.endPhoneEnrollment();
      return <String, Object?>{'ok': true, 'revoked': false};
    }
    final bool ok = await service.revoke(
      account: account.account,
      origin: account.origin,
      accountProvider: accountProvider,
    );
    if (ok) await hostAccount?.endPhoneEnrollment();
    return <String, Object?>{'ok': ok, 'revoked': ok};
  }

  Future<PartnerLinkOffer> _makeOffer(
    PartnerLinkAccountContext account,
    Set<PartnerLinkScope> scopes,
  ) async {
    final create = _createOffer;
    if (create != null) {
      return create(account);
    }
    final PartnerLinkService service = _requireService;
    return service.createOffer(
      account: account.account,
      origin: account.origin,
      scopes: scopes,
      endpoint: const PartnerLinkEndpoint('127.0.0.1', 1),
      accountProvider: accountProvider,
    );
  }

  Future<RpcValues> _begin({
    String? address,
    Set<PartnerLinkScope> scopes = PartnerLinkScopes.workOnly,
  }) async {
    await _close();
    final PartnerLinkAccountContext? account = await accountProvider();
    if (account == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.crossAccount,
        '当前没有可核实的账号，不能发起配对。',
      );
    }
    _account = account;
    await _stopEnrollment();
    final PartnerLinkOffer offer = await _makeOffer(account, scopes);
    if (offer.scopes.length != scopes.length ||
        !offer.scopes.containsAll(scopes)) {
      throw LocalRpcError.invalidResult;
    }
    _offered = scopes;
    _session = address == null
        ? await _sessionFactory(offer: offer)
        : await PartnerLinkHostSession.bind(
            service: _requireService,
            offer: offer,
            address: address,
          );
    return <String, Object?>{
      'ok': true,
      'code': _session!.code,
      'endpoint': _session!.endpoint?.toJson(),
    };
  }

  Future<RpcValues> _listen() async {
    final PartnerLinkSessionControl? session = _session;
    final PartnerLinkAccountContext? account = _account;
    if (session == null || account == null || _result != null) {
      throw LocalRpcError.invalidParams;
    }
    final Completer<RpcValues> sas = Completer<RpcValues>();
    final Completer<bool> decision = Completer<bool>();
    _sas = sas;
    _decision = decision;
    final Future<PartnerLinkResult> result = session.complete(
      account: account.account,
      origin: account.origin,
      scopes: _offered,
      approve: (String value, Set<PartnerLinkScope> scopes) async {
        if (sas.isCompleted ||
            !PartnerLinkScopes.validWorkSelection(scopes) ||
            !_offered.containsAll(scopes) ||
            (_offered.containsAll(PartnerLinkScopes.all) &&
                !scopes.containsAll(PartnerLinkScopes.all))) {
          throw const PartnerLinkRefusal(
            PartnerLinkCode.scopeNotGranted,
            '双方未同意完整的工作配对范围。',
          );
        }
        sas.complete({
          'ok': true,
          'sas': value,
          'scopes': PartnerLinkScopes.encode(scopes),
        });
        return decision.future;
      },
    );
    _result = result;
    _settling = result.then<void>(
      (_) {},
      onError: (Object error) {
        if (!sas.isCompleted) {
          sas.completeError(error);
        }
      },
    );
    return sas.future;
  }

  Future<RpcValues> _finish(bool approved) async {
    final Completer<bool>? decision = _decision;
    final Future<PartnerLinkResult>? result = _result;
    if (decision == null ||
        result == null ||
        (approved && _sas?.isCompleted != true)) {
      await _close();
      return <String, Object?>{'ok': false, 'reason': 'no-pending-pairing'};
    }
    if (!approved && !decision.isCompleted && _sas?.isCompleted == false) {
      // 扫码前没有能消费拒绝决定的一方，先关闭监听和未完成的握手。
      await _close();
      return {'ok': false, 'reason': PartnerLinkCode.cancelled};
    }
    if (decision.isCompleted) {
      // 本人同意已经提交，取消不能再改这次决定；由原 complete 如实报告保存结果。
      if (!approved) {
        // 已经进入保存流程时，取消只关闭监听并立即返回；保存成功与否
        // 必须由原 complete 调用如实报告，不能等调用方先拿到 cancel 结果。
        final PartnerLinkSessionControl? session = _session;
        _session = null;
        _account = null;
        _sas = null;
        _decision = null;
        _result = null;
        _settling = null;
        await session?.cancel();
      }
      return <String, Object?>{
        'ok': false,
        'reason': approved ? 'duplicate-complete' : 'commit-in-progress',
      };
    }
    final endpoint = _session?.endpoint;
    decision.complete(approved);
    try {
      final saved = await result;
      if (!_closed && approved && endpoint != null) {
        await _resumeWork(saved.credential, endpoint: endpoint);
      }
      // complete 仅确认配对保存。窗口另查 status 取得当前监听状态。
      return <String, Object?>{'ok': true};
    } on Object catch (error) {
      return <String, Object?>{
        'ok': false,
        'reason': error is PartnerLinkRefusal ? error.code : 'pairing-failed',
      };
    } finally {
      if (identical(result, _result)) {
        await _close();
      }
    }
  }

  Future<void> _close() async {
    _options.clear();
    _offered = PartnerLinkScopes.workOnly;
    final Completer<RpcValues>? sas = _sas;
    final Completer<bool>? decision = _decision;
    final Future<void>? settling = _settling;
    _sas = null;
    _decision = null;
    _result = null;
    _settling = null;
    final PartnerLinkSessionControl? session = _session;
    _session = null;
    _account = null;
    if (sas != null && !sas.isCompleted) {
      sas.completeError(
        const PartnerLinkRefusal(PartnerLinkCode.cancelled, '配对已取消。'),
      );
    }
    if (decision != null && !decision.isCompleted) {
      decision.complete(false);
    }
    await session?.cancel();
    if (settling != null) {
      await settling;
    }
  }
}
