/// 把配对凭据、授权与撤销台账接到同步收发链的生产装配。
///
/// 本文件只接收已经核实过的账号、设备与配对凭据，不读网络消息里的署名。
/// 设备换代、撤权、会话变化或读取失败时，授权端口立即不再给出可用授权。
library;

import 'dart:async';
import 'dart:io';

import '../../core/work/work_types.dart' show WorkScope;
import '../../core/work/work_account_scope.dart';
import '../../data/db/databases.dart';
import '../../data/sync/app_data_sync_recorder.dart';
import '../../data/sync/app_data_sync_service.dart';
import '../../data/sync/blob_budget.dart';
import '../../data/sync/blob_manifest.dart';
import '../../data/sync/change_store.dart';
import '../../data/sync/sync_app_data_store.dart';
import '../../data/sync/sync_change_models.dart';
import '../../data/sync/sync_inbound_applier.dart';
import '../../features/leads/data/app_data_sync_applier.dart';
import '../../features/leads/data/lead_avatar_sync_applier.dart';
import '../../features/leads/data/partner_lead_registry.dart';
import '../../features/leads/domain/lead_models.dart';
import 'blob_transfer.dart';
import 'device_sync.dart';
import 'device_sync_batch.dart';
import 'device_sync_channel.dart';
import 'device_sync_frames.dart';
import 'device_sync_pump.dart';
import 'partner_cloud_relay.dart';
import 'partner_cloud_relay_settings.dart';
import 'partner_link_base.dart';
import 'partner_link_guard.dart';
import 'partner_link_registry_cache.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';

/// 配对凭据到同步授权的映射。
final class PartnerLinkAuthority implements SyncAuthorityPort {
  PartnerLinkAuthority(
    this._service, {
    required this.account,
    required this.origin,
    required this.accountProvider,
    required this.generation,
    this.expectedSessionId,
    this.workspaces = const <String>{},
    Set<String>? kinds,
    Set<String>? writeKinds,
    this.writable = true,
    DateTime Function()? now,
  }) : kinds = kinds ?? kDeviceSyncSupportedKinds.toSet(),
       writeKinds = writeKinds ?? kDeviceSyncSupportedKinds.toSet(),
       _now = now ?? DateTime.now;

  final PartnerLinkService _service;
  final PartnerLinkAccountProvider accountProvider;
  final String account;
  final String origin;
  final int generation;

  /// 已恢复的授权只代表这一轮配对，撤销后重新配对须取得新授权。
  final String? expectedSessionId;
  final Set<String> workspaces;
  final Set<String> kinds;
  final Set<String> writeKinds;
  final bool writable;
  final DateTime Function() _now;

  Future<PartnerLinkCredential?> _current() async {
    final saved = await _service.current(
      account: account,
      origin: origin,
      accountProvider: accountProvider,
    );
    if (saved == null ||
        saved.account != account ||
        saved.origin != origin ||
        saved.channel != _service.appChannel ||
        (expectedSessionId != null && saved.sessionId != expectedSessionId)) {
      return null;
    }
    return saved;
  }

  Future<void> revoke() async {
    if (await _current() == null) return;
    await _service.revoke(
      account: account,
      origin: origin,
      reason: 'sync-revoked',
      accountProvider: accountProvider,
    );
  }

  @override
  Future<SyncAuthority?> read() async {
    final credential = await _current();
    if (credential == null) return null;
    final PartnerLinkStorageScope? scope = await _scopeOf(credential);
    if (scope == null) return null;
    final PartnerLinkVerdict verdict = await _service.check(
      PartnerLinkRequest(
        peerDeviceId: credential.peerDeviceId,
        peerIdentityKey: credential.peerPublicKey,
        sessionId: credential.sessionId,
        account: credential.account,
        origin: credential.origin,
        scope: PartnerLinkScope.work,
        access: PartnerLinkAccess.read,
        issuedAtMs: _now().toUtc().microsecondsSinceEpoch ~/ 1000,
        offline: false,
      ),
      accountProvider: accountProvider,
    );
    if (!verdict.allowed) return null;
    final List<PartnerLinkRevocation> revoked = await _service
        .ledgerFor(scope)
        .all();
    if (revoked.any(
      (r) =>
          r.sessionId == credential.sessionId &&
          r.peerDeviceId == credential.peerDeviceId,
    )) {
      return null;
    }
    final String workspace = this.workspace;
    if (workspace.isEmpty) return null;
    // 读写授权分开给：只读模式不写入任何变化。
    return SyncAuthority(
      deviceId: credential.localDeviceId,
      generation: generation,
      sessionId: credential.sessionId,
      peers: <String, SyncPeerGrant>{
        credential.peerDeviceId: SyncPeerGrant(
          deviceId: credential.peerDeviceId,
          generation: generation,
          readableWorkspaces: <String>{workspace},
          writableWorkspaces: writable ? <String>{workspace} : const <String>{},
          inboundKinds: writable ? writeKinds : const <String>{},
        ),
      },
    );
  }

  Future<PartnerLinkStorageScope?> _scopeOf(
    PartnerLinkCredential credential,
  ) async {
    final PartnerLinkIdentity? identity = await _service.tryIdentity();
    if (identity == null) return null;
    final scope = PartnerLinkStorageScope(
      account: account,
      origin: origin,
      deviceId: identity.deviceId,
      channel: _service.appChannel,
    );
    return scope.accepts(credential) ? scope : null;
  }

  /// 工作区沿用原账号来源。安装渠道只用于选择本机凭据和撤销记录。
  String get workspace {
    if (workspaces.isNotEmpty) return workspaces.first;
    if (origin == nearbyDeviceOrigin) {
      return SyncWorkspace.keyFor(
        WorkAccountScope.local('nearby:$account'),
        'default',
      );
    }
    final roster = WorkAccountScope.account(
      serverUrl: Uri.parse(origin),
      provider: 'lingpartner',
      account: account,
    );
    return SyncWorkspace.keyFor(roster, 'default');
  }
}

/// 一侧完整同步栈：负责人库、待送登记、入站落地与收发会话。
final class PartnerLinkSyncRuntime {
  PartnerLinkSyncRuntime({
    required this.database,
    required this.authority,
    required this.scope,
    required this.deviceId,
    required this.store,
    required this.registry,
    required this.session,
    SyncAppDataStore? appData,
    this.appDataService,
    this.blobTransfer,
    this.cloudSync,
  }) : appData = appData ?? SyncAppDataStore(database);

  final PartnerDatabase database;
  final PartnerLinkAuthority authority;
  final LeadScope scope;
  final String deviceId;
  final SyncChangeStore store;
  final PartnerLeadRegistry registry;
  final DeviceSyncSession session;
  final SyncAppDataStore appData;
  final AppDataSyncService? appDataService;
  final BlobTransferManager? blobTransfer;
  final PartnerCloudSyncBridge? cloudSync;

  /// 当前进程里的生产装配。账号、凭据和负责人库都必须来自真实来源。
  static PartnerLinkSyncRuntime? _active;

  static PartnerLinkSyncRuntime? get active => _active;

  /// 每次写入时重新核实当前授权，缓存的负责人库不能保留旧会话。
  static SyncAuthorityPort get registryAuthority =>
      PartnerLinkRegistryFactoryAuthority(() => active?.authority);

  /// 绑定一份运行时；重复绑定同一实例是幂等，换代或换实例先关闭旧的。
  static Future<void> bind(PartnerLinkSyncRuntime runtime) async {
    final PartnerLinkSyncRuntime? current = _active;
    if (identical(current, runtime)) return;
    if (current != null) await current._close();
    final PartnerDatabase? previous = current?.database;
    if (previous != null && !identical(previous, runtime.database)) {
      PartnerLinkRegistryCache.release(previous);
    }
    _active = runtime;
    await runtime.store.ensureSchema();
  }

  /// 撤权、换代、重连或退出时停止收发，并清掉进程级引用。
  static Future<void> release() async {
    final PartnerLinkSyncRuntime? current = _active;
    _active = null;
    await current?._close();
    final PartnerDatabase? database = current?.database;
    if (database != null) {
      PartnerLinkRegistryCache.release(database);
    }
  }

  Future<void> _close() async {
    await cloudSync?.close();
    for (final DeviceSyncPump pump in _pumps.values.toList(growable: false)) {
      await pump.stop();
    }
    _pumps.clear();
    for (final DeviceSyncConnection connection in List<DeviceSyncConnection>.of(
      _connections,
    )) {
      await session.releaseConnection(connection);
    }
    _connections.clear();
    _cloudFlushInFlight = false;
    _cloudFlushPending = false;
  }

  final List<DeviceSyncConnection> _connections = <DeviceSyncConnection>[];
  final Map<String, DeviceSyncPump> _pumps = <String, DeviceSyncPump>{};
  bool _cloudFlushInFlight = false;
  bool _cloudFlushPending = false;

  /// 由已核实的配对连接调用，之后才能收发同步帧。
  DeviceSyncConnection openConnection({
    required String connectionId,
    required String peerDeviceId,
    required int peerGeneration,
    DeviceSyncFrameChannel? channel,
    String? workspace,
  }) {
    final DeviceSyncConnection connection = DeviceSyncConnection(
      connectionId: connectionId,
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
    );
    _connections.add(connection);
    if (channel != null) {
      final DeviceSyncPump pump = DeviceSyncPump(
        session: session,
        connection: connection,
        channel: channel,
        workspace: workspace ?? scope.account,
      );
      _pumps[connectionId] = pump;
      unawaited(pump.start());
    }
    return connection;
  }

  DeviceSyncPump? pumpFor(DeviceSyncConnection connection) =>
      _pumps[connection.connectionId];

  Future<void> waitHandshaken(DeviceSyncConnection connection) async {
    final DeviceSyncPump? pump = pumpFor(connection);
    if (pump == null) return;
    await pump.handshaken;
  }

  /// 本地新写入后主动推送待送变化。
  Future<void> flushOutbound([DeviceSyncConnection? only]) async {
    if (only != null) {
      final DeviceSyncPump? pump = pumpFor(only);
      if (pump != null) await pump.drainOutbound();
    } else {
      for (final DeviceSyncPump pump in _pumps.values.toList(growable: false)) {
        await pump.drainOutbound();
      }
    }
    unawaited(_flushCloudOutbound());
  }

  Future<void> _flushCloudOutbound() async {
    final PartnerCloudSyncBridge? cloud = cloudSync;
    if (cloud == null) return;
    if (_cloudFlushInFlight) {
      _cloudFlushPending = true;
      return;
    }
    _cloudFlushInFlight = true;
    try {
      do {
        _cloudFlushPending = false;
        final SyncAuthority? auth = await authority.read();
        if (auth == null || !auth.isUsable) break;
        for (final String peerId in auth.peers.keys) {
          await cloud.pushToPeer(peerId);
        }
      } while (_cloudFlushPending);
    } on Object {
      // 后台推送失败不改本地待送账本，各轮摘要记录真实原因。
    } finally {
      _cloudFlushInFlight = false;
    }
  }

  /// 立即执行一次云端推送与拉取；未装配云端中继时返回空结果。
  Future<List<PartnerCloudSyncSummary>> syncCloudNow({
    List<String>? peerDeviceIds,
  }) async {
    final PartnerCloudSyncBridge? cloud = cloudSync;
    if (cloud == null) return const <PartnerCloudSyncSummary>[];
    final List<String> peers;
    if (peerDeviceIds != null) {
      peers = peerDeviceIds.toList(growable: false);
    } else {
      final SyncAuthority? auth = await authority.read();
      peers = auth == null || !auth.isUsable
          ? const <String>[]
          : auth.peers.keys.toList(growable: false);
    }
    final List<PartnerCloudSyncSummary> summaries = <PartnerCloudSyncSummary>[];
    for (final String peerId in peers) {
      summaries.add(await cloud.pushToPeer(peerId));
    }
    summaries.add(await cloud.pullInbound());
    return summaries;
  }

  /// 主动向对端拉取指定位置之后的变化。
  Future<void> requestPull(
    DeviceSyncConnection connection, {
    int afterSeq = 0,
    int limit = 100,
  }) async {
    final DeviceSyncPump? pump = pumpFor(connection);
    if (pump != null) {
      await pump.requestPull(afterSeq: afterSeq, limit: limit);
    }
  }

  /// 撤权时关闭全部会话连接；授权端口随后也会拒绝新的读写。
  Future<void> revokeAll() async => _close();

  static Future<PartnerLinkSyncRuntime> open({
    required PartnerDatabase database,
    required PartnerLinkAuthority authority,
    required LeadScope scope,
    Directory? blobDirectory,
    BlobTransferManager? blobTransfer,
    PartnerCloudRelayConfig? cloudRelayConfig,
    PartnerRelayHttpPort? cloudRelayHttp,
    String? cloudSyncWorkspace,
    Duration cloudSyncHeartbeat = const Duration(seconds: 20),
    bool autoStartCloudSync = true,
    bool bindAsActive = true,
  }) async {
    final SyncChangeStore store = SyncChangeStore(database);
    await store.ensureSchema();
    final identity = await authority._service.tryIdentity();
    // 建表和读取中继配置期间可能退出或撤销。绑定前再核对同一份配对。
    final credential =
        authority.expectedSessionId != null || cloudRelayConfig != null
        ? await authority._current()
        : null;
    if (authority.expectedSessionId != null &&
        (credential == null ||
            identity == null ||
            identity.deviceId != credential.localDeviceId ||
            identity.publicKey != credential.localPublicKey)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '配对已变化，请重新确认当前连接。',
      );
    }
    final PartnerLeadRegistry registry = PartnerLinkRegistryCache.of(
      database,
      authority: registryAuthority,
      workScopeProvider: (LeadScope requested) async => <WorkScope>{
        (account: scope.account, persona: scope.persona),
      },
      registryKey: 'partner-link-sync-runtime',
    );
    final SyncAppDataStore appData = SyncAppDataStore(database);
    final AppDataSyncRecorder recorder = AppDataSyncRecorder(
      authority: authority,
      prepareSchema: store.ensureSchema,
      append: ({
        required SyncOutboxHeader header,
        required SyncPayloadEncoder encode,
      }) => store.appendOutbox(header: header, encode: encode),
    );
    final AppDataSyncService appDataService = AppDataSyncService(
      store: store,
      data: appData,
      recorder: recorder,
      authority: authority,
    );
    final SyncInboundApplier applier = CompositeSyncApplier(
      avatar: LeadAvatarSyncApplier(registry),
      appData: AppDataSyncApplier(store: appData, registry: registry),
    );
    final DeviceSyncSession session = DeviceSyncSession(
      store: store,
      authority: authority,
      applier: applier,
    );
    PartnerCloudSyncBridge? cloudSync;
    if (cloudRelayConfig != null) {
      if (identity == null ||
          credential == null ||
          credential.sessionId.trim().isEmpty ||
          identity.deviceId != credential.localDeviceId ||
          identity.publicKey != credential.localPublicKey ||
          !isPartnerLinkIdentityKey(identity.privateKey) ||
          !isPartnerLinkIdentityKey(identity.publicKey) ||
          !isPartnerLinkIdentityKey(credential.localPublicKey) ||
          !isPartnerLinkIdentityKey(credential.peerPublicKey) ||
          cloudRelayConfig.deviceId != identity.deviceId ||
          cloudRelayConfig.generation != authority.generation) {
        throw StateError('云端中继配置与本机已核实的配对身份不符');
      }
      final String? normalizedUrl = normalizePartnerCloudRelayUrl(
        cloudRelayConfig.baseUrl,
      );
      final String? normalizedToken = normalizePartnerCloudRelayToken(
        cloudRelayConfig.token,
      );
      if (normalizedUrl == null || normalizedToken == null) {
        throw StateError('云端中继地址或令牌格式无效');
      }
      final String syncWorkspace = cloudSyncWorkspace ?? authority.workspace;
      if (syncWorkspace.trim().isEmpty) {
        throw StateError('云端同步范围为空');
      }
      final PartnerRelayHttpPort relayHttp =
          cloudRelayHttp ?? PartnerRelayHttpClient();
      cloudSync = PartnerCloudSyncBridge(
        session: session,
        http: relayHttp,
        config: PartnerCloudRelayConfig(
          baseUrl: normalizedUrl,
          deviceId: cloudRelayConfig.deviceId,
          generation: cloudRelayConfig.generation,
          token: normalizedToken,
        ),
        myPrivateKeyBase64: identity.privateKey,
        peerPublicKeyResolver: (String peerDeviceId) async {
          final live = await authority._current();
          if (live == null || live.peerDeviceId != peerDeviceId) return null;
          return live.peerPublicKey;
        },
        peerGenerationResolver: (String peerDeviceId) async {
          final SyncAuthority? auth = await authority.read();
          return auth?.grantFor(peerDeviceId)?.generation;
        },
        workspace: syncWorkspace,
        localSessionId: credential.sessionId,
        heartbeatInterval: cloudSyncHeartbeat,
        peerDeviceIdsResolver: () async {
          final SyncAuthority? auth = await authority.read();
          return auth == null || !auth.isUsable
              ? const <String>[]
              : auth.peers.keys.toList(growable: false);
        },
        authorizationGuard: () async {
          final SyncAuthority? auth = await authority.read();
          return auth != null && auth.isUsable;
        },
      );
    }
    final PartnerLinkSyncRuntime runtime = PartnerLinkSyncRuntime(
      database: database,
      authority: authority,
      scope: scope,
      // 未配对的离线装配不声明设备身份，工作区名称不能充当设备号。
      deviceId: identity?.deviceId ?? '',
      store: store,
      registry: registry,
      session: session,
      appData: appData,
      appDataService: appDataService,
      blobTransfer:
          blobTransfer ??
          (blobDirectory == null
              ? null
              : createBlobTransfer(
                  authority: authority,
                  storageRoot: blobDirectory,
                )),
      cloudSync: cloudSync,
    );
    if (bindAsActive) await bind(runtime);
    if (cloudSync != null && autoStartCloudSync) {
      cloudSync.startBackgroundSync();
    }
    return runtime;
  }

  /// 装配附件传输管理器：授权、存储根与预算策略都来自真实运行参数。
  static BlobTransferManager createBlobTransfer({
    required SyncAuthorityPort authority,
    required Directory storageRoot,
    BlobTrafficPolicy policy = const BlobTrafficPolicy(),
    BlobTrafficLedger? ledger,
    int maxFrameBytes = kBlobDefaultMaxFrameBytes,
    DateTime Function()? clock,
    Future<int?> Function()? freeDiskBytes,
    BlobCloudBalanceProvider? cloudBalanceProvider,
    void Function(BlobTransferLogEntry entry)? logger,
  }) => BlobTransferManager(
    authority: authority,
    storageRoot: storageRoot,
    policy: policy,
    ledger: ledger,
    maxFrameBytes: maxFrameBytes,
    clock: clock,
    freeDiskBytes: freeDiskBytes,
    cloudBalanceProvider: cloudBalanceProvider,
    logger: logger,
  );

  Future<BlobHandshakeResult> handleBlobHello(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) async {
    final BlobTransferManager? manager = blobTransfer;
    if (manager == null) {
      return const BlobHandshakeResult(
        accepted: false,
        version: kBlobTransferProtocolVersion,
        maxFrameBytes: 0,
        reason: 'unconfigured',
      );
    }
    return manager.handleHello(connection, raw);
  }

  /// 接收一帧附件消息；未装配附件目录时如实拒绝。
  Future<BlobTransferReceipt> receiveBlobFrame(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) async {
    final BlobTransferManager? manager = blobTransfer;
    if (manager == null) {
      return const BlobTransferReceipt(code: BlobTransferCode.unavailable);
    }
    return manager.handleFrame(connection, raw);
  }

  /// 发送附件或预览；发送前由管理器核对授权、预算与受限策略。
  Future<BlobTransferResult> sendBlob({
    required DeviceSyncConnection connection,
    required BlobManifest manifest,
    required File source,
    required BlobFrameSender sender,
    required BlobLinkPath actualPath,
    bool automatic = true,
    bool manual = false,
    bool userConfirmedRelay = false,
    bool allowRestrictedOriginal = false,
    List<BlobRange>? peerReceivedRanges,
    bool usePeerAckRanges = false,
    int maxFrameAttempts = 1,
  }) async {
    final BlobTransferManager? manager = blobTransfer;
    if (manager == null) {
      return BlobTransferResult(
        code: BlobTransferCode.unavailable,
        blobId: manifest.blobId,
      );
    }
    return manager.sendBlob(
      connection: connection,
      manifest: manifest,
      source: source,
      sender: sender,
      actualPath: actualPath,
      automatic: automatic,
      manual: manual,
      userConfirmedRelay: userConfirmedRelay,
      allowRestrictedOriginal: allowRestrictedOriginal,
      peerReceivedRanges: peerReceivedRanges,
      usePeerAckRanges: usePeerAckRanges,
      maxFrameAttempts: maxFrameAttempts,
    );
  }
}
