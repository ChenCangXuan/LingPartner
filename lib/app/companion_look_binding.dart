import 'dart:async';

import 'package:path_provider/path_provider.dart';

import '../core/partner/companion_profile.dart';
import '../present/companion_look_sync.dart';
import '../observe/automation/automation_flow_exchange.dart';
import '../observe/automation/automation_flow_runtime.dart';
import '../remote/partner_link/partner_work_action.dart';
import '../present/pack_prefs.dart';
import '../remote/partner_link/partner_device_exchange.dart';
import '../remote/partner_link/partner_link_base.dart';
import '../remote/partner_link/partner_link_runtime.dart';
import '../remote/partner_link/partner_link_transport.dart';
import '../remote/partner_link/partner_work_preview.dart';
import 'runtime/app_runtime_container.dart';

/// Poll only in the foreground, and only for a fully paired owner. A profile
/// change requests an immediate pass without starting a second transfer.
final class PhoneLookBinding {
  final _sync = CompanionLookSync();
  Timer? _tick, _soon;
  bool _flowBusy = false;

  Future<void> _phoneSchedules(int epoch, PartnerWorkPreview preview) async {
    final runtime = AutomationFlowRuntime.current;
    if (runtime == null || _flowBusy) return;
    _flowBusy = true;
    try {
      final actions = PartnerWorkActions(preview);
      final exchange = PartnerDeviceExchange(preview);
      await AutomationFlowExchange(runtime, actions.pair).sync(
        (data) => exchange.call(
          const PartnerLinkTcpTransportConnector(),
          PartnerDeviceExchange.officeMethod,
          data,
        ),
        () async {
          await actions.checkCurrent();
          return epoch == _epoch &&
              identical(AutomationFlowRuntime.current, runtime);
        },
      );
    } on Object {
      // An offline phone keeps its active timers. Reopen the pending
      // revision on the next foreground exchange.
    } finally {
      _flowBusy = false;
    }
  }

  bool _installed = false;
  int _epoch = 0;

  void start() {
    if (_installed) return;
    _installed = true;
    activeCompanionNotifier.addListener(_schedule);
    resume();
  }

  void stop() {
    if (!_installed) return;
    pause();
    activeCompanionNotifier.removeListener(_schedule);
    _installed = false;
  }

  void pause() {
    _epoch++;
    _soon?.cancel();
    _tick?.cancel();
    _tick = null;
  }

  void resume() {
    if (!_installed) return;
    _tick ??= Timer.periodic(const Duration(minutes: 1), (_) => _schedule());
    _schedule();
  }

  void _schedule() {
    if (_tick == null) return;
    _soon?.cancel();
    _soon = Timer(
      const Duration(seconds: 1),
      () => unawaited(_refresh(_epoch)),
    );
  }

  Future<void> _refresh(int epoch) async {
    try {
      final context = await PartnerLinkRuntime.accountProvider();
      if (context == null || epoch != _epoch) return;
      final service = PartnerLinkRuntime.service;
      final pair = await service.current(
        account: context.account,
        origin: context.origin,
      );
      if (pair == null ||
          !pair.scopes.containsAll(PartnerLinkScopes.all) ||
          epoch != _epoch) {
        return;
      }
      final preview = PartnerWorkPreview(service, pair);
      unawaited(_phoneSchedules(epoch, preview));
      final exchange = PartnerDeviceExchange(preview);
      final changedProfile = await CompanionProfileStore.synchronize(
        request: (params) => exchange.call(
          const PartnerLinkTcpTransportConnector(),
          PartnerDeviceExchange.officeMethod,
          params,
        ),
        current: () => epoch == _epoch && _installed,
        phone: true,
      );
      if (epoch != _epoch) return;
      if (changedProfile) {
        await AppRuntimeContainer.instance.presenceCoordinator
            ?.switchPackFromConfig(
              supportDir: (await getApplicationSupportDirectory()).path,
            );
      }
      final profile = activeCompanionNotifier.value.activeProfile;
      final local = currentCompanionPackId;
      final changed = await _sync.sync(
        current: () => epoch == _epoch,
        request: (params) => exchange.call(
          const PartnerLinkTcpTransportConnector(),
          PartnerDeviceExchange.officeMethod,
          params,
        ),
        localId: local ?? profile.packId,
        explicit:
            profile.packChoiceSaved || local != null && local != profile.packId,
      );
      if (changed && epoch == _epoch) {
        await AppRuntimeContainer.instance.presenceCoordinator
            ?.switchPackFromConfig(
              supportDir: (await getApplicationSupportDirectory()).path,
            );
      }
    } on Object {
      // Losing a connection leaves this device's last installed look in place.
    }
  }
}
