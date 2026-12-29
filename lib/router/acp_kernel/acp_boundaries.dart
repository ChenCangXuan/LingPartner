/// 边界解析、投影共享与人格层物理禁折（纯 Dart 零 IO）。
library;

import 'acp_types.dart';
import 'acp_refs.dart';
import 'acp_pairs.dart';
import 'acp_prune.dart';

/// 人格层禁折闭集，与 [AcpDefaults.nonCompressibleKinds] 同源。
const Set<AcpMessageKind> nonCompressibleKinds = AcpDefaults.nonCompressibleKinds;

/// 边界种类。
enum AcpBoundaryKind { message, block }

/// 一个已解析的边界。
class AcpParsedBoundary {
  const AcpParsedBoundary(this.kind, this.numericId, this.raw);
  final AcpBoundaryKind kind;
  final int numericId;
  final String raw;
}

/// 解析 mNNNNN 或 bN 边界，非法返回 null。
AcpParsedBoundary? parseBoundary(String ref) {
  final normalized = ref.trim().toLowerCase();
  final messageMatch = RegExp(r'^m0*(\d{1,7})$').firstMatch(normalized);
  if (messageMatch != null) {
    final value = int.tryParse(messageMatch.group(1)!);
    if (value != null && value >= 1 && value <= 9999999) {
      return AcpParsedBoundary(AcpBoundaryKind.message, value, normalized);
    }
  }
  final blockMatch = RegExp(r'^b(\d{1,9})$').firstMatch(normalized);
  if (blockMatch != null) {
    final value = int.tryParse(blockMatch.group(1)!);
    if (value != null && value >= 1) {
      return AcpParsedBoundary(AcpBoundaryKind.block, value, normalized);
    }
  }
  return null;
}

/// 投影共享索引：同一批消息上多区间筛选只建一次。
class AcpProjectionShared {
  AcpProjectionShared(this.messages)
      : indexByMessageId = <String, int>{},
        toolPairExtremes = buildToolPairExtremes(messages) {
    for (var i = 0; i < messages.length; i++) {
      indexByMessageId[messages[i].id] = i;
    }
  }

  final List<AcpMessage> messages;
  final Map<String, int> indexByMessageId;
  final Map<String, List<int>> toolPairExtremes;
}

/// 构造一次投影共享索引。
AcpProjectionShared buildProjectionShared(List<AcpMessage> messages) =>
    AcpProjectionShared(messages);

/// 边界解析结果。
class AcpResolvedRange {
  AcpResolvedRange({
    required this.startIndex,
    required this.endIndex,
    required this.messageIds,
    required this.nestedBlockIds,
    required this.boundaryKind,
    required this.snappedBoundaries,
    this.reversedNote,
  });

  int startIndex;
  int endIndex;
  final List<String> messageIds;
  final List<String> nestedBlockIds;
  final AcpBoundaryKind boundaryKind;
  final List<String> snappedBoundaries;
  String? reversedNote;
}

int _nearestVisibleIndex(AcpProjectionShared shared, int numericRef, String endpoint) {
  if (endpoint == 'end') {
    for (var i = shared.messages.length - 1; i >= 0; i--) {
      final stamp = shared.messages[i].ledgerSeq;
      if (stamp != null && stamp <= numericRef) return i;
    }
    return shared.messages.isEmpty ? -1 : shared.messages.length - 1;
  }
  for (var i = 0; i < shared.messages.length; i++) {
    final stamp = shared.messages[i].ledgerSeq;
    if (stamp != null && stamp >= numericRef) return i;
  }
  return shared.messages.isEmpty ? -1 : shared.messages.length - 1;
}

int _blockAnchorIndex(AcpBlock block, AcpProjectionShared shared) {
  final String carrierId = summaryMessageId(block.blockId);
  for (var i = 0; i < shared.messages.length; i++) {
    final message = shared.messages[i];
    if (message.id == carrierId || message.id == block.blockId) {
      return i;
    }
  }
  for (var i = 0; i < shared.messages.length; i++) {
    final message = shared.messages[i];
    if (block.effectiveMessageIds.contains(message.id) ||
        message.text.contains(block.blockId)) {
      return i;
    }
  }
  return -1;
}

int _resolveAnchor(
  AcpParsedBoundary boundary,
  AcpState state,
  AcpProjectionShared shared,
  String endpoint,
) {
  if (boundary.kind == AcpBoundaryKind.message) {
    final rawId = state.refs.rawForRef(boundary.raw) ??
        state.refs.rawForRef(indexToRef(boundary.numericId));
    if (rawId != null) {
      final index = shared.indexByMessageId[rawId];
      if (index != null) return index;
      for (final block in state.blocks) {
        if (!block.active || !block.effectiveMessageIds.contains(rawId)) continue;
        final anchor = _blockAnchorIndex(block, shared);
        if (anchor >= 0) return anchor;
      }
      throw AcpRefusal('BOUNDARY_CONSUMED',
          'boundary ${boundary.raw} is covered by an active block');
    }
    final highest = highestUsedIndex(state.refs);
    if (boundary.numericId > highest && endpoint == 'end') {
      final neighbor = _nearestVisibleIndex(shared, boundary.numericId, endpoint);
      if (neighbor >= 0) return neighbor;
    }
    throw AcpRefusal('BOUNDARY_NOT_FOUND',
        'boundary ${boundary.raw} is not allocated in this session');
  }
  for (final block in state.blocks) {
    if (block.blockId != 'b${boundary.numericId.toString()}') continue;
    if (!block.active) {
      throw AcpRefusal('BOUNDARY_CONSUMED',
          'block ${block.blockId} is distilled or deactivated');
    }
    final anchor = _blockAnchorIndex(block, shared);
    if (anchor >= 0) return anchor;
    throw AcpRefusal('BOUNDARY_CONSUMED',
        'block ${block.blockId} has no visible anchor');
  }
  throw AcpRefusal('BOUNDARY_NOT_FOUND',
      'block b${boundary.numericId.toString()} does not exist');
}

/// 带可见消息数组的边界解析。
AcpResolvedRange resolveBoundariesWithMessages({
  required String startRef,
  required String endRef,
  required List<AcpMessage> messages,
  required AcpState state,
  AcpProjectionShared? shared,
}) {
  final projection = shared ?? buildProjectionShared(messages);
  final startBoundary = parseBoundary(startRef);
  final endBoundary = parseBoundary(endRef);
  if (startBoundary == null || endBoundary == null) {
    throw AcpRefusal('BOUNDARY_INVALID', 'startId/endId must use mNNNNN or bN');
  }
  var start = _resolveAnchor(startBoundary, state, projection, 'start');
  var end = _resolveAnchor(endBoundary, state, projection, 'end');
  String? reversedNote;
  if (start > end) {
    final temporary = start;
    start = end;
    end = temporary;
    reversedNote = 'refs were given reversed, normalized to ascending positions';
  }
  final ids = <String>[];
  for (var i = start; i <= end && i < messages.length; i++) {
    ids.add(messages[i].id);
  }
  final nested = <String>[];
  for (final block in state.blocks) {
    if (block.active && block.directMessageIds.any(ids.contains)) {
      nested.add(block.blockId);
    }
  }
  return AcpResolvedRange(
    startIndex: start,
    endIndex: end,
    messageIds: ids,
    nestedBlockIds: nested,
    boundaryKind: startBoundary.kind == AcpBoundaryKind.block ||
        endBoundary.kind == AcpBoundaryKind.block
        ? AcpBoundaryKind.block
        : AcpBoundaryKind.message,
    snappedBoundaries: const <String>[],
    reversedNote: reversedNote,
  );
}

/// 人格层与尾部的不可折位置。
List<int> protectedIndices(
  List<AcpMessage> messages,
  AcpConfig config, {
  Set<String> extraProtectedIds = const <String>{},
}) {
  final result = <int>{};
  for (var i = 0; i < messages.length; i++) {
    final message = messages[i];
    if (config.nonCompressibleKinds.contains(message.kind) ||
        extraProtectedIds.contains(message.id)) {
      result.add(i);
    }
  }
  if (config.protectFirstUser) {
    final firstUser = messages.indexWhere(
      (m) => m.kind == AcpMessageKind.user && !isSummaryMessageId(m.id),
    );
    if (firstUser >= 0) result.add(firstUser);
  }
  final tail = messages.length - config.preserveRecentMessages;
  for (var i = tail < 0 ? 0 : tail; i < messages.length; i++) {
    result.add(i);
  }
  final ordered = result.toList()..sort();
  return ordered;
}

/// 请求区间覆盖禁折区时返回显式错误，绝不静默裁小。
void rejectProtectedCoverage(
  AcpRange range,
  List<AcpMessage> messages,
  AcpConfig config, {
  Set<String> extraProtectedIds = const <String>{},
}) {
  final blocked = protectedIndices(messages, config,
      extraProtectedIds: extraProtectedIds).toSet();
  for (var i = range.startIndex; i <= range.endIndex && i < messages.length; i++) {
    if (blocked.contains(i)) {
      throw AcpRefusal('NON_COMPRESSIBLE_OVERLAP',
          'compression range overlaps a non-compressible message ${messages[i].id}');
    }
  }
}
