/// 出站批的不可变绑定与握手租约。
///
/// 批从取出那一刻起就带着「谁发的、发给谁、哪个代次、哪个范围、哪个会话」，
/// 送达登记只认批自身，不再接受调用方另填的目标、范围或代次，避免把已送位置
/// 记到别人或别的流上。
library;

import '../../data/sync/sync_change_models.dart';

/// 一次会话的处理结果。
enum DeviceSyncResult {
  ok,

  /// 撤权或会话失效。
  unauthorized,

  /// 帧不合规或正文校验不过。
  invalid,

  /// 对端不在本端已授权设备内，或该范围、该变化类型无权。
  forbidden,

  /// 未握手，或缺少依赖、缺口未补齐：停在原地，不确认。
  blocked,
}

/// 一批出站变化的不可变归属。
final class DeviceSyncBinding {
  const DeviceSyncBinding({
    required this.senderDeviceId,
    required this.senderGeneration,
    required this.sessionId,
    required this.peerDeviceId,
    required this.peerGeneration,
    required this.workspace,
  });

  final String senderDeviceId;
  final int senderGeneration;
  final String sessionId;
  final String peerDeviceId;
  final int peerGeneration;
  final String workspace;

  /// 这条绑定是否与当前仍然有效的授权一致。
  bool matches(SyncAuthority authority) {
    if (!authority.isUsable) return false;
    if (authority.deviceId != senderDeviceId) return false;
    if (authority.generation != senderGeneration) return false;
    if (authority.sessionId != sessionId) return false;
    final SyncPeerGrant? grant = authority.grantFor(peerDeviceId);
    if (grant == null || grant.generation != peerGeneration) return false;
    return grant.canRead(workspace);
  }

  String get leaseKey => '$peerDeviceId/$peerGeneration/$workspace';
}

/// 一条活的已鉴别连接。
///
/// 连接对象由配对传输层在 Noise 身份校验完成后创建。同步帧的 `device`
/// 只用于与连接身份交叉核对，绝不作为选择授权设备的依据。
final class DeviceSyncConnection {
  DeviceSyncConnection({
    required this.connectionId,
    required this.peerDeviceId,
    required this.peerGeneration,
  }) {
    if (connectionId.trim().isEmpty ||
        peerDeviceId.trim().isEmpty ||
        peerGeneration < 1) {
      throw ArgumentError('authenticated connection');
    }
  }

  final String connectionId;
  final String peerDeviceId;
  final int peerGeneration;
  bool _live = true;

  bool get isLive => _live;

  void close() {
    _live = false;
  }

  bool authenticates(String deviceId, int generation) =>
      isLive && peerDeviceId == deviceId && peerGeneration == generation;
}

/// 收端在连续前缀推进后生成的回执。
final class DeviceSyncReceipt {
  const DeviceSyncReceipt({required this.result, this.frame});

  final DeviceSyncResult result;
  final Map<String, Object?>? frame;
}

/// 一次出站批。
final class DeviceSyncOutboundBatch {
  const DeviceSyncOutboundBatch({
    required this.binding,
    required this.frame,
    required this.entries,
    required this.upToSeq,
    this.trailingFrames = const <Map<String, Object?>>[],
    this.snapshotBoundarySeq,
  });

  /// 空批的占位绑定，出站为空时使用。
  factory DeviceSyncOutboundBatch.empty() => const DeviceSyncOutboundBatch(
    binding: null,
    frame: <String, Object?>{},
    entries: <SyncOutboxEntry>[],
    upToSeq: 0,
  );

  /// 出站为空时为 null；非空批必须带绑定。
  final DeviceSyncBinding? binding;
  final Map<String, Object?> frame;
  final List<SyncOutboxEntry> entries;
  final int upToSeq;

  /// 快照批除首帧（清单）外的后续分块帧。
  final List<Map<String, Object?>> trailingFrames;

  /// 快照批的边界序号；普通变化批为 null。
  final int? snapshotBoundarySeq;

  bool get isSnapshot => snapshotBoundarySeq != null;

  bool get isEmpty =>
      entries.isEmpty && !isSnapshot && trailingFrames.isEmpty;

  /// 批内每条记录是否都属于绑定声明的流。
  bool isConsistent() {
    final DeviceSyncBinding? bound = binding;
    if (isSnapshot) return bound != null && entries.isEmpty;
    if (entries.isEmpty) return bound == null;
    if (bound == null) return false;
    int expected = entries.first.seq;
    for (final SyncOutboxEntry entry in entries) {
      if (entry.workspace != bound.workspace) return false;
      if (entry.deviceId != bound.senderDeviceId) return false;
      if (entry.generation != bound.senderGeneration) return false;
      if (entry.seq != expected) return false;
      expected++;
    }
    return entries.last.seq == upToSeq;
  }
}

/// 握手谈成的租约：版本下界与双方都能处理的变化类型。
final class DeviceSyncHandshakeLease {
  const DeviceSyncHandshakeLease({
    required this.binding,
    required this.version,
    required this.kinds,
    required this.connectionId,
  });

  final DeviceSyncBinding binding;
  final int version;
  final Set<String> kinds;
  final String connectionId;

  bool allows(String kind) => kinds.contains(kind);
}
