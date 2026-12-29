import 'package:shared_preferences/shared_preferences.dart';

import '../../core/providers/app_providers.dart' show SharedPreferencesCache;
import '../../router/consolidation_schedule.dart';
import 'app_runtime_container.dart';

/// One device preference, shared by all partners. The scheduler still uses its
/// existing process-wide reader, never this platform cache.
const String kMemoryIntervalHoursPrefKey =
    'partner_memory_consolidation_interval_hours_v1';

bool isMemoryIntervalHoursValid(int value) =>
    value >= ConsolidationScheduleConfig.minIntervalHoursLowerBound &&
    value <= ConsolidationScheduleConfig.minIntervalHoursUpperBound;

/// Both editions initialize the scheduler after this step.
void restoreMemoryInterval() {
  final reader = AppRuntimeContainer.instance.consolidationConfigReader;
  try {
    hydrateMemoryIntervalFromPrefs(reader, SharedPreferencesCache.instance);
  } catch (_) {
    hydrateMemoryIntervalFromPrefs(reader, null);
  }
}

/// Restore only the interval before application and scheduling startup.
void hydrateMemoryIntervalFromPrefs(
  MutableConsolidationConfigReader reader,
  SharedPreferences? prefs,
) {
  final Object? raw = prefs?.get(kMemoryIntervalHoursPrefKey);
  final int hours = raw is int && isMemoryIntervalHoursValid(raw)
      ? raw
      : ConsolidationScheduleConfig.defaultMinIntervalHours;
  reader.config = reader.read().copyWith(minIntervalHours: hours);
}

enum MemoryIntervalSaveResult { saved, failed, busy }

bool _saving = false;

/// Confirm the platform accepted the write and can read it back. The legacy
/// prefs cache updates optimistically, so a cached match alone proves nothing.
Future<MemoryIntervalSaveResult> saveMemoryIntervalHours({
  required MutableConsolidationConfigReader reader,
  required int hours,
}) async {
  if (_saving) return MemoryIntervalSaveResult.busy;
  final SharedPreferences? prefs = SharedPreferencesCache.instance;
  if (prefs == null || !isMemoryIntervalHoursValid(hours)) {
    return MemoryIntervalSaveResult.failed;
  }
  _saving = true;
  try {
    bool accepted = false;
    try {
      accepted = await prefs.setInt(kMemoryIntervalHoursPrefKey, hours);
    } catch (_) {
      // Reload once even on failure to discard any optimistic cache value.
    }
    await prefs.reload();
    final Object? observed = prefs.get(kMemoryIntervalHoursPrefKey);
    if (!accepted || observed is! int || observed != hours) {
      return MemoryIntervalSaveResult.failed;
    }
    reader.config = reader.read().copyWith(minIntervalHours: hours);
    return MemoryIntervalSaveResult.saved;
  } catch (_) {
    // No compensating write: if storage is uncertain, keep the running value.
    return MemoryIntervalSaveResult.failed;
  } finally {
    _saving = false;
  }
}
