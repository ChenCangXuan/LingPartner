/// 进程级配对与同步生产装配。
///
/// 恢复已核对的设备配对或已有账号配对，两类身份相互隔离。
/// 没有凭据时同步层关闭，不把合成授权或空账号当成可用连接。
library;

import 'dart:async';
import 'dart:io';

import 'package:dsh_remote/dsh_remote.dart' show RemoteHost;

import '../../data/partner_data_layer.dart';
import '../../core/config/app_edition.dart';
import '../../data/db/databases.dart' show PartnerDatabase;
import '../../data/sync/office_library.dart';
import '../../features/leads/domain/lead_models.dart';
import 'partner_cloud_relay_settings.dart';
import 'partner_link_account.dart';
import 'partner_link_base.dart';
import 'partner_link_identity.dart';
import 'partner_link_secret_store.dart';
import 'partner_local_link.dart';
import 'partner_link_service.dart';
import 'partner_link_sync_runtime.dart';
import 'partner_online_client.dart';
import 'partner_online_pairing.dart';
import 'partner_link_transport.dart';
import 'partner_network_preferences.dart';
import 'partner_network_lifecycle.dart';
import 'partner_work_preview.dart';
import 'partner_phone_account.dart';
import 'partner_work_route.dart';
import 'partner_connection_pool.dart';
import 'partner_work_preloader.dart';
import 'partner_office_reads.dart';
import 'personal_replica_pump.dart';

/// 手机设置页与冷启动共用同一个入口。包名沿用原有的凭据键，
/// 平台仅供对端展示，不能把超过协议长度的社区版包名发给对端。
final class PhonePartnerLink {
  PhonePartnerLink({
    required this.accountProvider,
    PartnerLinkSecretStore? store,
    PartnerWorkRoute? workRoute,
    DateTime Function()? now,
  }) : service = PartnerLinkService(
         store: store ?? PlatformPartnerLinkSecretStore.deviceByPlatform(),
         deviceLabel: '这台手机',
         devicePlatform: 'android',
         appChannel: AppEdition.package,
         accountProvider: accountProvider,
         workRoute: workRoute,
         now: now,
       );

  final PartnerLinkAccountProvider accountProvider;
  final PartnerLinkService service;

  /// 只读本机当前账号的既有配对。不创建身份，也不在其他渠道补查或迁移。
  /// 返回未绑定的本地运行时，由调用方核实启动仍有效后再启用。
  Future<PartnerLinkSyncRuntime?> restore({
    required PartnerDatabase database,
    Directory? blobDirectory,
  }) async {
    final account = await accountProvider();
    if (account == null) return null;
    final saved = await service.current(
      account: account.account,
      origin: account.origin,
    );
    if (saved == null || !saved.scopes.contains(PartnerLinkScope.work)) {
      return null;
    }
    final authority = PartnerLinkAuthority(
      service,
      account: saved.account,
      origin: saved.origin,
      accountProvider: accountProvider,
      expectedSessionId: saved.sessionId,
      generation: 1,
      writable: false,
    );
    final relay = account.nearby
        ? null
        : await PartnerCloudRelaySettings(store: service.secretStore).load(
            deviceId: saved.localDeviceId,
            generation: authority.generation,
          );
    // 当面配对只授权查看工作，恢复凭据本身不触发跨端传输。
    return PartnerLinkSyncRuntime.open(
      database: database,
      authority: authority,
      scope: LeadScope(account: authority.workspace, persona: 'default'),
      blobDirectory: blobDirectory,
      cloudRelayConfig: relay,
      autoStartCloudSync: false,
      bindAsActive: false,
    );
  }
}

/// 由唯一的应用容器提供实时数据层，异步恢复与预热均重新核对。
mixin PartnerLinkLifecycle {
  PartnerDataLayer? get partnerDataLayer;

  static final _account = remotePartnerLinkAccountProvider(
    PartnerPhoneAccount.currentUser,
  );
  static Future<PartnerLinkAccountContext?> accountProvider() async =>
      await NearbyDeviceLink(service).selected() ?? await _account();
  // 服务的 current/check 会核实安装密钥、对端、权限和撤销记录。这里仅重读
  // 当前选择，避免每次账号在场检查递归执行另一整套配对检查。
  static Future<PartnerLinkAccountContext?> presenceProvider() async =>
      await NearbyDeviceLink(service).selectionForVerification() ??
      await _account();

  static final _online = PartnerOnlineClient(
    () => PartnerPhoneAccount.account,
    () => service.secretStore,
  );

  static final _phone = PhonePartnerLink(
    accountProvider: presenceProvider,
    workRoute: PartnerWorkRoute(
      resolve: _online.resolve,
      pool: PartnerConnectionPool(),
      allowRemoteReuse: () =>
          PartnerNetworkPreferences.current.concurrency == 0,
      onlineReady: (pairing) =>
          _online.connected(pairing) ||
          (_network?.cellular == true && PartnerPhoneAccount.account != null),
      hasRemoteAccount: () => PartnerPhoneAccount.account != null,
    ),
  );
  static PartnerLinkService get service => _phone.service;

  // 退出账号、撤销或更换数据层时，迟到的读取不能重新启用旧连接。
  static int _revision = 0;
  static PartnerNetworkLifecycle? _network;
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

  static void refreshSoon() => _network?.schedule();

  Future<void> _warm({required bool changed, required bool wifi}) async {
    final epoch = _revision;
    if (changed) {
      await service.workRoute?.pool?.clear();
      PartnerOfficeReads.reset();
      await _online.close();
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
    await _online.enroll(service, host);
    await startPartnerSync();
  }

  /// 到自建服务核验现有绑定，不改配对、不发送工作内容、不在验收失败时假报同网成功。
  static Future<String> checkTravel(PartnerLinkCredential pairing) async {
    final pin = await PartnerServerPin.read(service.secretStore, pairing);
    if (pin == null) return '尚未配置外出连接。';
    await PartnerPhoneAccount.currentUser();
    final peer = await _online.resolve(pairing);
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
    _network?.dispose();
    _network = null;
    if (Platform.isAndroid) unawaited(PartnerNetworkPreferences.current.load());
    try {
      await PartnerLinkSyncRuntime.release();
      await PartnerPhoneAccount.currentUser();
      final layer = partnerDataLayer;
      if (revision != _revision || layer == null) return null;
      final restored = await _phone.restore(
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
        _network = PartnerNetworkLifecycle(_warm)..start();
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
    _network?.dispose();
    _network = null;
    await service.workRoute?.pool?.clear();
    await _online.close();
    await PartnerLinkSyncRuntime.release();
  }
}

/// 主控挂接入口。启动、配对成功、换网与授权撤销时各调用一次。
final class PartnerWorkWarmupRuntime {
  PartnerWorkWarmupRuntime._();

  static PartnerWorkWarmup? _instance;

  static PartnerWorkWarmup get instance => _instance ??= PartnerWorkWarmup(
    service: PartnerLinkLifecycle.service,
    accountProvider: PartnerLinkLifecycle.presenceProvider,
  );

  static Future<void> onStartup() => instance.onStartup();

  static Future<void> onPaired() => instance.onPaired();

  static Future<void> onNetworkChanged({required bool unmetered}) =>
      instance.onNetworkChanged(unmetered: unmetered);

  static Future<void> onAuthorizationRevoked({
    PartnerLinkCredential? credential,
  }) => instance.onAuthorizationRevoked(credential: credential);

  /// 测试替换实例；传空恢复生产装配。
  static void useForTest([PartnerWorkWarmup? warmup]) => _instance = warmup;
}
