/// 浮窗与锁屏气泡交互按钮的闭集定义、文案宽度裁切与场景模板（V1.6-W2）。
///
/// Kotlin 侧只负责呈现卡片与把点击事件经 `onBubbleInteraction` 上报，
/// 不写业务数据库、不直接修改任务状态；所有按钮归一化与场景动作构造
/// 收口在本文件，保证气泡工具面、闹钟兜底面与偏离提醒面行为一致。
library;

import '../observe/care/care_models.dart' show CareResponse, CareResponseKind;

/// 气泡按钮数量上限（0..3）。
const int kMaxBubbleActions = 3;

/// 按钮文案最大半角宽度单位（全角/CJK 计 2，半角 ASCII 计 1；12 单位 = 6 汉字）。
const int kMaxBubbleActionLabelHalfUnits = 12;

/// 气泡交互按钮语义闭集。
enum BubbleActionKind {
  completeTask('complete_task'),
  snoozeReminder('snooze_reminder'),
  backToTask('back_to_task'),
  takeBreak('take_break'),
  openQuickChat('open_quick_chat'),
  openFullPage('open_full_page'),
  thisIsCourse('this_is_course'),
  remindAfter('remind_after'),
  dismiss('dismiss');

  const BubbleActionKind(this.wire);

  final String wire;

  static BubbleActionKind? tryParse(String? raw) {
    if (raw == null) return null;
    final String normalized = raw.trim();
    for (final BubbleActionKind kind in values) {
      if (kind.wire == normalized) return kind;
    }
    return null;
  }
}

/// 单枚气泡交互胶囊按钮。
class BubbleActionButton {
  const BubbleActionButton({
    required this.id,
    required this.label,
    required this.kind,
    this.payload = const <String, String>{},
  });

  final String id;
  final String label;
  final BubbleActionKind kind;
  final Map<String, String> payload;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'label': label,
    'kind': kind.wire,
    'payload': payload,
  };

  factory BubbleActionButton.fromJson(Map<String, Object?> map) {
    final String rawId = (map['id'] ?? '').toString().trim();
    final String rawLabel = (map['label'] ?? '').toString();
    final BubbleActionKind kind =
        BubbleActionKind.tryParse(map['kind']?.toString()) ??
        (throw const FormatException('unknown bubble action'));
    final Map<String, String> payload = <String, String>{};
    final Object? rawPayload = map['payload'];
    if (rawPayload is Map) {
      for (final MapEntry<Object?, Object?> entry in rawPayload.entries) {
        final String k = entry.key?.toString().trim() ?? '';
        if (k.isEmpty || entry.value == null) continue;
        payload[k] = entry.value.toString();
      }
    }
    final String label = BubbleActionNormalizer.clampLabel(rawLabel);
    return BubbleActionButton(
      id: rawId.isEmpty ? kind.wire : rawId,
      label: label,
      kind: kind,
      payload: payload,
    );
  }
}

/// 气泡动作文案与按钮列表归一化器。
abstract final class BubbleActionNormalizer {
  /// 计算单个 Unicode 码点的展示宽度（全角计 2，半角 ASCII 计 1）。
  static int runeDisplayWidth(int rune) => rune <= 0x7F ? 1 : 2;

  /// 计算整段文字的显示宽度（半角单位）。
  static int displayWidthOf(String text) {
    int total = 0;
    for (final int rune in text.runes) {
      total += runeDisplayWidth(rune);
    }
    return total;
  }

  /// 按全角 2 单位 / 半角 1 单位的上限裁切按钮标签（默认 12 单位 = 6 汉字）。
  static String clampLabel(
    String raw, {
    int maxHalfUnits = kMaxBubbleActionLabelHalfUnits,
  }) {
    final String trimmed = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (trimmed.isEmpty) return '';
    if (displayWidthOf(trimmed) <= maxHalfUnits) return trimmed;
    final int ellipsisWidth = runeDisplayWidth(0x2026);
    final int limit = maxHalfUnits > ellipsisWidth
        ? maxHalfUnits - ellipsisWidth
        : maxHalfUnits;
    final StringBuffer out = StringBuffer();
    int used = 0;
    for (final int rune in trimmed.runes) {
      final int w = runeDisplayWidth(rune);
      if (used + w > limit) break;
      out.writeCharCode(rune);
      used += w;
    }
    final String prefix = out.toString().trimRight();
    if (prefix.isEmpty) return '';
    return used + ellipsisWidth <= maxHalfUnits ? '$prefix\u2026' : prefix;
  }

  /// 归一化来自模型参数或场景模板的动作列表：去空标签、截短、去重 id 并限最多 3 个。
  static List<BubbleActionButton> normalizeList(List<Object?>? raw) {
    if (raw == null || raw.isEmpty) return const <BubbleActionButton>[];
    final List<BubbleActionButton> result = <BubbleActionButton>[];
    final Set<String> seenIds = <String>{};
    for (final Object? entry in raw) {
      if (result.length >= kMaxBubbleActions) break;
      BubbleActionButton? candidate;
      if (entry is BubbleActionButton) {
        final String label = clampLabel(entry.label);
        if (label.isEmpty) continue;
        candidate = BubbleActionButton(
          id: entry.id.trim().isEmpty ? entry.kind.wire : entry.id.trim(),
          label: label,
          kind: entry.kind,
          payload: entry.payload,
        );
      } else if (entry is Map) {
        final Map<String, Object?> typed = <String, Object?>{
          for (final MapEntry<Object?, Object?> kv in entry.entries)
            if (kv.key != null) kv.key.toString(): kv.value,
        };
        if (BubbleActionKind.tryParse(typed['kind']?.toString()) == null) {
          continue;
        }
        final BubbleActionButton parsed = BubbleActionButton.fromJson(typed);
        if (parsed.label.isEmpty) continue;
        candidate = parsed;
      }
      if (candidate == null) continue;
      String uniqueId = candidate.id;
      int suffix = 1;
      while (!seenIds.add(uniqueId)) {
        suffix++;
        uniqueId = '${candidate.id}_$suffix';
      }
      if (uniqueId != candidate.id) {
        candidate = BubbleActionButton(
          id: uniqueId,
          label: candidate.label,
          kind: candidate.kind,
          payload: candidate.payload,
        );
      }
      result.add(candidate);
    }
    return result;
  }

  /// 待办到点提醒。点正文仍可回复；静默取消只收起本次，不取消未来提醒。
  static List<BubbleActionButton> taskReminderActions({
    required String taskId,
    required String taskTitle,
    String? occurrenceId,
    int snoozeMinutes = 10,
  }) {
    final int minutes = snoozeMinutes.clamp(1, 180);
    final Map<String, String> basePayload = <String, String>{
      'taskId': taskId,
      if (taskTitle.trim().isNotEmpty) 'title': taskTitle.trim(),
      if (occurrenceId != null && occurrenceId.trim().isNotEmpty)
        'occurrenceId': occurrenceId.trim(),
    };
    return <BubbleActionButton>[
      BubbleActionButton(
        id: 'snooze',
        label: clampLabel('稍后$minutes分'),
        kind: BubbleActionKind.snoozeReminder,
        payload: <String, String>{...basePayload, 'minutes': '$minutes'},
      ),
      BubbleActionButton(
        id: 'complete',
        label: clampLabel('已完成'),
        kind: BubbleActionKind.completeTask,
        payload: basePayload,
      ),
      BubbleActionButton(
        id: 'dismiss',
        label: clampLabel('静默取消'),
        kind: BubbleActionKind.dismiss,
        payload: basePayload,
      ),
    ];
  }

  /// 计划偏离关心模板：回去继续 / 歇10分钟 / 聊聊。
  ///
  /// 小屏只露这三枚；展开后的纠正、稍后叫我与关闭见
  /// [planDeviationExpandedActions]。单纯「歇10分钟」只暂停本实例，
  /// 不设置任何系统闹钟；只有明确点「十分钟后叫我」才排一次本地提醒。
  static List<BubbleActionButton> planDeviationActions({
    required String taskId,
    required String taskTitle,
    String? occurrenceId,
    String? decisionId,
    int? planVersion,
    int restMinutes = 10,
  }) {
    final Map<String, String> basePayload = <String, String>{
      'taskId': taskId,
      if (taskTitle.trim().isNotEmpty) 'title': taskTitle.trim(),
      if (occurrenceId != null && occurrenceId.trim().isNotEmpty)
        'occurrenceId': occurrenceId.trim(),
      if (decisionId != null && decisionId.trim().isNotEmpty)
        'decisionId': decisionId.trim(),
      if (planVersion != null) 'planVersion': '$planVersion',
    };
    return <BubbleActionButton>[
      BubbleActionButton(
        id: 'resume',
        label: clampLabel('回去继续'),
        kind: BubbleActionKind.backToTask,
        payload: basePayload,
      ),
      BubbleActionButton(
        id: 'break',
        label: clampLabel('歇10分钟'),
        kind: BubbleActionKind.takeBreak,
        payload: <String, String>{...basePayload, 'minutes': '$restMinutes'},
      ),
      BubbleActionButton(
        id: 'chat',
        label: clampLabel('聊聊'),
        kind: BubbleActionKind.openQuickChat,
        payload: basePayload,
      ),
    ];
  }

  /// 计划偏离展开后的补充动作：这就是课程（只更正当前资源与任务）、
  /// 十分钟后叫我（排一次本地提醒）与先不用（本段不再催）。
  static List<BubbleActionButton> planDeviationExpandedActions({
    required String taskId,
    required String taskTitle,
    String? occurrenceId,
    String? decisionId,
    int? planVersion,
    String? resourceTopicKey,
    int remindAfterSeconds = 600,
  }) {
    final Map<String, String> basePayload = <String, String>{
      'taskId': taskId,
      if (taskTitle.trim().isNotEmpty) 'title': taskTitle.trim(),
      if (occurrenceId != null && occurrenceId.trim().isNotEmpty)
        'occurrenceId': occurrenceId.trim(),
      if (decisionId != null && decisionId.trim().isNotEmpty)
        'decisionId': decisionId.trim(),
      if (planVersion != null) 'planVersion': '$planVersion',
      if (resourceTopicKey != null && resourceTopicKey.trim().isNotEmpty)
        'resourceTopicKey': resourceTopicKey.trim(),
    };
    return <BubbleActionButton>[
      BubbleActionButton(
        id: 'this_is_course',
        label: clampLabel('这就是课程'),
        kind: BubbleActionKind.thisIsCourse,
        payload: basePayload,
      ),
      BubbleActionButton(
        id: 'remind_after',
        label: clampLabel('十分钟后叫我'),
        kind: BubbleActionKind.remindAfter,
        payload: <String, String>{
          ...basePayload,
          'seconds': '$remindAfterSeconds',
        },
      ),
      BubbleActionButton(
        id: 'dismiss_episode',
        label: clampLabel('先不用'),
        kind: BubbleActionKind.dismiss,
        payload: basePayload,
      ),
    ];
  }

  /// 气泡按钮到 CareEpisode 回应类型的映射（仅限计划关怀相关按钮）。
  static CareResponseKind? careResponseFor(BubbleActionKind kind) {
    switch (kind) {
      case BubbleActionKind.backToTask:
        return CareResponseKind.backToTask;
      case BubbleActionKind.takeBreak:
        return CareResponseKind.restOnly;
      case BubbleActionKind.thisIsCourse:
        return CareResponseKind.thisResourceIsCourse;
      case BubbleActionKind.remindAfter:
        return CareResponseKind.remindAfter;
      case BubbleActionKind.dismiss:
        return CareResponseKind.dismissIgnore;
      case BubbleActionKind.completeTask:
      case BubbleActionKind.snoozeReminder:
      case BubbleActionKind.openQuickChat:
      case BubbleActionKind.openFullPage:
        return null;
    }
  }

  /// 把一枚已归一化的气泡按钮翻成关怀回应命令。
  static CareResponse? careResponseFromButton(
    BubbleActionButton button, {
    String? resourceTopicKey,
  }) {
    final CareResponseKind? kind = careResponseFor(button.kind);
    if (kind == null) return null;
    switch (kind) {
      case CareResponseKind.backToTask:
        return CareResponse(kind: kind);
      case CareResponseKind.restOnly:
        final int minutes =
            (int.tryParse(button.payload['minutes'] ?? '') ?? 10).clamp(1, 120);
        return CareResponse(kind: kind, restSeconds: minutes * 60);
      case CareResponseKind.remindAfter:
        final int seconds =
            (int.tryParse(button.payload['seconds'] ?? '') ?? 600).clamp(
              1,
              3600,
            );
        return CareResponse(
          kind: kind,
          remindAfterSeconds: seconds,
          actionId: button.payload['actionId'],
        );
      case CareResponseKind.thisResourceIsCourse:
        return CareResponse(
          kind: kind,
          resourceTopicKey:
              resourceTopicKey ?? button.payload['resourceTopicKey'],
        );
      case CareResponseKind.dismissIgnore:
        return CareResponse(kind: kind);
    }
  }
}
