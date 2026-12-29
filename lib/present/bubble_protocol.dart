part of 'bridge_protocol.dart';

/// 只用于呈现。时间是任务的计划开始时间，不是闹钟触发时间。
/// 不进入动作参数，也不从正文、引用或按钮文案推断。
class BubbleSchedule {
  const BubbleSchedule({
    required this.title,
    required this.start,
    required this.allDay,
    this.compactBody,
  });

  final String title;
  final DateTime start;
  final bool allDay;

  /// 仅用于已渲染日程行的卡片，原文保留给旧通道与点按回复的上下文。
  final String? compactBody;

  Map<String, Object?> toJson() => <String, Object?>{
    'title': title,
    'startMs': start.millisecondsSinceEpoch,
    'allDay': allDay,
    if (compactBody != null) 'compactBody': compactBody,
  };
}

/// 增强悬浮气泡下行载荷（V1.6-W2 独立 WindowManager 卡片）。
class EnhancedBubblePayload {
  const EnhancedBubblePayload({
    required this.bubbleId,
    required this.text,
    this.emotions = const <String>[],
    this.category,
    this.actions = const <BubbleActionButton>[],
    this.schedule,
    this.durationMs,
    this.important = false,
    this.taskId,
    this.occurrenceId,
  });

  final String bubbleId;
  final String text;
  final List<String> emotions;
  final String? category;
  final List<BubbleActionButton> actions;
  final BubbleSchedule? schedule;
  final int? durationMs;
  final bool important;
  final String? taskId;
  final String? occurrenceId;

  Map<String, Object?> toJson() => <String, Object?>{
    'bubbleId': bubbleId,
    'text': text,
    if (schedule != null) 'schedule': schedule!.toJson(),
    'emotions': emotions,
    if (category != null && category!.trim().isNotEmpty) 'category': category!.trim(),
    'actions': <Map<String, Object?>>[
      for (final BubbleActionButton a in actions.take(kMaxBubbleActions)) a.toJson(),
    ],
    if (durationMs != null && durationMs! > 0) 'durationMs': durationMs,
    'important': important,
    if (taskId != null && taskId!.trim().isNotEmpty) 'taskId': taskId!.trim(),
    if (occurrenceId != null && occurrenceId!.trim().isNotEmpty)
      'occurrenceId': occurrenceId!.trim(),
  };
}

/// 原生增强气泡的上行交互事件（按钮点击 / 点击正文 / 划掉 / 超时）。
class BubbleInteractionReport {
  const BubbleInteractionReport({
    required this.bubbleId,
    required this.event,
    required this.at,
    this.actionId,
    this.actionKind,
    this.payload = const <String, String>{},
    this.bubbleText = '',
    this.external = false,
  });

  final String bubbleId;

  /// 事件类型：`action_click` / `body_tap` / `swipe_dismiss` / `timeout`。
  final String event;
  final DateTime at;
  final String? actionId;
  final BubbleActionKind? actionKind;
  final Map<String, String> payload;
  final String bubbleText;
  final bool external;

  static BubbleInteractionReport? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final String? event = raw['event']?.toString().trim();
    if (event == null || event.isEmpty) return null;
    final String bubbleId = (raw['bubbleId'] ?? '').toString().trim();
    final DateTime at =
        DateTime.tryParse((raw['at'] ?? '').toString()) ?? DateTime.now();
    final Map<String, String> payload = <String, String>{};
    final Object? rawPayload = raw['payload'];
    if (rawPayload is Map) {
      for (final MapEntry<Object?, Object?> kv in rawPayload.entries) {
        final String k = kv.key?.toString().trim() ?? '';
        if (k.isEmpty || kv.value == null) continue;
        payload[k] = kv.value.toString();
      }
    }
    return BubbleInteractionReport(
      bubbleId: bubbleId,
      event: event,
      at: at,
      actionId: raw['actionId']?.toString(),
      actionKind: BubbleActionKind.tryParse(raw['actionKind']?.toString()),
      payload: payload,
      bubbleText: (raw['bubbleText'] ?? '').toString(),
      external: raw['external'] == true,
    );
  }
}

/// 独立悬浮气泡增强通道（**独立于 [PresentBridgeWriter]**，避免波及现有替身）。
abstract class EnhancedBubbleSink {
  Future<void> showEnhancedBubble(EnhancedBubblePayload payload);
  Future<void> dismissOverlayBubble();
}
