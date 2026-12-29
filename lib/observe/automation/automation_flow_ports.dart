/// 多步流程与真实通知来源之间的薄接缝。
///
/// 只做纯转换：算整理起点、把通知事实规范成字符串键的行、再交给整理函数。
/// 平台通道与通知中转站由启动装配注入，便于用合成数据验证去重与空清单。
library;

import 'automation_flow_executor.dart';
import 'automation_flow_samples.dart';

/// 整理步骤的起点时刻。
///
/// 参数 `sinceHour` 默认 20。当天这个时刻还没到时取前一天同一时刻，
/// 例如 07:30 的汇总从昨晚 20:00 起算。非法小时返回 null，由调用方明确失败。
DateTime? collectSinceOf(
  Map<String, Object?> params,
  DateTime now, {
  int defaultSinceHour = 20,
}) {
  final Object? raw = params['sinceHour'];
  final int? parsed = raw is num ? raw.toInt() : int.tryParse('$raw');
  final int hour = raw == null ? defaultSinceHour : (parsed ?? -1);
  if (hour < 0 || hour > 23) return null;
  final DateTime today = DateTime(now.year, now.month, now.day, hour);
  return today.isAfter(now) ? today.subtract(const Duration(days: 1)) : today;
}

/// 把通知中转站给出的列表规范成字符串键的只读行，非映射项直接丢弃。
List<Map<String, Object?>> normalizeNotificationRows(Object? raw) {
  if (raw is! List) return const <Map<String, Object?>>[];
  final List<Map<String, Object?>> rows = <Map<String, Object?>>[];
  for (final Object? item in raw) {
    if (item is! Map) continue;
    rows.add(
      Map<String, Object?>.unmodifiable(<String, Object?>{
        for (final MapEntry<Object?, Object?> entry in item.entries)
          '${entry.key}': entry.value,
      }),
    );
  }
  return List<Map<String, Object?>>.unmodifiable(rows);
}

/// 用真实通知行整理取件清单。空清单返回空摘要，界面据此不打扰人。
AutomationFlowCollected collectParcelsFromNotifications({
  required List<Map<String, Object?>> notifications,
  required DateTime since,
  int maxItems = 8,
  bool interrupted = false,
}) => organizeParcelNotifications(
  notifications,
  since: since,
  interrupted: interrupted,
  maxItems: maxItems,
);
