/// 同步流的身份：可见范围、来源设备与代次。
///
/// 入站记录与游标一律按这四元组分流。同一变化编号出现在不同范围、不同设备
/// 或不同代次时各算一条流，互不影响；设备重装后代次变化，旧代次的记录与
/// 游标不再被新连接认领。
library;

import 'sync_change_models.dart';

/// 一条同步流的身份。
final class SyncStreamKey {
  const SyncStreamKey({
    required this.workspace,
    required this.sourceDevice,
    required this.generation,
  });

  final String workspace;
  final String sourceDevice;
  final int generation;

  @override
  bool operator ==(Object other) =>
      other is SyncStreamKey &&
      other.workspace == workspace &&
      other.sourceDevice == sourceDevice &&
      other.generation == generation;

  @override
  int get hashCode => Object.hash(workspace, sourceDevice, generation);
}

/// 变化编号所属的流。
SyncStreamKey? syncStreamOf({
  required String workspace,
  required String changeId,
}) {
  final SyncChangeIdParts? parts = parseSyncChangeId(changeId);
  if (parts == null) return null;
  return SyncStreamKey(
    workspace: workspace,
    sourceDevice: parts.deviceId,
    generation: parts.generation,
  );
}
