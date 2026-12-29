/// `HostSessionObserver` 的轻量纯值模型与文本/事件工具函数。
library;

/// 一条待确认的「停止」（观察器内部状态，收工判定与宽限期共用）。
class PendingStop {
  PendingStop({
    required this.sessionId,
    required this.seq,
    required this.reason,
    required this.deadline,
  });

  final String sessionId;
  final int seq;
  final String reason;
  final DateTime deadline;
}

// 一轮的观察素材 [ObserverTurnTrace] 与会话收口事实 [HostTurnFacts] 已移入
// `host_turn_facts.dart`：观察端与回收端必须读同一份事实，不能各留一份。

/// 格式化本地时间 `MM-DD HH:MM`。
String observerStampOf(DateTime at) {
  final DateTime local = at.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

/// 按句界裁到 [limit] 以内：宁可短一句，不留半截话。
String? observerClipBody(String? raw, int limit) {
  if (raw == null) return null;
  final String text = raw.trim();
  if (text.isEmpty || limit <= 0) return null;
  if (text.length <= limit) return text;
  final String head = text.substring(0, limit);
  int cut = -1;
  for (final String mark in const <String>[
    '。',
    '！',
    '？',
    '；',
    '\n',
    '.',
    '!',
    '?',
    ';',
  ]) {
    final int at = head.lastIndexOf(mark);
    if (at > cut) cut = at;
  }
  return cut > 0 ? head.substring(0, cut + 1) : head;
}

/// 将动态 Map 安全归一化为 `Map<String, Object?>`。
Map<String, Object?> observerAsMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in value.entries)
        if (entry.key is String) entry.key! as String: entry.value,
    };
  }
  return const <String, Object?>{};
}

/// 提取候选列表中首个非空字符串 ID。
String? observerFirstId(List<Object?> candidates) {
  for (final Object? value in candidates) {
    if (value is String && value.trim().isNotEmpty) return value.trim();
  }
  return null;
}
