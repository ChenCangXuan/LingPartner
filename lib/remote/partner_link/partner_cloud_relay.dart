/// 云端密文暂存客户端与加密桥接（工单 22 第 3 条）。
///
/// 端到端加密只用仓内已维护的 `package:cryptography`：
/// 一次性 X25519 密钥对与对端钉住的身份公钥做 ECDH，经 HKDF-SHA256 派生密钥，
/// 再用 XChaCha20-Poly1305 密封。AAD 绑定收发身份、工作范围与序号区间防篡改。
/// 云端只存收件/发件设备路由、优先级、密文长度与连续确认游标，永远解不开正文。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'device_sync.dart';
import 'device_sync_batch.dart';
import 'device_sync_frames.dart';

part 'partner_cloud_relay_http.dart';
part 'partner_cloud_relay_seal.dart';

const int kPartnerRelayMaxCipherBytes = 400 * 1024;

/// 发端把一批同步帧暂存到云端后的真实阶段。
enum PartnerCloudStage {
  stagedInCloud,
  peerConfirmed,
  offlineKeptLocal,
  storageFull,
}

class PartnerCloudRelayConfig {
  const PartnerCloudRelayConfig({
    required this.baseUrl,
    required this.deviceId,
    required this.generation,
    required this.token,
  });

  final String baseUrl;
  final String deviceId;
  final int generation;
  final String token;

  PartnerCloudRelayConfig copyWith({
    String? deviceId,
    int? generation,
    String? token,
  }) => PartnerCloudRelayConfig(
    baseUrl: baseUrl,
    deviceId: deviceId ?? this.deviceId,
    generation: generation ?? this.generation,
    token: token ?? this.token,
  );
}

class PartnerCloudEnvelope {
  const PartnerCloudEnvelope({
    required this.itemId,
    required this.fromDevice,
    required this.fromGeneration,
    required this.seqStart,
    required this.seqEnd,
    required this.priority,
    required this.isControl,
    required this.sealedBox,
    required this.ackedUpTo,
  });

  final String itemId;
  final String fromDevice;
  final int fromGeneration;
  final int seqStart;
  final int seqEnd;
  final int priority;
  final bool isControl;
  final String sealedBox;
  final int ackedUpTo;

  factory PartnerCloudEnvelope.fromJson(Map<String, Object?> raw) =>
      PartnerCloudEnvelope(
        itemId: raw['itemId'] as String,
        fromDevice: raw['fromDevice'] as String,
        fromGeneration: (raw['fromGeneration'] as num).toInt(),
        seqStart: (raw['seqStart'] as num).toInt(),
        seqEnd: (raw['seqEnd'] as num).toInt(),
        priority: (raw['priority'] as num).toInt(),
        isControl: raw['isControl'] == true,
        sealedBox: raw['sealedBox'] as String,
        ackedUpTo: (raw['ackedUpTo'] as num?)?.toInt() ?? 0,
      );
}

class PartnerRelayHttpException implements Exception {
  const PartnerRelayHttpException(this.statusCode, this.code);

  final int statusCode;
  final String code;

  bool get isStorageFull => statusCode == 507 || code == 'storage_full';
  bool get isOffline =>
      code == 'socket_exception' ||
      code == 'timeout' ||
      code == 'handshake_exception' ||
      code == 'network_unavailable';

  @override
  String toString() => 'PartnerRelayHttpException($statusCode, $code)';
}

/// 与云端中继 HTTP API 的窄口，方便测试替身和受管网关复用。
abstract interface class PartnerRelayHttpPort {
  Future<void> registerDevice(PartnerCloudRelayConfig device);

  Future<void> deposit({
    required PartnerCloudRelayConfig from,
    required String toDevice,
    required int toGeneration,
    required Map<String, Object?> envelope,
  });

  Future<List<PartnerCloudEnvelope>> pull(
    PartnerCloudRelayConfig config, {
    int limit = 100,
  });

  Future<int> ack({
    required PartnerCloudRelayConfig config,
    required String fromDevice,
    required int fromGeneration,
    required int ackedUpTo,
  });

  Future<int> ackMetaItems(
    PartnerCloudRelayConfig config,
    List<String> itemIds,
  );

  Future<void> revokeSelfGeneration(
    PartnerCloudRelayConfig config, {
    required int targetGeneration,
  });
}

/// 本端云端收发一轮的结果汇总。
class PartnerCloudSyncSummary {
  const PartnerCloudSyncSummary({
    required this.stagedBatches,
    required this.inboundApplied,
    required this.acksApplied,
    required this.offline,
    required this.storageFull,
    required this.message,
    this.errorCode,
  });

  final int stagedBatches;
  final int inboundApplied;
  final int acksApplied;
  final bool offline;
  final bool storageFull;
  final String message;
  final String? errorCode;

  /// 本轮是否有任何未完成或失败的部分（不把失败伪装成没有新内容）。
  bool get failed => offline || storageFull || errorCode != null;
}

/// 云端密文中继与真实 `DeviceSyncSession` 的桥接器。
///
/// 发送：从真实 `nextOutbound` 取本端尚未被对端确认的批次 → 加密上传云端 →
/// 调 `markDelivered` 只登记「本次连接已送出」，**不改对端确认游标**。
/// 只有对端真正落库并回传 `changes.ack` 经 `session.handleAck` 写入游标后，
/// 发送端本地游标才前进。
class PartnerCloudSyncBridge {
  PartnerCloudSyncBridge({
    required this.session,
    required this.http,
    required this.config,
    required this.myPrivateKeyBase64,
    required this.peerPublicKeyResolver,
    required this.peerGenerationResolver,
    required this.workspace,
    required this.localSessionId,
    this.heartbeatInterval = const Duration(seconds: 20),
    this.peerDeviceIdsResolver,
    this.authorizationGuard,
  }) : _bridgeTag =
           '${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(Object())}';

  final DeviceSyncSession session;
  final PartnerRelayHttpPort http;
  final PartnerCloudRelayConfig config;
  final String myPrivateKeyBase64;
  final Future<String?> Function(String peerDeviceId) peerPublicKeyResolver;
  final Future<int?> Function(String peerDeviceId) peerGenerationResolver;
  final String workspace;

  /// 本端本地 `SyncAuthority.sessionId`（必须与 `session` 授权端口一致）。
  final String localSessionId;
  final Duration heartbeatInterval;

  /// 后台周期同步时的对端列表来源；为空时后台只拉取收件箱。
  final Future<List<String>> Function()? peerDeviceIdsResolver;

  /// 当前配对授权是否仍有效；为空时沿用调用方的解析器判定。
  final Future<bool> Function()? authorizationGuard;

  final String _bridgeTag;
  final Map<String, DeviceSyncConnection> _connections =
      <String, DeviceSyncConnection>{};
  final Set<String> _processedInboundItems = <String>{};
  Future<void> _serial = Future<void>.value();
  Timer? _timer;
  int _connectionSeq = 0;
  int _outboundItemSeq = 0;
  int _ackItemSeq = 0;
  bool _registered = false;
  bool _closed = false;
  bool _cycleInFlight = false;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final Future<T> run = _serial.then((_) => action());
    _serial = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  PartnerCloudSyncSummary _closedSummary() => const PartnerCloudSyncSummary(
    stagedBatches: 0,
    inboundApplied: 0,
    acksApplied: 0,
    offline: false,
    storageFull: false,
    errorCode: 'closed',
    message: '云端同步已经停止。',
  );

  Future<bool> _authorized() async {
    final Future<bool> Function()? guard = authorizationGuard;
    if (guard == null) return true;
    try {
      return await guard();
    } on Object {
      return false;
    }
  }

  PartnerCloudSyncSummary _authorizationSummary(String message) =>
      PartnerCloudSyncSummary(
        stagedBatches: 0,
        inboundApplied: 0,
        acksApplied: 0,
        offline: false,
        storageFull: false,
        errorCode: 'authorization_unavailable',
        message: message,
      );

  DeviceSyncConnection _connFor(String peerId, int peerGen) {
    final String key = '$peerId/$peerGen';
    final DeviceSyncConnection? c = _connections[key];
    if (c != null && c.isLive) return c;
    final DeviceSyncConnection created = DeviceSyncConnection(
      connectionId:
          'cloud-bridge/${config.deviceId}/$key/$_bridgeTag-${++_connectionSeq}',
      peerDeviceId: peerId,
      peerGeneration: peerGen,
    );
    _connections[key] = created;
    return created;
  }

  /// 为指定对端在本端建立云端桥接连接上的本地握手租约。
  Future<bool> ensureLease(String peerId, int peerGen) =>
      _serialized(() => _ensureLease(peerId, peerGen));

  Future<bool> _ensureLease(String peerId, int peerGen) async {
    if (_closed || peerGen < 1) return false;
    final DeviceSyncConnection conn = _connFor(peerId, peerGen);
    final DeviceSyncHandshake hs = await session.handleHello(
      conn,
      <Object?, Object?>{
        'v': kDeviceSyncVersion,
        'type': DeviceSyncFrameType.hello,
        'device': peerId,
        'generation': peerGen,
        'session': localSessionId,
        'workspace': workspace,
        'minVersion': kDeviceSyncVersion,
        'kinds': kDeviceSyncSupportedKinds,
      },
    );
    return hs.accepted;
  }

  Future<void> _ensureRegisteredLocked() async {
    if (_registered) return;
    await http.registerDevice(config);
    _registered = true;
  }

  void _rememberProcessed(String itemId) {
    _processedInboundItems.add(itemId);
    if (_processedInboundItems.length > 512) {
      _processedInboundItems.remove(_processedInboundItems.first);
    }
  }

  /// 向指定已配对对端推送本端未确认变化到云端暂存。
  Future<PartnerCloudSyncSummary> pushToPeer(String peerDeviceId) =>
      _serialized(() => _pushToPeerLocked(peerDeviceId));

  Future<PartnerCloudSyncSummary> _pushToPeerLocked(String peerDeviceId) async {
    if (_closed) return _closedSummary();
    if (!await _authorized()) {
      return _authorizationSummary('当前配对授权已失效或已撤销，停止云端同步。');
    }
    int staged = 0;
    bool storageFull = false;
    bool offline = false;
    bool unauthorized = false;
    String? errorCode;
    try {
      final int? peerGen = await peerGenerationResolver(peerDeviceId);
      final String? peerPub = await peerPublicKeyResolver(peerDeviceId);
      if (peerGen == null ||
          peerGen < 1 ||
          peerPub == null ||
          peerPub.isEmpty) {
        return const PartnerCloudSyncSummary(
          stagedBatches: 0,
          inboundApplied: 0,
          acksApplied: 0,
          offline: false,
          storageFull: false,
          errorCode: 'authorization_unavailable',
          message: '没有可写的配对设备授权。',
        );
      }
      if (!await _ensureLease(peerDeviceId, peerGen)) {
        return const PartnerCloudSyncSummary(
          stagedBatches: 0,
          inboundApplied: 0,
          acksApplied: 0,
          offline: false,
          storageFull: false,
          errorCode: 'authorization_unavailable',
          message: '当前授权不支持向该设备同步。',
        );
      }
      await _ensureRegisteredLocked();
      final DeviceSyncConnection conn = _connFor(peerDeviceId, peerGen);
      for (int round = 0; round < 64; round++) {
        final DeviceSyncOutboundBatch batch = await session.nextOutbound(
          connection: conn,
          peerDeviceId: peerDeviceId,
          peerGeneration: peerGen,
          workspace: workspace,
        );
        if (batch.isEmpty || batch.frame.isEmpty) break;
        final String type = '${batch.frame['type'] ?? ''}';
        final int seqEnd = type == DeviceSyncFrameType.changesPush
            ? batch.upToSeq
            : (batch.snapshotBoundarySeq ?? 1);
        final int seqStart = type == DeviceSyncFrameType.changesPush
            ? (batch.entries.isEmpty ? seqEnd : batch.entries.first.seq)
            : seqEnd;
        final int priority = _priorityFor(type, batch);
        final Map<String, Object?> payload = batch.trailingFrames.isEmpty
            ? batch.frame
            : <String, Object?>{
                'frames': <Map<String, Object?>>[
                  batch.frame,
                  ...batch.trailingFrames,
                ],
              };
        final String sealed = await PartnerRelaySeal.seal(
          frame: payload,
          recipientPublicKeyBase64: peerPub,
          senderDeviceId: config.deviceId,
          recipientDeviceId: peerDeviceId,
          workspace: workspace,
          seqStart: seqStart,
          seqEnd: seqEnd,
          priority: priority,
        );
        if (sealed.length > 440 * 1024) {
          throw const PartnerRelayHttpException(413, 'frame_too_large');
        }
        final String itemId = 'b-$seqEnd-${++_outboundItemSeq}-$_bridgeTag';
        await http.deposit(
          from: config,
          toDevice: peerDeviceId,
          toGeneration: peerGen,
          envelope: <String, Object?>{
            'itemId': itemId,
            'seqStart': seqStart,
            'seqEnd': seqEnd,
            'priority': priority,
            'isControl': priority <= 2,
            'sealedBox': sealed,
          },
        );
        await session.markDelivered(conn, batch);
        staged++;
      }
    } on PartnerRelayHttpException catch (e) {
      storageFull = e.isStorageFull;
      offline = e.isOffline;
      unauthorized = e.statusCode == 401 || e.statusCode == 403;
      if (unauthorized) _registered = false;
      errorCode = e.code.isEmpty ? 'http_${e.statusCode}' : e.code;
    } on Object {
      errorCode = 'cloud_sync_unavailable';
    }
    final bool failed = errorCode != null;
    return PartnerCloudSyncSummary(
      stagedBatches: staged,
      inboundApplied: 0,
      acksApplied: 0,
      offline: offline,
      storageFull: storageFull,
      errorCode: errorCode,
      message: failed
          ? unauthorized
                ? '云端中继没有接受当前设备的授权，请核对中继配置与配对状态。'
                : offline
                ? '云端暂时不可用，内容仍保存在本机，尚未送到对方。'
                : storageFull
                ? '云端暂存空间已满，普通内容暂缓上传，停止、撤回等优先通知仍可送达。'
                : staged > 0
                ? '部分内容已加密暂存到云端，剩余内容仍在本机，稍后会重试。'
                : '这次云端暂存没有完成，内容仍保存在本机。'
          : staged > 0
          ? '已加密暂存到云端，对方开机接收确认前不算送达。'
          : '本端没有新的待同步内容。',
    );
  }

  /// 拉取云端发给我的密文，解密后交真实 `DeviceSyncSession` 落库；
  /// 只有真实落库、核对连续游标并把回执送返发送端后，才向云端 ack 释放密文。
  Future<PartnerCloudSyncSummary> pullInbound() =>
      _serialized(_pullInboundLocked);

  Future<PartnerCloudSyncSummary> _pullInboundLocked() async {
    if (_closed) return _closedSummary();
    if (!await _authorized()) {
      return _authorizationSummary('当前配对授权已失效或已撤销，停止云端同步。');
    }
    int applied = 0;
    int acksApplied = 0;
    bool offline = false;
    bool storageFull = false;
    bool unauthorized = false;
    bool ackRetryPending = false;
    String? errorCode;
    try {
      await _ensureRegisteredLocked();
      final List<PartnerCloudEnvelope> items = await http.pull(config);
      final Map<String, int> maxSeqToAckBySource = <String, int>{};
      final Map<String, int> genBySource = <String, int>{};

      final List<String> ackedMetaIds = <String>[];
      for (final PartnerCloudEnvelope env in items) {
        if (_closed) break;
        // priority=0 仅用于中继自身的 changes.ack 回执信封，与业务同步序号完全分离。
        if (env.priority == 0) {
          if (_processedInboundItems.contains(env.itemId)) {
            ackedMetaIds.add(env.itemId);
            continue;
          }
          final Map<String, Object?> opened;
          try {
            opened = await PartnerRelaySeal.open(
              sealedBoxBase64: env.sealedBox,
              recipientPrivateKeyBase64: myPrivateKeyBase64,
              senderDeviceId: env.fromDevice,
              recipientDeviceId: config.deviceId,
              workspace: workspace,
              seqStart: 1,
              seqEnd: 1,
              priority: 0,
            );
          } on Object {
            // 密文损坏或密钥不符：绝不确认释放，绝不向云端 ack。
            continue;
          }
          if (opened['type'] != DeviceSyncFrameType.changesAck) continue;
          if (!await _ensureLease(env.fromDevice, env.fromGeneration)) {
            continue;
          }
          final DeviceSyncResult r = await session.handleAck(
            _connFor(env.fromDevice, env.fromGeneration),
            opened,
          );
          if (r == DeviceSyncResult.ok) {
            acksApplied++;
            _rememberProcessed(env.itemId);
            ackedMetaIds.add(env.itemId);
          }
          continue;
        }

        final String srcKey = '${env.fromDevice}:${env.fromGeneration}';
        genBySource[srcKey] = env.fromGeneration;
        final int beforeAck = await session.ackedSeqFor(
          workspace: workspace,
          peerDeviceId: env.fromDevice,
          peerGeneration: env.fromGeneration,
        );
        int afterAck = beforeAck;
        final bool alreadyApplied = beforeAck >= env.seqEnd;

        if (!alreadyApplied) {
          final Map<String, Object?> opened;
          try {
            opened = await PartnerRelaySeal.open(
              sealedBoxBase64: env.sealedBox,
              recipientPrivateKeyBase64: myPrivateKeyBase64,
              senderDeviceId: env.fromDevice,
              recipientDeviceId: config.deviceId,
              workspace: workspace,
              seqStart: env.seqStart,
              seqEnd: env.seqEnd,
              priority: env.priority,
            );
          } on Object {
            // 任何解密/格式失败都不推进、不确认、释放给云端。
            continue;
          }
          if (!await _ensureLease(env.fromDevice, env.fromGeneration)) continue;
          final List<Map<String, Object?>> frames = opened['frames'] is List
              ? <Map<String, Object?>>[
                  for (final Object? f in opened['frames'] as List)
                    (f as Map).map((Object? k, Object? v) => MapEntry('$k', v)),
                ]
              : <Map<String, Object?>>[opened];
          bool okAll = true;
          for (final Map<String, Object?> frame in frames) {
            final DeviceSyncReceipt receipt = await _handleFrame(
              env.fromDevice,
              env.fromGeneration,
              frame,
            );
            if (receipt.result != DeviceSyncResult.ok) {
              okAll = false;
              break;
            }
          }
          if (!okAll) {
            // 缺口或授权未过：当前批次未确认，后面同流业务批次也不能跳号确认。
            continue;
          }
          applied++;
          afterAck = await session.ackedSeqFor(
            workspace: workspace,
            peerDeviceId: env.fromDevice,
            peerGeneration: env.fromGeneration,
          );
        } else if (!await _ensureLease(env.fromDevice, env.fromGeneration)) {
          continue;
        }

        if (afterAck >= env.seqEnd) {
          final int maxSeen = await session.maxInboundSeqFor(
            workspace: workspace,
            peerDeviceId: env.fromDevice,
            peerGeneration: env.fromGeneration,
          );
          final Map<String, Object?> ackFrame = DeviceSyncAck(
            header: DeviceSyncFrameHeader(
              type: DeviceSyncFrameType.changesAck,
              deviceId: config.deviceId,
              generation: config.generation,
              sessionId: localSessionId,
              workspace: workspace,
            ),
            upToSeq: afterAck,
            maxSeen: maxSeen > afterAck ? maxSeen : afterAck,
          ).toJson();
          bool ackSent = false;
          try {
            await _sendAckBack(env.fromDevice, env.fromGeneration, ackFrame);
            ackSent = true;
          } on PartnerRelayHttpException catch (e) {
            if (e.isOffline) offline = true;
            if (e.statusCode == 401 || e.statusCode == 403) {
              unauthorized = true;
            }
            errorCode ??= e.code.isEmpty ? 'http_${e.statusCode}' : e.code;
          } on Object {
            errorCode ??= 'ack_not_sent';
          }
          if (ackSent) {
            final int prev = maxSeqToAckBySource[srcKey] ?? 0;
            maxSeqToAckBySource[srcKey] = afterAck > prev ? afterAck : prev;
          } else {
            ackRetryPending = true;
          }
        }
      }

      if (ackedMetaIds.isNotEmpty) {
        await http.ackMetaItems(config, ackedMetaIds);
      }
      for (final MapEntry<String, int> e in maxSeqToAckBySource.entries) {
        final int idx = e.key.lastIndexOf(':');
        final String from = e.key.substring(0, idx);
        final int gen =
            genBySource[e.key] ?? int.parse(e.key.substring(idx + 1));
        await http.ack(
          config: config,
          fromDevice: from,
          fromGeneration: gen,
          ackedUpTo: e.value,
        );
      }
    } on PartnerRelayHttpException catch (e) {
      offline = e.isOffline;
      storageFull = e.isStorageFull;
      unauthorized = e.statusCode == 401 || e.statusCode == 403;
      if (unauthorized) _registered = false;
      errorCode ??= e.code.isEmpty ? 'http_${e.statusCode}' : e.code;
    } on Object {
      errorCode ??= 'cloud_sync_unavailable';
    }
    final bool failed = errorCode != null;
    return PartnerCloudSyncSummary(
      stagedBatches: 0,
      inboundApplied: applied,
      acksApplied: acksApplied,
      offline: offline,
      storageFull: storageFull,
      errorCode: errorCode,
      message: ackRetryPending
          ? applied > 0
                ? '已收到并处理云端更新，回执暂未送出，稍后会自动重试。'
                : '这次云端回执没有送出，稍后会自动重试。'
          : failed
          ? unauthorized
                ? '云端中继没有接受当前设备的授权，请核对中继配置与配对状态。'
                : offline
                ? '暂时连不上云端，稍后重试补收。'
                : storageFull
                ? '云端暂存空间已满，暂时不能收取更多云端内容。'
                : applied > 0 || acksApplied > 0
                ? '已接收并保存对方的更新，剩余内容稍后会重试。'
                : '这次云端收取没有完成，稍后会自动重试。'
          : applied > 0 || acksApplied > 0
          ? '已接收并保存对方的更新。'
          : '暂时没有新的云端更新。',
    );
  }

  Future<DeviceSyncReceipt> _handleFrame(
    String fromDevice,
    int fromGeneration,
    Map<String, Object?> frame,
  ) async {
    final DeviceSyncConnection conn = _connFor(fromDevice, fromGeneration);
    final Map<Object?, Object?> raw =
        jsonDecode(jsonEncode(frame)) as Map<Object?, Object?>;
    final String type = '${frame['type'] ?? ''}';
    switch (type) {
      case DeviceSyncFrameType.changesPush:
        return session.handlePush(conn, raw);
      case DeviceSyncFrameType.snapshotManifest:
        return session.handleSnapshotManifest(conn, raw);
      case DeviceSyncFrameType.snapshotChunk:
        return session.handleSnapshotChunk(conn, raw);
      case DeviceSyncFrameType.changesAck:
        final DeviceSyncResult r = await session.handleAck(conn, raw);
        return DeviceSyncReceipt(result: r);
      default:
        return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
    }
  }

  Future<void> _sendAckBack(
    String toDevice,
    int toGeneration,
    Map<String, Object?> ackFrame,
  ) async {
    final String? pub = await peerPublicKeyResolver(toDevice);
    if (pub == null || pub.isEmpty) {
      throw StateError('peer_key_unavailable');
    }
    const int priority = 0;
    final String sealed = await PartnerRelaySeal.seal(
      frame: ackFrame,
      recipientPublicKeyBase64: pub,
      senderDeviceId: config.deviceId,
      recipientDeviceId: toDevice,
      workspace: workspace,
      seqStart: 1,
      seqEnd: 1,
      priority: priority,
    );
    await http.deposit(
      from: config,
      toDevice: toDevice,
      toGeneration: toGeneration,
      envelope: <String, Object?>{
        'itemId': 'ack-${++_ackItemSeq}-$_bridgeTag',
        'seqStart': 1,
        'seqEnd': 1,
        'priority': priority,
        'isControl': true,
        'sealedBox': sealed,
      },
    );
  }

  void startBackgroundSync() {
    if (_closed || _timer != null) return;
    _timer = Timer.periodic(heartbeatInterval, (_) {
      unawaited(_runBackgroundCycle());
    });
    unawaited(_runBackgroundCycle());
  }

  Future<void> _runBackgroundCycle() async {
    if (_closed || _cycleInFlight) return;
    _cycleInFlight = true;
    try {
      final Future<List<String>> Function()? resolver = peerDeviceIdsResolver;
      if (resolver != null) {
        final List<String> peers = await resolver();
        for (final String peerId in peers) {
          if (_closed) return;
          await pushToPeer(peerId);
        }
      }
      if (_closed) return;
      await pullInbound();
    } on Object {
      // 后台单轮失败不抛出；本地待送账本与逐项摘要保留真实状态。
    } finally {
      _cycleInFlight = false;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    await _serial;
    final List<DeviceSyncConnection> open = _connections.values.toList(
      growable: false,
    );
    _connections.clear();
    for (final DeviceSyncConnection c in open) {
      try {
        await session.releaseConnection(c);
      } on Object {
        c.close();
      }
    }
  }

  static int _priorityFor(String type, DeviceSyncOutboundBatch batch) {
    if (type == DeviceSyncFrameType.snapshotManifest ||
        type == DeviceSyncFrameType.snapshotChunk) {
      return 6;
    }
    for (final entry in batch.entries) {
      final String kind = entry.kind;
      if (kind.contains('control') ||
          kind.contains('retract') ||
          kind.contains('corrected') ||
          kind.contains('answered') ||
          kind.contains('schedule') ||
          kind.contains('stop')) {
        return 1;
      }
    }
    return 5;
  }
}
