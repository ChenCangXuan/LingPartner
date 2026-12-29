import 'dart:convert';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../../core/providers/app_providers.dart';

class CalendarSettings {
  final bool showAllDayTasks;
  final int startHour;
  final int endHour;
  final int firstDayOfWeek;

  const CalendarSettings({
    this.showAllDayTasks = true,
    this.startHour = 9,
    this.endHour = 24,
    this.firstDayOfWeek = 1,
  });

  Map<String, dynamic> toJson() => {
        'showAllDayTasks': showAllDayTasks,
        'startHour': startHour,
        'endHour': endHour,
        'firstDayOfWeek': firstDayOfWeek,
      };

  factory CalendarSettings.fromJson(Map<String, dynamic> json) =>
      CalendarSettings(
        showAllDayTasks: json['showAllDayTasks'] as bool? ?? true,
        startHour: json['startHour'] as int? ?? 9,
        endHour: json['endHour'] as int? ?? 24,
        firstDayOfWeek: json['firstDayOfWeek'] as int? ?? 1,
      );

  CalendarSettings copyWith({
    bool? showAllDayTasks,
    int? startHour,
    int? endHour,
    int? firstDayOfWeek,
  }) {
    return CalendarSettings(
      showAllDayTasks: showAllDayTasks ?? this.showAllDayTasks,
      startHour: startHour ?? this.startHour,
      endHour: endHour ?? this.endHour,
      firstDayOfWeek: firstDayOfWeek ?? this.firstDayOfWeek,
    );
  }
}

class CalendarSettingsNotifier extends Notifier<CalendarSettings> {
  static const _prefKey = 'calendar_settings';

  @override
  CalendarSettings build() {
    final prefs = ref.read(sharedPreferencesProvider);
    final saved = prefs.getString(_prefKey);
    if (saved != null) {
      try {
        return CalendarSettings.fromJson(
          Map<String, dynamic>.from(jsonDecode(saved)),
        );
      } catch (_) {}
    }
    return const CalendarSettings();
  }

  void update(CalendarSettings settings) {
    state = settings;
    final prefs = ref.read(sharedPreferencesProvider);
    prefs.setString(_prefKey, jsonEncode(settings.toJson()));
  }
}

final calendarSettingsProvider =
    NotifierProvider<CalendarSettingsNotifier, CalendarSettings>(
  CalendarSettingsNotifier.new,
);
