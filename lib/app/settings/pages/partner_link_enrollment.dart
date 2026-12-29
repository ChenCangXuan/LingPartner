part of 'partner_link_page.dart';

extension _Enrollment on _PartnerLinkPageState {
  Future<void> _scan() async {
    if (_busy) return;
    final PartnerLinkService? service = _resolveService();
    if (service == null) {
      _showStorageUnavailable();
      return;
    }
    final PartnerLinkAccountContext? account = _account;
    if (account == null && !_usesRuntime) {
      _showAccountUnavailable();
      return;
    }
    _updateWork(() {
      _busy = true;
      _message = '';
    });
    try {
      final PartnerLinkAccountContext? current = await _readVerifiedAccount();
      if (!mounted) return;
      if (account != null && !_sameAccount(account, current)) {
        _showAccountUnavailable();
        return;
      }
      await _scanAndConfirm(service, current);
    } finally {
      if (mounted) _updateWork(() => _busy = false);
    }
  }

  Future<void> _scanAndConfirm(
    PartnerLinkService service,
    PartnerLinkAccountContext? before,
  ) async {
    String? scanned;
    try {
      final Future<String?> Function()? override = widget.scanOverride;
      if (override != null) {
        scanned = await override();
      } else {
        final Future<String?> Function(BuildContext)? builder =
            widget.scanDialogBuilder;
        scanned = builder != null
            ? await builder(context)
            : await showPartnerLinkScanDialog(context);
      }
    } on Object {
      scanned = null;
    }
    if (!mounted) return;
    if (scanned == null || scanned.isEmpty) {
      _updateWork(() {
        _message = '没有扫到可用的配对码';
      });
      return;
    }
    final PartnerLinkAccountContext? afterScan = await _readVerifiedAccount();
    if (!mounted) return;
    if (before != null && !_sameAccount(before, afterScan)) {
      _showAccountUnavailable();
      return;
    }
    final PartnerLinkOffer offer;
    final PartnerLinkAccountContext account;
    try {
      offer = service.parseOffer(scanned);
      if (_usesRuntime && offer.origin == nearbyDeviceOrigin) {
        if (_credential != null || _status == _credentialUnknownStatus) {
          _updateWork(() => _message = '请先检查或撤销原配对。');
          return;
        }
        account = NearbyDeviceLink.invitation(offer);
      } else {
        if (afterScan == null || afterScan.nearby) {
          _updateWork(() {
            _status = _accountUnavailableStatus;
            _message = '电脑使用了账号配对。可在电脑上选择局域网配对，或登录同一账号。';
          });
          return;
        }
        account = afterScan;
      }
      service.ensureOfferScope(
        offer,
        account: account.account,
        origin: account.origin,
      );
    } on PartnerLinkRefusal catch (error) {
      if (!mounted) return;
      _updateWork(() {
        _message =
            error.code == PartnerLinkCode.crossAccount ||
                error.code == PartnerLinkCode.originMismatch
            ? '这个配对码不属于当前账号，没有开始配对'
            : '这个配对码现在不能使用，请重新扫码开始';
      });
      return;
    } on Object {
      if (!mounted) return;
      _updateWork(() {
        _message = '没有读到可用的配对码，请重新扫码开始';
      });
      return;
    }
    if (!mounted) return;
    final usesRuntime = _usesRuntime;
    final accountProvider = _accountProvider;
    final PartnerLinkTransportConnector connector = widget.transportConnector;
    PartnerLinkCredential? expected;
    Future<String>? travel;
    final bool? linked = await showPartnerLinkSheet(
      context,
      offer: offer,
      now: _now,
      joiner:
          (
            PartnerLinkOffer accepted,
            Set<PartnerLinkScope> scopes,
            PartnerLinkManualApproval manualApproval,
          ) async {
            final PartnerLinkAccountContext? current =
                await _readVerifiedAccount();
            if (account.nearby
                ? current?.nearby == true && !_sameAccount(account, current)
                : !_sameAccount(account, current)) {
              throw const PartnerLinkRefusal(
                PartnerLinkCode.crossAccount,
                '账号或登录状态已变化，未建立连接。',
              );
            }
            if (account.nearby) {
              await NearbyDeviceLink(service).prepare(accepted);
            }
            final transport = await connector.connect(accepted.endpoint);
            final result = await service.accept(
              transport,
              offer: accepted,
              account: account.account,
              expectedOrigin: account.origin,
              scopes: scopes,
              approved: true,
              manualApproval: manualApproval,
              accountProvider: account.nearby
                  ? () async {
                      if (accepted.host.fingerprint != account.account ||
                          accepted.origin != nearbyDeviceOrigin ||
                          !mounted) {
                        return null;
                      }
                      return account;
                    }
                  : accountProvider,
            );
            if (account.nearby) {
              await NearbyDeviceLink(service).remember(result.credential);
            }
            expected = result.credential;
            if (usesRuntime) unawaited(PartnerLinkRuntime.startSync());
            return result;
          },
      travelStatus: () => travel,
      saveWorkAddress: (result) async {
        final work = PartnerWorkPreview(
          service,
          result.credential,
          accountProvider: accountProvider,
        );
        await work.remember(offer.endpoint);
        final saved = await work.address();
        if (saved == null ||
            saved.host != offer.endpoint.host ||
            saved.port != offer.endpoint.port) {
          return false;
        }
        if (usesRuntime &&
            result.credential.origin == nearbyDeviceOrigin &&
            result.scopes.containsAll(PartnerLinkScopes.all)) {
          _updateWork(() => _configuringTravel = true);
          travel = PartnerPhoneAccount.configureFromComputer(work)
              .then((message) {
                PartnerLinkRuntime.refreshSoon();
                return message;
              })
              .onError((_, _) => '已保留同网配对。外出连接暂未确认。')
              .whenComplete(
                () => _updateWork(() => _configuringTravel = false),
              );
        }
        return true;
      },
    );
    if (!mounted) return;
    if (linked != true) {
      _updateWork(
        () => _message = linked == null ? '已取消，没有建立连接' : '未能确认配对，请核对两端的配对记录。',
      );
    }
    await _refresh(expected: linked == true ? expected : null);
    final pending = travel;
    if (pending != null && expected != null) {
      final message = await pending;
      if (mounted && _credential?.isSameCredential(expected!) == true) {
        _updateWork(() => _message = message);
      }
    }
  }

  Future<String?> _addressIssue(PartnerWorkPreview work) async {
    try {
      if (await work.address() == null &&
          await PartnerServerPin.read(
                work.service.secretStore,
                work.credential,
              ) ==
              null) {
        return '工作地址未保存。请在手机和电脑上撤销旧配对，再重新扫码。';
      }
      return null;
    } on Object {
      return '暂时读不到工作地址。请重新打开本页，仍无法恢复时在两端撤销旧配对后重新扫码。';
    }
  }

  Future<void> _configureTravel(PartnerLinkCredential credential) async {
    final service = _resolveService();
    if (_configuringTravel || service == null) {
      return;
    }
    _updateWork(() => _configuringTravel = true);
    String message;
    try {
      final pin = await PartnerServerPin.read(service.secretStore, credential);
      if (pin == null) {
        message = await PartnerPhoneAccount.configureFromComputer(
          PartnerWorkPreview(
            service,
            credential,
            accountProvider: _accountProvider,
          ),
        );
        PartnerLinkRuntime.refreshSoon();
      } else {
        message = await PartnerLinkRuntime.checkTravel(credential);
      }
    } on Object {
      message = '外出连接未能连通。已保留配对，请检查电脑是否在线和自建服务状态。';
    }
    if (!mounted) {
      return;
    }
    _updateWork(() {
      _configuringTravel = false;
      if (_credential?.isSameCredential(credential) == true) {
        _message = message;
      }
    });
  }
}
