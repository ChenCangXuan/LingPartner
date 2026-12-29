/// 两端应用数据同步会话（计划 22 第一条真实业务变更：负责人头像选色）。
///
/// 范围限定：
/// * 身份、代次与对端授权只来自 [SyncAuthorityPort]，不接受消息自带署名；
/// * 未握手不推也不收：收发入口一律要求本端已与该对端、该代次、该范围握过手，
///   且推送只送握手谈成的变化类型与版本；
/// * 撤权或会话失效立即停止新交付并拒收旧连接；
/// * 按设备、代次与可见范围分别确认；任何流都不按跳号推进，缺口之前的记录
///   既不确认也不执行；
/// * 每批不超过 100 条或 256 KiB 正文，先到为止；
/// * 落后超过保留水位、跨代或重装时先发快照清单与分块，再补边界后的增量；
/// * 停止、撤回、更正、原问题作答与排程变化优先于普通正文与历史。
library;

import '../../data/sync/change_store.dart';
import '../../data/sync/sync_change_models.dart';
import '../../data/sync/sync_change_stream.dart';
import '../../data/sync/sync_envelope.dart';
import '../../data/sync/sync_inbound_applier.dart';
import '../../data/sync/sync_inbound_ledger.dart';
import '../../data/sync/sync_payload_guard.dart';
import '../../data/sync/sync_snapshot_models.dart';
import '../../data/sync/sync_snapshot_ledger.dart';
import 'device_sync_batch.dart';
import 'device_sync_frames.dart';
import 'device_sync_snapshot.dart';

part 'device_sync_snapshot_part.dart';
part 'device_sync_verify_part.dart';

/// 一次握手的结果。
final class DeviceSyncHandshake {
  const DeviceSyncHandshake({
    required this.accepted,
    required this.minVersion,
    required this.kinds,
    this.frame,
    this.reason,
  });

  final bool accepted;
  final int minVersion;
  final List<String> kinds;
  final Map<String, Object?>? frame;
  final String? reason;
}

/// 收发入口的准入结论。
enum _Gate {
  ok,

  /// 该对端没有本范围的读权限。
  forbidden,

  /// 还没与这台设备、这个代次、这个范围握过手。
  notHandshaken,
}

/// 同步会话。
final class DeviceSyncSession {
  DeviceSyncSession({
    required this._store,
    required this._authority,
    required this._applier,
  });

  final SyncChangeStore _store;
  final SyncAuthorityPort _authority;
  final SyncInboundApplier _applier;

  /// 已握手的租约，按对端设备、代次与范围分别记。
  final Map<String, DeviceSyncHandshakeLease> _leases =
      <String, DeviceSyncHandshakeLease>{};

  /// 见过本端不认识的必要变化后，该流不再发出确认帧。
  final Set<SyncStreamKey> _blockedDependencies = <SyncStreamKey>{};

  /// 记录每个对端上次握手代次；跨代或重装先发快照。
  final Map<String, int> _lastPeerGenerations = <String, int>{};

  /// 需要先发快照的租约键（跨代或重装）。
  final Set<String> _forceSnapshot = <String>{};

  /// 租约与强制快照按连接隔离：同一会话可同时承载直连与云端桥接转发。
  String _leaseKey(DeviceSyncBinding binding, String connectionId) =>
      '${binding.leaseKey}\u0000$connectionId';

  /// 处理 `hello`：协商协议下界与可处理类型。
  ///
  /// 谈成的租约才允许后续收发；版本不交叠或对端不在授权范围内时拒绝。
  Future<DeviceSyncHandshake> handleHello(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) async {
    final DeviceSyncHello hello;
    try {
      hello = DeviceSyncHello.parse(raw);
    } on DeviceSyncFrameUnsupported {
      return const DeviceSyncHandshake(
        accepted: false,
        minVersion: kDeviceSyncVersion,
        kinds: kDeviceSyncSupportedKinds,
        reason: 'version',
      );
    } on DeviceSyncFrameInvalid {
      return const DeviceSyncHandshake(
        accepted: false,
        minVersion: kDeviceSyncVersion,
        kinds: kDeviceSyncSupportedKinds,
        reason: 'invalid',
      );
    }
    final SyncAuthority? authority = await _authority.read();
    if (authority == null || !authority.isUsable || !connection.isLive) {
      return const DeviceSyncHandshake(
        accepted: false,
        minVersion: kDeviceSyncVersion,
        kinds: kDeviceSyncSupportedKinds,
        reason: 'unauthorized',
      );
    }
    if (hello.header.sessionId != authority.sessionId) {
      return const DeviceSyncHandshake(
        accepted: false,
        minVersion: kDeviceSyncVersion,
        kinds: kDeviceSyncSupportedKinds,
        reason: 'session',
      );
    }
    final SyncPeerGrant? grant = authority.grantFor(connection.peerDeviceId);
    if (grant == null ||
        grant.generation != connection.peerGeneration ||
        !connection.authenticates(
          hello.header.deviceId,
          hello.header.generation,
        ) ||
        !grant.canRead(hello.header.workspace)) {
      return const DeviceSyncHandshake(
        accepted: false,
        minVersion: kDeviceSyncVersion,
        kinds: kDeviceSyncSupportedKinds,
        reason: 'forbidden',
      );
    }
    if (hello.minVersion > kDeviceSyncVersion) {
      return const DeviceSyncHandshake(
        accepted: false,
        minVersion: kDeviceSyncVersion,
        kinds: kDeviceSyncSupportedKinds,
        reason: 'version',
      );
    }
    final List<String> kinds = kDeviceSyncSupportedKinds
        .where((String kind) => hello.kinds.contains(kind))
        .toList(growable: false);
    final DeviceSyncBinding binding = DeviceSyncBinding(
      senderDeviceId: authority.deviceId,
      senderGeneration: authority.generation,
      sessionId: authority.sessionId,
      peerDeviceId: connection.peerDeviceId,
      peerGeneration: connection.peerGeneration,
      workspace: hello.header.workspace,
    );
    final String generationKey =
        '${connection.peerDeviceId}/${hello.header.workspace}';
    final int? priorGeneration = _lastPeerGenerations[generationKey];
    final String leaseKey = _leaseKey(binding, connection.connectionId);
    if (priorGeneration != null && priorGeneration != hello.header.generation) {
      _forceSnapshot.add(leaseKey);
    }
    if (!_forceSnapshot.contains(leaseKey) &&
        await _store.hasOtherStreamGeneration(
          workspace: binding.workspace,
          sourceDevice: connection.peerDeviceId,
          generation: connection.peerGeneration,
        )) {
      _forceSnapshot.add(leaseKey);
    }
    _lastPeerGenerations[generationKey] = hello.header.generation;
    _blockedDependencies.remove(
      SyncStreamKey(
        workspace: binding.workspace,
        sourceDevice: binding.peerDeviceId,
        generation: binding.peerGeneration,
      ),
    );
    _leases[leaseKey] = DeviceSyncHandshakeLease(
      binding: binding,
      version: kDeviceSyncVersion,
      kinds: Set<String>.unmodifiable(kinds),
      connectionId: connection.connectionId,
    );
    final DeviceSyncHello negotiated = DeviceSyncHello.accept(
      hello,
      localHeader: DeviceSyncFrameHeader(
        type: DeviceSyncFrameType.hello,
        deviceId: authority.deviceId,
        generation: authority.generation,
        sessionId: authority.sessionId,
        workspace: hello.header.workspace,
      ),
      kinds: kinds,
    );
    return DeviceSyncHandshake(
      accepted: true,
      minVersion: kDeviceSyncVersion,
      kinds: List<String>.unmodifiable(kinds),
      frame: negotiated.toJson(),
    );
  }

  /// 处理 `changes.pull`：按对端要求的位置取下一批。
  ///
  /// 帧表头里的设备、代次与范围必须与已握手租约一致；未握手或租约与当前
  /// 授权不符时不给任何内容。
  Future<DeviceSyncOutboundBatch> handlePull(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) async {
    final DeviceSyncPull pull;
    try {
      pull = DeviceSyncPull.parse(raw);
    } on DeviceSyncFrameUnsupported {
      return DeviceSyncOutboundBatch.empty();
    } on DeviceSyncFrameInvalid {
      return DeviceSyncOutboundBatch.empty();
    }
    final _Binding? verified = await _verifiedBinding(
      connection: connection,
      peerDeviceId: pull.header.deviceId,
      peerGeneration: pull.header.generation,
      workspace: pull.header.workspace,
      sessionId: pull.header.sessionId,
    );
    if (verified == null || verified.gate != _Gate.ok) {
      return DeviceSyncOutboundBatch.empty();
    }
    final DeviceSyncBinding binding = verified.binding;
    final String leaseKey = _leaseKey(binding, connection.connectionId);
    final DeviceSyncHandshakeLease? lease = _leases[leaseKey];
    if (lease == null) return DeviceSyncOutboundBatch.empty();
    final int floor = await _store.retentionFloor(
      workspace: binding.workspace,
      deviceId: binding.senderDeviceId,
      generation: binding.senderGeneration,
    );
    final bool forced = _forceSnapshot.remove(leaseKey);
    if (pull.snapshot || forced || pull.afterSeq < floor) {
      return buildSnapshotBatch(binding);
    }
    final SyncPeerCursor? cursor = await _store.readPeerCursor(
      peerDeviceId: binding.peerDeviceId,
      peerGeneration: binding.peerGeneration,
      workspace: binding.workspace,
    );
    final int acked = cursor?.ackedSeq ?? 0;
    if (pull.afterSeq > acked) return DeviceSyncOutboundBatch.empty();
    return _buildBatch(
      binding: binding,
      afterSeq: pull.afterSeq,
      limit: pull.limit,
      connectionId: connection.connectionId,
      filterDelivered: pull.afterSeq >= acked,
    );
  }

  /// 取下一批待送变化。
  ///
  /// 不接受调用方指定起点：起点只能来自本端记录的对端确认位置，保证任何流
  /// 都不按跳号推进。
  Future<DeviceSyncOutboundBatch> nextOutbound({
    required DeviceSyncConnection connection,
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
  }) async {
    final _Binding? verified = await _verifiedBinding(
      connection: connection,
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
      sessionId: null,
    );
    if (verified == null || verified.gate != _Gate.ok) {
      return DeviceSyncOutboundBatch.empty();
    }
    final DeviceSyncBinding binding = verified.binding;
    final int floor = await _store.retentionFloor(
      workspace: binding.workspace,
      deviceId: binding.senderDeviceId,
      generation: binding.senderGeneration,
    );
    final int acked =
        (await _store.readPeerCursor(
          peerDeviceId: binding.peerDeviceId,
          peerGeneration: binding.peerGeneration,
          workspace: binding.workspace,
        ))?.ackedSeq ??
        0;
    final bool forced = _forceSnapshot.remove(
      _leaseKey(binding, connection.connectionId),
    );
    if (forced || acked < floor) {
      return buildSnapshotBatch(binding);
    }
    return _buildBatch(
      binding: binding,
      afterSeq: null,
      limit: null,
      connectionId: connection.connectionId,
      filterDelivered: true,
    );
  }

  Future<DeviceSyncOutboundBatch> _buildBatch({
    required DeviceSyncBinding binding,
    required int? afterSeq,
    required int? limit,
    String? connectionId,
    bool filterDelivered = false,
  }) async {
    final DeviceSyncHandshakeLease? lease = connectionId == null
        ? null
        : _leases[_leaseKey(binding, connectionId)];
    if (lease == null) return DeviceSyncOutboundBatch.empty();
    final SyncPeerCursor? cursor = await _store.readPeerCursor(
      peerDeviceId: binding.peerDeviceId,
      peerGeneration: binding.peerGeneration,
      workspace: binding.workspace,
    );
    final int acked = cursor?.ackedSeq ?? 0;
    final int from = afterSeq ?? acked;
    if (afterSeq != null && from > acked) {
      // 对端要的位置在本端确认位置之后：等于让本端跳过没送过的片段，不给。
      return DeviceSyncOutboundBatch.empty();
    }
    // 起点只能落在本端记录的位置之内：确认位置之前的内容可以重送
    // （收端按编号与摘要去重），之后的内容按序号连续取。
    final int batchLimit = limit == null || limit > kDeviceSyncMaxEntries
        ? kDeviceSyncMaxEntries
        : limit;
    final List<SyncOutboxEntry> candidates;
    if (filterDelivered && connectionId != null) {
      candidates = await _store.undeliveredOutbox(
        workspace: binding.workspace,
        deviceId: binding.senderDeviceId,
        generation: binding.senderGeneration,
        afterSeq: from,
        limit: 4096,
        peerDeviceId: binding.peerDeviceId,
        peerGeneration: binding.peerGeneration,
        connectionId: connectionId,
      );
    } else {
      candidates = await _store.pendingOutbox(
        workspace: binding.workspace,
        deviceId: binding.senderDeviceId,
        generation: binding.senderGeneration,
        afterSeq: from,
        limit: 4096,
      );
    }
    if (candidates.isEmpty) return DeviceSyncOutboundBatch.empty();
    if (!lease.allows(candidates.first.kind)) {
      return DeviceSyncOutboundBatch.empty();
    }
    final List<SyncOutboxEntry> allowed = <SyncOutboxEntry>[];
    for (final SyncOutboxEntry entry in candidates) {
      if (!lease.allows(entry.kind)) break;
      allowed.add(entry);
    }
    if (allowed.isEmpty) return DeviceSyncOutboundBatch.empty();
    SyncOutboxEntry chosen = allowed.first;
    int chosenRank = syncEntryPriority(chosen);
    for (final SyncOutboxEntry entry in allowed.skip(1)) {
      final int rank = syncEntryPriority(entry);
      if (rank < chosenRank) {
        chosen = entry;
        chosenRank = rank;
      }
    }
    final Map<int, SyncOutboxEntry> bySeq = <int, SyncOutboxEntry>{
      for (final SyncOutboxEntry entry in allowed) entry.seq: entry,
    };
    final List<SyncOutboxEntry> selected = <SyncOutboxEntry>[];
    int bodyBytes = 0;
    int nextSeq = chosen.seq;
    while (selected.length < batchLimit) {
      final SyncOutboxEntry? entry = bySeq[nextSeq];
      if (entry == null) break;
      if (containsForbiddenSyncContent(entry.payloadJson)) break;
      if (bodyBytes + entry.bodyBytes > kDeviceSyncMaxBodyBytes) break;
      selected.add(entry);
      bodyBytes += entry.bodyBytes;
      nextSeq++;
    }
    if (selected.isEmpty) return DeviceSyncOutboundBatch.empty();
    // 取出之后再看一眼授权：读取期间撤权或换会话就整批作废。
    final SyncAuthority? fresh = await _authority.read();
    if (fresh == null || !binding.matches(fresh)) {
      return DeviceSyncOutboundBatch.empty();
    }
    final DeviceSyncPush push = DeviceSyncPush(
      header: DeviceSyncFrameHeader(
        type: DeviceSyncFrameType.changesPush,
        deviceId: binding.senderDeviceId,
        generation: binding.senderGeneration,
        sessionId: binding.sessionId,
        workspace: binding.workspace,
      ),
      entries: List<SyncOutboxEntry>.unmodifiable(selected),
      upToSeq: selected.last.seq,
      bodyBytes: bodyBytes,
    );
    return DeviceSyncOutboundBatch(
      binding: binding,
      frame: push.toJson(),
      entries: List<SyncOutboxEntry>.unmodifiable(selected),
      upToSeq: selected.last.seq,
    );
  }

  /// 送达成功后登记已送位置。
  ///
  /// 只认批自身的绑定：目标、范围、代次都不接受调用方另填。批与当前授权、
  /// 与批内记录不自洽时一律不记。
  Future<DeviceSyncResult> markDelivered(
    DeviceSyncConnection connection,
    DeviceSyncOutboundBatch batch,
  ) async {
    if (batch.isEmpty) return DeviceSyncResult.ok;
    final DeviceSyncBinding? binding = batch.binding;
    if (binding == null || !batch.isConsistent()) {
      return DeviceSyncResult.invalid;
    }
    final SyncAuthority? authority = await _authority.read();
    if (authority == null || !authority.isUsable) {
      return DeviceSyncResult.unauthorized;
    }
    if (!connection.authenticates(
      binding.peerDeviceId,
      binding.peerGeneration,
    )) {
      return DeviceSyncResult.unauthorized;
    }
    if (!binding.matches(authority)) return DeviceSyncResult.unauthorized;
    final DeviceSyncHandshakeLease? lease =
        _leases[_leaseKey(binding, connection.connectionId)];
    if (lease == null || lease.connectionId != connection.connectionId) {
      return DeviceSyncResult.blocked;
    }
    if (batch.isSnapshot) {
      return deliverSnapshot(binding: binding, batch: batch);
    }
    // 批内每条记录必须确实是本端出站台账里那一条，不能凭帧面记账。
    final List<SyncOutboxEntry> stored = await _store.pendingOutbox(
      workspace: binding.workspace,
      deviceId: binding.senderDeviceId,
      generation: binding.senderGeneration,
      afterSeq: batch.entries.first.seq - 1,
      limit: batch.entries.length,
    );
    if (stored.length != batch.entries.length) {
      return DeviceSyncResult.invalid;
    }
    for (int index = 0; index < stored.length; index++) {
      final SyncOutboxEntry expected = stored[index];
      final SyncOutboxEntry actual = batch.entries[index];
      if (expected.seq != actual.seq ||
          expected.changeId != actual.changeId ||
          expected.bodyDigest != actual.bodyDigest) {
        return DeviceSyncResult.invalid;
      }
    }
    await _store.markSent(
      peerDeviceId: binding.peerDeviceId,
      peerGeneration: binding.peerGeneration,
      workspace: binding.workspace,
      upToSeq: batch.upToSeq,
    );
    await _store.markEntriesDelivered(
      peerDeviceId: binding.peerDeviceId,
      peerGeneration: binding.peerGeneration,
      workspace: binding.workspace,
      connectionId: connection.connectionId,
      seqs: batch.entries.map((SyncOutboxEntry entry) => entry.seq),
    );
    return DeviceSyncResult.ok;
  }

  /// 处理对端确认。
  Future<DeviceSyncResult> handleAck(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) async {
    final DeviceSyncAck ack;
    try {
      ack = DeviceSyncAck.parse(raw);
    } on DeviceSyncFrameUnsupported {
      return DeviceSyncResult.blocked;
    } on DeviceSyncFrameInvalid {
      return DeviceSyncResult.invalid;
    }
    final _Binding? verified = await _verifiedBinding(
      connection: connection,
      peerDeviceId: ack.header.deviceId,
      peerGeneration: ack.header.generation,
      workspace: ack.header.workspace,
      sessionId: ack.header.sessionId,
    );
    if (verified == null) return DeviceSyncResult.unauthorized;
    switch (verified.gate) {
      case _Gate.ok:
        break;
      case _Gate.forbidden:
        return DeviceSyncResult.forbidden;
      case _Gate.notHandshaken:
        return DeviceSyncResult.blocked;
    }
    final DeviceSyncBinding binding = verified.binding;
    final SyncAuthority? authority = await _authority.read();
    if (authority == null || !authority.isUsable) {
      return DeviceSyncResult.unauthorized;
    }
    final SyncAckOutcome outcome = await _store.acceptAck(
      peerDeviceId: binding.peerDeviceId,
      peerGeneration: binding.peerGeneration,
      workspace: binding.workspace,
      deviceId: binding.senderDeviceId,
      generation: binding.senderGeneration,
      upToSeq: ack.upToSeq,
    );
    return outcome == SyncAckOutcome.accepted
        ? DeviceSyncResult.ok
        : DeviceSyncResult.invalid;
  }

  /// 处理对端送来的一批变化。
  ///
  /// 先按流四元组暂存（含缺口之后的高序号），再从已保存的记录继续推进。
  /// 执行、定论、冲突留档与游标推进在同一个事务里，落库时重验授权。
  Future<DeviceSyncReceipt> handlePush(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) async {
    final DeviceSyncPush push;
    try {
      push = DeviceSyncPush.parse(raw);
    } on DeviceSyncFrameUnsupported {
      // 本端不认识这个版本：暂停依赖它的写入，不确认也不拒收整条流。
      return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    } on DeviceSyncFrameInvalid {
      return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
    }
    final _Binding? verified = await _verifiedBinding(
      connection: connection,
      peerDeviceId: push.header.deviceId,
      peerGeneration: push.header.generation,
      workspace: push.header.workspace,
      sessionId: push.header.sessionId,
    );
    if (verified == null) {
      return const DeviceSyncReceipt(result: DeviceSyncResult.unauthorized);
    }
    switch (verified.gate) {
      case _Gate.ok:
        break;
      case _Gate.forbidden:
        return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
      case _Gate.notHandshaken:
        return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    }
    final DeviceSyncBinding binding = verified.binding;
    if (push.header.deviceId == binding.senderDeviceId &&
        push.header.generation == binding.senderGeneration) {
      // 收到自己送出的记录，不回环重发。
      return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
    }
    for (final SyncOutboxEntry entry in push.entries) {
      if (containsForbiddenSyncContent(entry.payloadJson)) {
        return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
      }
    }
    final DeviceSyncHandshakeLease lease =
        _leases[_leaseKey(binding, connection.connectionId)]!;
    final SyncPeerGrant writeGrant = verified.grant;
    final SyncStreamKey stream = SyncStreamKey(
      workspace: binding.workspace,
      sourceDevice: binding.peerDeviceId,
      generation: binding.peerGeneration,
    );
    for (final SyncOutboxEntry entry in push.entries) {
      if (!lease.allows(entry.kind)) {
        // 握手没谈成的必要变化：不暂存、不确认，并阻止该依赖流继续发确认。
        _blockedDependencies.add(stream);
        return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
      }
      if (!writeGrant.canWrite(binding.workspace, entry.kind)) {
        // 只读授权不能先把变化暂存到将来有写权限时再执行。
        return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
      }
    }
    bool isolated = false;
    bool overflow = false;
    for (final SyncOutboxEntry entry in push.entries) {
      final SyncStageOutcome staged = await _store.stageInbound(
        stream: stream,
        seq: entry.seq,
        changeId: entry.changeId,
        kind: entry.kind,
        subject: entry.subject,
        bodyDigest: entry.bodyDigest,
        payloadJson: entry.payloadJson,
        bodyBytes: entry.bodyBytes,
      );
      if (staged == SyncStageOutcome.isolated) {
        // 同号异内容已隔离；它之前的连续前缀仍要推进，它之后的不动。
        isolated = true;
      }
      if (staged == SyncStageOutcome.overflow) {
        overflow = true;
        break;
      }
    }
    final SyncSettleResult settled = await _store.settleInbound(
      stream: stream,
      applier: _applier,
      authority: _authority,
    );
    switch (settled.status) {
      case SyncSettleStatus.drained:
        if (isolated || overflow) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
        }
        if (_blockedDependencies.contains(stream)) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
        }
        final _Binding? finalGate = await _verifiedBinding(
          connection: connection,
          peerDeviceId: push.header.deviceId,
          peerGeneration: push.header.generation,
          workspace: push.header.workspace,
          sessionId: push.header.sessionId,
        );
        if (finalGate == null) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.unauthorized);
        }
        switch (finalGate.gate) {
          case _Gate.ok:
            break;
          case _Gate.forbidden:
            return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
          case _Gate.notHandshaken:
            return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
        }
        final DeviceSyncHandshakeLease? finalLease =
            _leases[_leaseKey(finalGate.binding, connection.connectionId)];
        if (finalLease == null ||
            finalLease.connectionId != connection.connectionId ||
            !push.entries.every(
              (SyncOutboxEntry entry) => finalLease.allows(entry.kind),
            )) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
        }
        if (!push.entries.every(
          (SyncOutboxEntry entry) =>
              finalGate.grant.canWrite(finalGate.binding.workspace, entry.kind),
        )) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
        }
        final SyncAuthority? finalAuthority = await _authority.read();
        if (finalAuthority == null || !finalAuthority.isUsable) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.unauthorized);
        }
        final SyncPeerGrant? finalGrant = finalAuthority.grantFor(
          binding.peerDeviceId,
        );
        if (finalGrant == null ||
            finalGrant.generation != binding.peerGeneration) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.unauthorized);
        }
        if (!push.entries.every(
          (SyncOutboxEntry entry) =>
              finalGrant.canWrite(binding.workspace, entry.kind),
        )) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
        }
        final int acked = await _store.streamAckedSeq(stream);
        final int maxSeen = await _store.maxInboundSeq(stream);
        return DeviceSyncReceipt(
          result: DeviceSyncResult.ok,
          frame: DeviceSyncAck(
            header: DeviceSyncFrameHeader(
              type: DeviceSyncFrameType.changesAck,
              deviceId: binding.senderDeviceId,
              generation: binding.senderGeneration,
              sessionId: binding.sessionId,
              workspace: binding.workspace,
            ),
            upToSeq: acked,
            maxSeen: maxSeen > acked ? maxSeen : acked,
          ).toJson(),
        );
      case SyncSettleStatus.unauthorized:
        return const DeviceSyncReceipt(result: DeviceSyncResult.unauthorized);
      case SyncSettleStatus.forbidden:
        return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
      case SyncSettleStatus.blocked:
        if (settled.detail?.startsWith('unsupported-kind:') == true) {
          _blockedDependencies.add(stream);
        }
        return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    }
  }

  /// 本端在本范围内确认到的位置，供回给对端。
  Future<int> ackedSeqFor({
    required String workspace,
    required String peerDeviceId,
    required int peerGeneration,
  }) {
    return _store.streamAckedSeq(
      SyncStreamKey(
        workspace: workspace,
        sourceDevice: peerDeviceId,
        generation: peerGeneration,
      ),
    );
  }

  /// 本端在指定对端流上已见到的最大序号（含缺口后暂存），供补发确认帧。
  Future<int> maxInboundSeqFor({
    required String workspace,
    required String peerDeviceId,
    required int peerGeneration,
  }) {
    return _store.maxInboundSeq(
      SyncStreamKey(
        workspace: workspace,
        sourceDevice: peerDeviceId,
        generation: peerGeneration,
      ),
    );
  }

  /// 核对帧表头与已握手租约、与当前仍然有效的授权是否一致。
  ///
  /// 租约必须存在且与当前会话、对端代次、范围完全一致；对端代次以授权端口
  /// 记录的为准，帧里自报的代次对不上就拒。
  Future<_Binding?> _verifiedBinding({
    required DeviceSyncConnection connection,
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
    required String? sessionId,
  }) => _verifiedBindingFor(
    this,
    connection: connection,
    peerDeviceId: peerDeviceId,
    peerGeneration: peerGeneration,
    workspace: workspace,
    sessionId: sessionId,
  );
}

/// 准入结论连同核对过的绑定。
final class _Binding {
  const _Binding(this.binding, this.gate, this.grant);

  final DeviceSyncBinding binding;
  final _Gate gate;
  final SyncPeerGrant grant;
}
