import 'package:flutter/material.dart';

import '../../core/contracts/record_filter.dart';
import 'filter_models.dart';

class FilterOption {
  final String value;
  final String label;

  const FilterOption({required this.value, required this.label});
}

sealed class FilterSection {
  final String name;
  final String label;

  const FilterSection({required this.name, required this.label});
}

class FieldFilterSection extends FilterSection {
  final List<FilterOption> options;
  final bool allowMultiSelect;
  final String? parentFieldKey;

  const FieldFilterSection({
    required super.name,
    required super.label,
    required this.options,
    this.allowMultiSelect = true,
    this.parentFieldKey,
  });
}

class DateRangeFilterSection extends FilterSection {
  final List<DatePreset> presets;
  final bool allowCustom;
  final String? nullOptionLabel; // 如"待排期"，选中时筛选该字段为null的记录

  const DateRangeFilterSection({
    required super.name,
    required super.label,
    this.presets = const [
      DatePreset.all,
      DatePreset.lastMonth,
      DatePreset.thisMonth,
      DatePreset.thisYear,
      DatePreset.last30Days,
      DatePreset.last90Days,
    ],
    this.allowCustom = true,
    this.nullOptionLabel,
  });
}

class NumberRangeFilterSection extends FilterSection {
  final double? min;
  final double? max;
  final double? step;
  final List<NumberPreset> presets;

  const NumberRangeFilterSection({
    required super.name,
    required super.label,
    this.min,
    this.max,
    this.step,
    this.presets = const [],
  });
}

class NumberPreset {
  final String label;
  final double? min;
  final double? max;

  const NumberPreset({required this.label, this.min, this.max});
}

enum DatePreset {
  all,
  lastMonth,
  thisMonth,
  thisYear,
  last30Days,
  last90Days,
  custom;

  String get label {
    switch (this) {
      case DatePreset.all:
        return '全部';
      case DatePreset.lastMonth:
        return '上月';
      case DatePreset.thisMonth:
        return '本月';
      case DatePreset.thisYear:
        return '本年';
      case DatePreset.last30Days:
        return '近30天';
      case DatePreset.last90Days:
        return '近90天';
      case DatePreset.custom:
        return '自定义';
    }
  }

  DateTimeRange? resolve(DateTime now) {
    switch (this) {
      case DatePreset.all:
        return null;
      case DatePreset.lastMonth:
        final start = DateTime(now.year, now.month - 1, 1);
        final end = DateTime(now.year, now.month, 0);
        return DateTimeRange(start: start, end: end);
      case DatePreset.thisMonth:
        final start = DateTime(now.year, now.month, 1);
        final end = DateTime(now.year, now.month + 1, 0);
        return DateTimeRange(start: start, end: end);
      case DatePreset.thisYear:
        final start = DateTime(now.year, 1, 1);
        final end = DateTime(now.year, 12, 31);
        return DateTimeRange(start: start, end: end);
      case DatePreset.last30Days:
        final end = now;
        final start = now.subtract(const Duration(days: 29));
        return DateTimeRange(start: start, end: end);
      case DatePreset.last90Days:
        final end = now;
        final start = now.subtract(const Duration(days: 89));
        return DateTimeRange(start: start, end: end);
      case DatePreset.custom:
        return null;
    }
  }

  /// 将 [range] 匹配到已知预设，无法匹配则返回 [DatePreset.custom]。
  /// [range] 为 null 时返回 [DatePreset.all]。
  static DatePreset matchPreset(DateTimeRange? range) {
    if (range == null) return DatePreset.all;
    final now = DateTime.now();
    for (final preset in DatePreset.values) {
      if (preset == DatePreset.custom) continue;
      final resolved = preset.resolve(now);
      if (resolved == null) continue;
      if (_sameDay(resolved.start, range.start) &&
          _sameDay(resolved.end, range.end)) {
        return preset;
      }
    }
    return DatePreset.custom;
  }

  static bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;
}

class FilterConfig {
  final List<String> visibleFields;
  final Map<String, dynamic> defaultValues;

  const FilterConfig({
    this.visibleFields = const [],
    this.defaultValues = const {},
  });
}

class FilterResult implements RecordFilter {
  final Map<String, Set<String>> fieldValues;
  final DateTimeRange? dateRange;

  /// 用户上次选择的时间预设 key（如 'thisWeek' / 'nextWeek' / 'thisMonth' / 'all' / 'custom'）。
  /// 用于标题文案显示预设名称，避免回退为"自定义"。
  final String? datePresetKey;
  final Map<String, NumberRange> numberRanges;
  final SortOption? sortOption;

  const FilterResult({
    this.fieldValues = const {},
    this.dateRange,
    this.datePresetKey,
    this.numberRanges = const {},
    this.sortOption,
  });

  bool get isEmpty =>
      fieldValues.isEmpty &&
      dateRange == null &&
      numberRanges.isEmpty &&
      sortOption == null;

  bool get isNotEmpty => !isEmpty;

  @override
  bool get isActive => isNotEmpty;

  /// 用户通过筛选面板/卡片点击添加的额外筛选条件。
  ///
  /// 不包含 [dateRange]（时间范围由左上角标题选择控制，与"筛选"概念分离）。
  /// 用于判断 AppBar 筛选按钮红点：仅当 [hasUserFilter] 为 true 时才应显示红点。
  bool get hasUserFilter =>
      fieldValues.isNotEmpty || numberRanges.isNotEmpty || sortOption != null;

  /// 用户筛选条件数量（不含时间范围）。
  /// 用于 AppBar 筛选按钮的数字徽标，与 [hasUserFilter] 配对使用。
  int get userFilterCount {
    int count = 0;
    if (fieldValues.isNotEmpty) count += fieldValues.length;
    if (numberRanges.isNotEmpty) count += numberRanges.length;
    if (sortOption != null) count++;
    return count;
  }

  int get activeFilterCount {
    int count = 0;
    if (fieldValues.isNotEmpty) count += fieldValues.length;
    if (dateRange != null) count++;
    if (numberRanges.isNotEmpty) count += numberRanges.length;
    return count;
  }

  @override
  int get activeCount => activeFilterCount;

  Map<String, dynamic> toJson() => {
    'fieldValues': fieldValues.map((k, v) => MapEntry(k, v.toList())),
    if (dateRange != null)
      'dateRange': {
        'start': dateRange!.start.toIso8601String(),
        'end': dateRange!.end.toIso8601String(),
      },
    if (datePresetKey != null) 'datePresetKey': datePresetKey,
    'numberRanges': numberRanges.map((k, v) => MapEntry(k, v.toJson())),
    if (sortOption != null) 'sortOption': sortOption!.toJson(),
  };

  factory FilterResult.fromJson(Map<String, dynamic> json) => FilterResult(
    fieldValues:
        (json['fieldValues'] as Map<String, dynamic>?)?.map(
          (k, v) => MapEntry(k, (v as List).map((e) => e.toString()).toSet()),
        ) ??
        {},
    dateRange: json['dateRange'] != null
        ? DateTimeRange(
            start: DateTime.parse(
              (json['dateRange'] as Map<String, dynamic>)['start'],
            ),
            end: DateTime.parse(
              (json['dateRange'] as Map<String, dynamic>)['end'],
            ),
          )
        : null,
    datePresetKey: json['datePresetKey'] as String?,
    numberRanges:
        (json['numberRanges'] as Map<String, dynamic>?)?.map(
          (k, v) =>
              MapEntry(k, NumberRange.fromJson(v as Map<String, dynamic>)),
        ) ??
        {},
    sortOption: json['sortOption'] != null
        ? SortOption.fromJson(json['sortOption'] as Map<String, dynamic>)
        : null,
  );
}
