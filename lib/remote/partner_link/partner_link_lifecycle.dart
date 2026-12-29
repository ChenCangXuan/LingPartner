/// 进程级配对与同步生产装配。
///
/// 恢复已核对的设备配对或已有账号配对，两类身份相互隔离。
/// 没有凭据时同步层关闭，不把合成授权或空账号当成可用连接。
library;

import 'dart:async';
import 'dart:io';

import 'package:dsh_remote/dsh_remote.dart' show RemoteHost;

import '../../data/partner_data_layer.dart';
import '../../data/sync/office_library.dart';
import 'partner_link_base.dart';
import 'partner_link_connection.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';
import 'partner_link_sync_runtime.dart';
import 'partner_link_transport.dart';
import 'partner_network_preferences.dart';
import 'partner_office_reads.dart';
import 'partner_online_pairing.dart';
import 'partner_phone_account.dart';
import 'partner_work_preview.dart';
import 'partner_work_route.dart';
import 'partner_work_warmup.dart';
import 'personal_replica_pump.dart';

export 'partner_link_connection.dart' show PhonePartnerLink;
export 'partner_work_warmup.dart' show PartnerWorkWarmupRuntime;

/// 由唯一的应用容器提供实时数据层，异步恢复与预热均重新核对。
mixin PartnerLinkLifecycle {
  PartnerDataLayer? get partnerDataLayer;

  static PartnerLinkService get service => PartnerPhoneConnection.service;
  static Future<PartnerLinkAccountContext?> accountProvider() =>
      PartnerPhoneConnection.accountProvider();
  static Future<PartnerLinkAccountContext?> presenceProvider() =>
      PartnerPhoneConnection.presenceProvider();

  // 退出账号、撤销或更换数据层时，迟到的读取不能重新启用旧连接。
  static int _revision = 0;
  static PersonalReplicaPump? _replica;

  static Future<OfficeLibrary?> libraryFor(PartnerWorkPreview preview) async {
    final active = _replica;
    if (active == null ||
        !active.isCurrent() ||
        !active.preview.credential.isSameCredential(preview.credential)) {
      return null;
    }
    final pair = preview.credential;
    final current = await preview.service.current(
      account: pair.account,
      origin: pair.origin,
      accountProvider: preview.accountProvider,
    );
    return identical(active, _replica) &&
            active.isCurrent() &&
            current != null &&
            pair.isSameCredential(current)
        ? active.library
        : null;
  }

  static void refreshSoon() => PartnerPhoneConnection.refreshSoon();

  Future<void> _warm({required bool changed, required bool wifi}) async {
    final epoch = _revision;
    if (changed) {
      await service.workRoute?.pool?.clear();
      PartnerOfficeReads.reset();
      await PartnerPhoneConnection.online.close();
    }
    final account = await accountProvider();
    if (account == null || epoch != _revision) return;
    final link = await service.current(
      account: account.account,
      origin: account.origin,
    );
    if (link == null ||
        epoch != _revision ||
        !link.scopes.contains(PartnerLinkScope.work)) {
      return;
    }
    final layer = partnerDataLayer;
    if (layer != null && link.scopes.containsAll(PartnerLinkScopes.all)) {
      final previous = _replica;
      if (previous == null ||
          !identical(previous.layer, layer) ||
          !previous.preview.credential.isSameCredential(link)) {
        previous?.stop();
        final work = PartnerWorkPreview(
          service,
          link,
          accountProvider: presenceProvider,
        );
        _replica = PersonalReplicaPump(
          work,
          layer,
          () => _revision == epoch && identical(layer, partnerDataLayer),
        );
      }
      _replica?.wake();
    }
    await PartnerWorkWarmupRuntime.onNetworkChanged(unmetered: wifi);
  }

  Future<void> pairPartnerOnline(RemoteHost host) async {
    await PartnerPhoneConnection.online.enroll(service, host);
    await startPartnerSync();
  }

  /// 到自建服务核验现有绑定，不改配对、不发送工作内容、不在验收失败时假报同网成功。
  static Future<String> checkTravel(PartnerLinkCredential pairing) async {
    final pin = await PartnerServerPin.read(service.secretStore, pairing);
    if (pin == null) return '尚未配置外出连接。';
    await PartnerPhoneAccount.currentUser();
    final peer = await PartnerPhoneConnection.online.resolve(pairing);
    if (peer == null) return '外出服务未登录，已保留配对。';
    final probe = PartnerWorkRoute(
      resolve: (_) async => peer,
      onlineReady: (_) => true,
    );
    final check = PhonePartnerLink(
      accountProvider: accountProvider,
      store: service.secretStore,
      workRoute: probe,
    );
    final preview = PartnerWorkPreview(
      check.service,
      pairing,
      accountProvider: accountProvider,
    );
    await preview.fetch(const PartnerLinkTcpTransportConnector());
    return '外出服务已连通。${probe.lastConnection(pairing) ?? '传输路径未测得'}。';
  }

  Future<PartnerLinkSyncRuntime?> startPartnerSync() async {
    final revision = ++_revision;
    _replica?.stop();
    _replica = null;
    PartnerPhoneConnection.stopMonitoring();
    if (Platform.isAndroid) unawaited(PartnerNetworkPreferences.current.load());
    try {
      await PartnerLinkSyncRuntime.release();
      await PartnerPhoneAccount.currentUser();
      final layer = partnerDataLayer;
      if (revision != _revision || layer == null) return null;
      final restored = await PartnerPhoneConnection.phone.restore(
        database: layer.partnerDatabase,
        blobDirectory: Directory(
          '${layer.filesDir}${Platform.pathSeparator}blob_sync',
        ),
      );
      if (restored == null) return null;
      if (revision != _revision) {
        await restored.revokeAll();
        return null;
      }
      await PartnerLinkSyncRuntime.bind(restored);
      if (revision != _revision) return null;
      if (Platform.isAndroid) {
        PartnerPhoneConnection.startMonitoring(_warm);
      }
      return restored;
    } on Object {
      if (revision == _revision) await PartnerLinkSyncRuntime.release();
      return null;
    }
  }

  static Future<void> stopSync({PartnerLinkCredential? revoked}) async {
    _revision++;
    _replica?.stop();
    _replica = null;
    PartnerOfficeReads.reset();
    if (revoked != null) {
      await PartnerWorkWarmupRuntime.onAuthorizationRevoked(
        credential: revoked,
      );
    }
    PartnerPhoneConnection.stopMonitoring();
    await service.workRoute?.pool?.clear();
    await PartnerPhoneConnection.online.close();
    await PartnerLinkSyncRuntime.release();
  }
}
