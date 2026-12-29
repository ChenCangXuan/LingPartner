/// 引用分配：单调、零复用、冲突防护与账本对齐（纯 Dart 零 IO）。
library;

import 'acp_types.dart';

/// 展示标签的最小补零宽度。超过上限后自然变宽，不截断。
const int kRefWidth = 5;

/// 受保护消息占位标签，永不占数字号。
const String kBlockedRef = 'BLOCKED';

const int _maxRefIndex = 9999999;

/// 把序号渲染成补零标签。越界直接抛错，不静默回绕。
String indexToRef(int index) {
  if (index < 1 || index > _maxRefIndex) {
    throw AcpRefusal('REF_OUT_OF_RANGE', 'ref index out of bounds: ${index.toString()}');
  }
  final raw = index.toString();
  final pad = kRefWidth - raw.length;
  return 'm${pad > 0 ? '0' * pad : ''}$raw';
}

/// 解析标签为序号。非法、越界或 BLOCKED 返回 null。
int? refToIndex(String ref) {
  final trimmed = ref.trim().toLowerCase();
  final rx = RegExp(r'^m0*(\d{1,7})$');
  final match = rx.firstMatch(trimmed);
  if (match == null) return null;
  final value = int.tryParse(match.group(1)!);
  if (value == null || value < 1 || value > _maxRefIndex) return null;
  return value;
}

/// 渲染顺序规范化：两端都能解析时按数值升序输出。
List<String> orderedRefPair(String startRef, String endRef) {
  final a = refToIndex(startRef);
  final b = refToIndex(endRef);
  if (a != null && b != null && b < a) return <String>[endRef, startRef];
  return <String>[startRef, endRef];
}

/// 一次引用分配的结论。
class AcpRefResult {
  AcpRefResult({
    required this.map,
    required this.nextIndex,
    required this.newlyAssigned,
    required this.migratedIds,
  });

  final AcpRefMap map;
  final int nextIndex;
  final int newlyAssigned;
  final List<String> migratedIds;
}

/// 分配引用。已绑定身份永不重号；解除保护后旧 BLOCKED 迁移到全新号码。
AcpRefResult assignRefs({
  required List<AcpMessage> messages,
  required AcpRefMap existing,
  required int nextIndex,
  Set<AcpMessageKind> protectedKinds = const <AcpMessageKind>{},
  Set<String> protectedIds = const <String>{},
}) {
  final map = existing.copy();
  var cursor = nextIndex >= 1 ? nextIndex : 1;
  var newlyAssigned = 0;
  final migrated = <String>[];

  final siblingProtected = <String>{};
  for (final message in messages) {
    if (protectedKinds.contains(message.kind) ||
        protectedIds.contains(message.id)) {
      siblingProtected.add(message.id);
    }
  }

  for (final message in messages) {
    final protectedNow = protectedKinds.contains(message.kind) ||
        protectedIds.contains(message.id);
    final previous = map.refForRaw(message.id);
    if (previous != null) {
      if (previous == kBlockedRef &&
          !protectedNow &&
          !siblingProtected.contains(message.id)) {
        map.byRaw.remove(message.id);
        migrated.add(message.id);
      } else {
        continue;
      }
    }
    if (protectedNow) {
      map.byRaw[message.id] = kBlockedRef;
      continue;
    }
    final stamp = message.ledgerSeq;
    if (stamp != null && stamp >= 1 && stamp <= _maxRefIndex) {
      final text = indexToRef(stamp);
      if (map.rawForRef(text) == null) {
        map.byRaw[message.id] = text;
        map.byRef[text] = message.id;
        newlyAssigned++;
        if (stamp >= cursor) cursor = stamp + 1;
        continue;
      }
    }
    while (cursor <= _maxRefIndex && map.rawForRef(indexToRef(cursor)) != null) {
      cursor++;
    }
    final text = indexToRef(cursor);
    map.byRaw[message.id] = text;
    map.byRef[text] = message.id;
    newlyAssigned++;
    cursor++;
  }
  return AcpRefResult(
    map: map,
    nextIndex: cursor,
    newlyAssigned: newlyAssigned,
    migratedIds: migrated,
  );
}

/// 会话内已分配的最大数字序号。
int highestUsedIndex(AcpRefMap map) {
  var highest = 0;
  for (final ref in map.byRaw.values) {
    final index = refToIndex(ref);
    if (index != null && index > highest) highest = index;
  }
  return highest;
}

/// 由双向表重建反向索引，丢弃 BLOCKED 与悬空项。
AcpRefMap rebuildRefIndex(AcpRefMap map) {
  final rebuilt = AcpRefMap(byRaw: map.byRaw);
  for (final entry in map.byRaw.entries) {
    if (entry.value == kBlockedRef) continue;
    rebuilt.byRef[entry.value] = entry.key;
  }
  return rebuilt;
}

/// 账本对齐结论。
class AcpRestampOutcome {
  AcpRestampOutcome({
    this.kept = 0,
    this.restamped = 0,
    this.rehomed = 0,
    this.blocked = 0,
    Map<String, String>? superseded,
  }) : superseded = <String, String>{...?superseded};

  int kept;
  int restamped;
  int rehomed;
  int blocked;
  final Map<String, String> superseded;
}

/// 把现有标签对齐到账本序号一次。对齐后旧标签进入 superseded，可回译但不可复用。
AcpRestampOutcome restampRefsToLedger(
  AcpState state,
  Map<String, int> seqByRawId,
) {
  final outcome = AcpRestampOutcome();
  final map = state.refs;
  var cursor = highestUsedIndex(map) + 1;
  final retiredThisPass = <String>{};
  final displaced = <String>[];
  final leftovers = <String>[];

  for (final entry in seqByRawId.entries) {
    final rawId = entry.key;
    final current = map.refForRaw(rawId);
    if (current == null) continue;
    if (current == kBlockedRef) {
      outcome.blocked++;
      continue;
    }
    final seq = entry.value;
    if (seq < 1 || seq > _maxRefIndex) continue;
    final target = indexToRef(seq);
    if (current == target) {
      outcome.kept++;
      if (seq + 1 > cursor) cursor = seq + 1;
      continue;
    }
    if (retiredThisPass.contains(target)) {
      leftovers.add(rawId);
      continue;
    }
    final occupant = map.rawForRef(target);
    if (occupant != null && occupant != rawId) displaced.add(occupant);
    if (map.rawForRef(current) == rawId) map.byRef.remove(current);
    outcome.superseded[current] = rawId;
    map.byRaw[rawId] = target;
    map.byRef[target] = rawId;
    outcome.restamped++;
    retiredThisPass.add(current);
    if (seq + 1 > cursor) cursor = seq + 1;
  }

  void park(String rawId, bool clearHeld) {
    final held = map.refForRaw(rawId);
    if (held == null) return;
    if (clearHeld && map.rawForRef(held) == rawId) map.byRef.remove(held);
    while (cursor <= _maxRefIndex && map.rawForRef(indexToRef(cursor)) != null) {
      cursor++;
    }
    final free = indexToRef(cursor);
    outcome.superseded[held] = rawId;
    map.byRaw[rawId] = free;
    map.byRef[free] = rawId;
    outcome.rehomed++;
    cursor++;
  }

  final parked = <String>{};
  for (final rawId in displaced) {
    if (map.rawForRef(map.refForRaw(rawId) ?? '') == rawId) continue;
    park(rawId, false);
    parked.add(rawId);
  }
  for (final rawId in leftovers) {
    if (parked.contains(rawId)) continue;
    park(rawId, true);
  }
  state.nextRefIndex = cursor;
  return outcome;
}
