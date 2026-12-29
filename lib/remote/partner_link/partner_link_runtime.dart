/// 设置页与手动重连入口。冷启动由应用容器直接启动同步。
library;

import 'package:dsh_remote/dsh_remote.dart' show RemoteHost;

import '../../app/runtime/app_runtime_container.dart';
import '../../data/sync/office_library.dart';
import 'partner_cloud_relay.dart';
import 'partner_link_identity.dart';
import 'partner_link_lifecycle.dart';
import 'partner_link_service.dart';
import 'partner_link_sync_runtime.dart';
import 'partner_work_preview.dart';

export 'partner_link_lifecycle.dart' show PhonePartnerLink;

final class PartnerLinkRuntime {
  PartnerLinkRuntime._();

  static PartnerLinkSyncRuntime? get active => PartnerLinkSyncRuntime.active;

  static PartnerLinkService get service => PartnerLinkLifecycle.service;

  static Future<PartnerLinkAccountContext?> accountProvider() =>
      PartnerLinkLifecycle.accountProvider();

  static Future<PartnerLinkAccountContext?> presenceProvider() =>
      PartnerLinkLifecycle.presenceProvider();

  static Future<OfficeLibrary?> libraryFor(PartnerWorkPreview preview) =>
      PartnerLinkLifecycle.libraryFor(preview);

  static void refreshSoon() => PartnerLinkLifecycle.refreshSoon();

  static Future<PartnerLinkSyncRuntime?> startSync() =>
      AppRuntimeContainer.instance.startPartnerSync();

  static Future<void> stopSync({PartnerLinkCredential? revoked}) =>
      PartnerLinkLifecycle.stopSync(revoked: revoked);

  static Future<void> pairOnline(RemoteHost host) =>
      AppRuntimeContainer.instance.pairPartnerOnline(host);

  static Future<String> checkTravel(PartnerLinkCredential pairing) =>
      PartnerLinkLifecycle.checkTravel(pairing);

  /// 立即触发一次云端推拉；没有运行中的同步装配时返回空结果。
  static Future<List<PartnerCloudSyncSummary>> syncCloudNow({
    List<String>? peerDeviceIds,
  }) async {
    final PartnerLinkSyncRuntime? runtime = active;
    if (runtime == null) return const <PartnerCloudSyncSummary>[];
    return runtime.syncCloudNow(peerDeviceIds: peerDeviceIds);
  }
}
