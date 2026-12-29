/// 只读解压与二级蒸馏阶梯（纯 Dart 零 IO）。
library;

import 'acp_types.dart';

/// 解析 bN、裸数字与补零形态的块号。
String? parseBlockIdArg(Object? raw) {
  if (raw == null) return null;
  final text = raw.toString().trim().toLowerCase();
  final match = RegExp(r'^b?0*(\d{1,9})$').firstMatch(text);
  if (match == null) return null;
  return 'b${int.parse(match.group(1)!)}';
}

/// 覆盖消息所属块的定位结果。
class AcpOverlap {
  const AcpOverlap(this.blockId, this.messageIds);
  final String blockId;
  final List<String> messageIds;
}

/// 找出消息被哪些活跃块覆盖，只在内存中只读返回。
List<AcpOverlap> findBlocksOverlappingMessages(
  AcpState state,
  List<String> messageIds,
) {
  final wanted = messageIds.toSet();
  final overlaps = <AcpOverlap>[];
  for (final block in state.blocks) {
    if (!block.active) continue;
    final hit = block.effectiveMessageIds.where(wanted.contains).toList();
    if (hit.isNotEmpty) overlaps.add(AcpOverlap(block.blockId, hit));
  }
  return overlaps;
}

/// 查找仍活跃的最近祖先块。
AcpBlock? findActiveAncestor(AcpState state, String blockId) {
  final direct = state.blocks.where((b) => b.blockId == blockId).cast<AcpBlock?>().firstOrNull;
  if (direct == null || !direct.active) return null;
  for (final block in state.blocks) {
    if (block.active && block.directBlockIds.contains(blockId)) return block;
  }
  return null;
}

/// 展开块内容预览，不修改状态。
class AcpRestoredContent {
  const AcpRestoredContent({
    required this.blockId,
    required this.title,
    required this.text,
    required this.messageIds,
  });
  final String blockId;
  final String title;
  final String text;
  final List<String> messageIds;
}

/// 收集一个活跃块的完整可回查内容。
AcpRestoredContent? collectBlockContent(
  AcpState state,
  String blockId, {
  List<AcpMessage> originals = const <AcpMessage>[],
}) {
  final block = state.blocks
      .where((b) => b.blockId == blockId && b.active)
      .cast<AcpBlock?>()
      .firstOrNull;
  if (block == null) return null;
  final byId = <String, AcpMessage>{};
  for (final message in originals) {
    byId[message.id] = message;
  }
  final buffer = StringBuffer()..writeln(block.summary);
  for (final id in block.effectiveMessageIds) {
    final original = byId[id];
    if (original != null) buffer.writeln(original.text);
  }
  return AcpRestoredContent(
    blockId: blockId,
    title: block.topic ?? blockId,
    text: buffer.toString().trim(),
    messageIds: List<String>.of(block.effectiveMessageIds),
  );
}

/// 标记为行内展开：只改块开关，不生成新消息。
bool markBlockRestoredInline(AcpState state, String blockId) {
  for (final block in state.blocks) {
    if (block.blockId != blockId || !block.active) continue;
    block.expanded = true;
    return true;
  }
  return false;
}

/// 二级蒸馏阶梯：块数超过阈值时允许蒸馏，低于阈值保持静默。
class AcpMergeLadder {
  const AcpMergeLadder({
    required this.tier,
    required this.allowed,
    required this.reason,
  });
  final int tier;
  final bool allowed;
  final String reason;
}

AcpMergeLadder decideMergeLadder(int activeBlocks, AcpConfig config, {bool hasActiveTier2 = false}) {
  if (activeBlocks >= config.tier3Trigger || hasActiveTier2) {
    return const AcpMergeLadder(tier: 3, allowed: true, reason: 'tier3-threshold');
  }
  if (activeBlocks >= config.tier2Trigger) {
    return const AcpMergeLadder(tier: 2, allowed: true, reason: 'tier2-threshold');
  }
  return const AcpMergeLadder(tier: 1, allowed: false, reason: 'below-threshold');
}
