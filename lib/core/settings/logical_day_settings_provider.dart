/// 统一生活日设置的响应式 Provider（单一真源：`lib/business/logical_day.dart::LogicalDay`）。
///
/// 只保留一项用户设置：「我的一天从几点开始」（默认 `4`，设为 `0` 即自然日）。
/// 修改后同步持久化到 `SharedPreferences` 并更新 `LogicalDay.setCurrentStartHour`，
/// 仅影响之后的新归属，绝不重排历史数据。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../business/logical_day.dart';
import '../providers/app_providers.dart' show SharedPreferencesCache;
import '../time/testable_clock.dart';

export '../../business/logical_day.dart' show LogicalDay, LogicalDaySettings;

/// SharedPreferences 键：唯一生活日日界小时（整数 `0..23`，默认 `4`）。
const String kLogicalDayStartHourPrefKey = 'logical_day_start_hour_v2';

/// 从 SharedPreferences 读取并同步进程级生活日界小时（启动期调用）。
int hydrateLogicalDayStartHourFromPrefs([SharedPreferences? prefs]) {
  final SharedPreferences? store = prefs ?? SharedPreferencesCache.instance;
  final int? stored = store?.getInt(kLogicalDayStartHourPrefKey);
  final int resolved = (stored != null && stored >= 0 && stored <= 23)
      ? stored
      : LogicalDaySettings.defaultStartHour;
  LogicalDay.setCurrentStartHour(resolved);
  return resolved;
}

class LogicalDaySettingsNotifier extends Notifier<LogicalDaySettings> {
  @override
  LogicalDaySettings build() {
    final int hour = hydrateLogicalDayStartHourFromPrefs();
    return LogicalDaySettings(dayStartHour: hour);
  }

  /// 更新「我的一天从几点开始」（`0..23`，`0` = 自然日）。
  /// 仅影响之后的新归属，绝不重排历史数据。
  Future<void> setDayStartHour(int hour) async {
    final int clamped = hour.clamp(0, 23);
    LogicalDay.setCurrentStartHour(clamped);
    state = LogicalDaySettings(dayStartHour: clamped);
    final SharedPreferences? store = SharedPreferencesCache.instance;
    if (store != null) {
      await store.setInt(kLogicalDayStartHourPrefKey, clamped);
    }
  }

  /// 兼容旧接口：转发至 [setDayStartHour]。
  Future<void> setCutoffHour(int hour) => setDayStartHour(hour);

  /// 兼容旧接口：关闭等价设为 `0`（自然日），开启若当前为 0 则恢复默认 `4`。
  Future<void> setEnabled(bool value) => setDayStartHour(
    value
        ? (state.dayStartHour > 0
              ? state.dayStartHour
              : LogicalDaySettings.defaultStartHour)
        : 0,
  );
}

final logicalDaySettingsProvider =
    NotifierProvider<LogicalDaySettingsNotifier, LogicalDaySettings>(
      LogicalDaySettingsNotifier.new,
    );

/// 当前生活日（00:00:00 本地日期，由 `LogicalDay.logicalTodayAt` 唯一计算）。
final logicalTodayProvider = Provider<DateTime>((Ref ref) {
  final LogicalDaySettings settings = ref.watch(logicalDaySettingsProvider);
  return LogicalDay.logicalTodayAt(TestableClock.now(), settings);
});

/// 判断给定 [date] 是否属于当前生活日（纯计算，无额外状态）。
bool isLogicalToday(DateTime date, DateTime logicalToday) {
  final DateTime d = LogicalDay.calendarDateOf(date);
  final DateTime today = LogicalDay.calendarDateOf(logicalToday);
  return d == today;
}

@visibleForTesting
void resetLogicalDaySettingsForTesting() {
  LogicalDay.resetCurrentStartHourForTesting();
}
