import 'dart:io';

import '../../core/config/app_edition.dart';
import '../../data/db/databases.dart' show PartnerDatabase;
import '../../features/leads/domain/lead_models.dart';
import 'partner_cloud_relay_settings.dart';
import 'partner_connection_pool.dart';
import 'partner_link_account.dart';
import 'partner_link_base.dart';
import 'partner_link_identity.dart';
import 'partner_link_secret_store.dart';
import 'partner_link_service.dart';
import 'partner_link_sync_runtime.dart';
import 'partner_local_link.dart';
import 'partner_network_lifecycle.dart';
import 'partner_network_preferences.dart';
import 'partner_online_client.dart';
import 'partner_phone_account.dart';
import 'partner_work_route.dart';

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

/// 预热与同步共用同一套手机配对、连接池及网络状态。
abstract final class PartnerPhoneConnection {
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

  static final online = PartnerOnlineClient(
    () => PartnerPhoneAccount.account,
    () => service.secretStore,
  );

  static final phone = PhonePartnerLink(
    accountProvider: presenceProvider,
    workRoute: PartnerWorkRoute(
      resolve: online.resolve,
      pool: PartnerConnectionPool(),
      allowRemoteReuse: () =>
          PartnerNetworkPreferences.current.concurrency == 0,
      onlineReady: (pairing) =>
          online.connected(pairing) ||
          (_network?.cellular == true && PartnerPhoneAccount.account != null),
      hasRemoteAccount: () => PartnerPhoneAccount.account != null,
    ),
  );
  static PartnerLinkService get service => phone.service;

  static PartnerNetworkLifecycle? _network;

  static void refreshSoon() => _network?.schedule();

  static void startMonitoring(
    Future<void> Function({required bool changed, required bool wifi}) refresh,
  ) {
    _network = PartnerNetworkLifecycle(refresh)..start();
  }

  static void stopMonitoring() {
    _network?.dispose();
    _network = null;
  }
}
