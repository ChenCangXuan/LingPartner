import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/time/calendar_month_layout.dart';
import '../../core/theme/calendar_tokens.dart';
import '../../core/theme/palette/oklch.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/extensions/context_extension.dart';

/// 月份、热度和点击行为共用。宽窗口给每个月留出星期行与更大的日期目标。
class CalendarYearOverview extends StatelessWidget {
  const CalendarYearOverview({
    super.key,
    required this.daily,
    required this.year,
    required this.today,
    required this.firstDayOfWeek,
    required this.open,
    this.desktop = false,
  });
  final Map<DateTime, int> daily;
  final int year;
  final int firstDayOfWeek;
  final DateTime today;
  final ValueChanged<DateTime> open;
  final bool desktop;

  @override
  Widget build(BuildContext context) {
    final denseDayInk = _darkDenseDayInk(context);
    final monthly = List.filled(13, 0);
    var total = 0;
    for (final entry in daily.entries) {
      if (entry.key.year != year) continue;
      monthly[entry.key.month] += entry.value;
      total += entry.value;
    }
    Widget panel(int month, {bool expanded = false}) => _MonthHeat(
      year: year,
      month: month,
      count: monthly[month],
      daily: daily,
      firstDayOfWeek: firstDayOfWeek,
      today: today,
      denseDayInk: denseDayInk,
      open: open,
      expanded: expanded,
    );
    return Column(
      children: [
        _YearSummary(
          total: total,
          year: year,
          today: today,
          firstDayOfWeek: firstDayOfWeek,
        ),
        Expanded(
          child: LayoutBuilder(
            builder: (context, box) {
              if (desktop) {
                final columns = box.maxWidth >= 760
                    ? 4
                    : box.maxWidth >= 540
                    ? 3
                    : 2;
                final rows = 12 ~/ columns;
                final gap = box.maxWidth >= 760 ? AppSpacing.xl : AppSpacing.md;
                const vertical = AppSpacing.md;
                final extent = math.max(
                  AppSpacing.section * 4 + AppSpacing.sm,
                  (box.maxHeight - vertical * rows) / rows,
                );
                return GridView.builder(
                  primary: false,
                  key: ValueKey('year-$year'),
                  padding: const EdgeInsets.only(top: vertical),
                  itemCount: 12,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisExtent: extent,
                    mainAxisSpacing: vertical,
                    crossAxisSpacing: gap,
                  ),
                  itemBuilder: (_, i) => panel(i + 1, expanded: true),
                );
              }
              const quarters = 4;
              const monthGap = AppSpacing.sm;
              final compact =
                  box.maxHeight <
                  quarters * CalendarTokens.yearComfortableMonthHeight +
                      monthGap * (quarters - 1);
              final rowGap = compact
                  ? CalendarTokens.of(context).yearGridSpacing
                  : monthGap;
              final oldMonthHeight = math.max(
                compact
                    ? CalendarTokens.yearCompactMonthHeight
                    : CalendarTokens.yearComfortableMonthHeight,
                (box.maxHeight - rowGap * (quarters - 1)) / quarters,
              );
              // Keep the paper gap without shifting the month or
              // day targets.
              final oldInsets = compact
                  ? CalendarTokens.yearCompactInset * 3
                  : AppSpacing.xs * 2 + AppSpacing.sm;
              const rowLeadingSpace = AppSpacing.lg;
              final quarterHeight =
                  oldMonthHeight - oldInsets + rowLeadingSpace;
              return GridView.builder(
                key: ValueKey('year-$year'),
                padding: EdgeInsets.zero,
                itemCount: quarters,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 1,
                  mainAxisExtent: quarterHeight,
                  mainAxisSpacing: rowGap,
                ),
                itemBuilder: (context, quarter) => Column(
                  children: [
                    const SizedBox(height: rowLeadingSpace),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (
                            var month = quarter * 3 + 1;
                            month <= (quarter + 1) * 3;
                            month++
                          ) ...[
                            if (month != quarter * 3 + 1)
                              const SizedBox(width: monthGap),
                            Expanded(child: panel(month)),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _YearSummary extends StatelessWidget {
  const _YearSummary({
    required this.total,
    required this.year,
    required this.today,
    required this.firstDayOfWeek,
  });

  final int total;
  final int year;
  final DateTime today;
  final int firstDayOfWeek;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final weekStart = '一二三四五六日'[(firstDayOfWeek - 1) % 7];
    final type = Theme.of(context).textTheme;
    final note = type.labelSmall?.copyWith(
      color: ink.textSecondary,
      fontWeight: FontWeight.w400,
      fontVariations: const [FontVariation('wght', 400)],
    );
    return SizedBox(
      height: AppSpacing.section,
      child: Row(
        children: [
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  total == 0 ? '全年暂无任务' : '全年 $total 件',
                  style: type.labelLarge?.copyWith(
                    color: ink.textPrimary,
                    fontWeight: FontWeight.w700,
                    fontVariations: const [FontVariation('wght', 700)],
                  ),
                ),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (year == today.year) ...[
                        Text('今天 · ${today.month}月${today.day}日', style: note),
                        const SizedBox(width: AppSpacing.sm),
                      ],
                      Text('每周始于周$weekStart', style: note),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.s1_5),
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('每天', style: note),
                  for (final tier in _YearHeatTier.values) ...[
                    SizedBox(
                      width: tier == _YearHeatTier.zero
                          ? AppSpacing.s0_75
                          : AppSpacing.sm,
                    ),
                    _YearHeatSwatch(
                      tier: tier,
                      decorationKey: ValueKey('year-legend-${tier.name}'),
                    ),
                    const SizedBox(width: AppSpacing.s0_75),
                    Text(tier.label, style: note),
                  ],
                ],
              ),
              Text('点月份或日期，打开月历', style: note),
            ],
          ),
        ],
      ),
    );
  }
}

// The year view keeps task counts subordinate to the day number. Legend and
// date cells share the same tiers, without changing other calendar heat maps.
enum _YearHeatTier {
  zero('0', 0, 0),
  one('1', .21, .12),
  few('2–3', .385, .21),
  many('4+', .61, .32);

  const _YearHeatTier(this.label, this.lightStrength, this.darkStrength);

  final String label;
  final double lightStrength;
  final double darkStrength;

  static _YearHeatTier forCount(int count) => switch (count) {
    <= 0 => zero,
    1 => one,
    <= 3 => few,
    _ => many,
  };

  Color? fill(BuildContext context) {
    if (this == zero) return null;
    final ink = context.tokenColors;
    return Color.lerp(
      ink.surfaceBase,
      ink.primary300,
      Theme.of(context).brightness == Brightness.dark
          ? darkStrength
          : lightStrength,
    );
  }
}

// Only a below-threshold dark 4+ date needs brighter ink. Choose it once for
// the year, on the light side of the existing ink's hue, without moving the
// heat tiers. Measure the same 8-bit colors that the surface will paint.
Color? _darkDenseDayInk(BuildContext context) {
  if (Theme.of(context).brightness != Brightness.dark) return null;
  const minimumContrast = 4.5;
  const searchSteps = 16;
  final ink = context.tokenColors;
  final background = Color(_YearHeatTier.many.fill(context)!.toARGB32());
  final foreground = Color(ink.textPrimary.toARGB32());
  bool passes(Color color) =>
      Oklch.contrastRatio(color, background) >= minimumContrast;
  if (passes(foreground)) return null;

  final base = Oklch.fromColor(foreground);
  Color at(double lightness) => Color(
    Oklch.toColor(OklchColor(lightness, base.c, base.h, alpha: base.alpha))
        .toARGB32(),
  );

  var low = base.l;
  var high = 1.0;
  var readable = at(high);
  if (!passes(readable)) return null;
  for (var i = 0; i < searchSteps; i++) {
    final lightness = (low + high) / 2;
    final candidate = at(lightness);
    if (passes(candidate)) {
      high = lightness;
      readable = candidate;
    } else {
      low = lightness;
    }
  }
  return readable;
}

class _YearHeatSwatch extends StatelessWidget {
  final bool expanded;
  const _YearHeatSwatch({
    required this.tier,
    required this.decorationKey,
    this.expanded = false,
  });

  final _YearHeatTier tier;
  final Key decorationKey;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return SizedBox.fromSize(
      size: expanded
          ? const Size(AppSpacing.xl, AppSpacing.lg + AppSpacing.half)
          : const Size(AppSpacing.md, AppSpacing.s2_5),
      child: DecoratedBox(
        key: decorationKey,
        decoration: BoxDecoration(
          color: tier.fill(context),
          borderRadius: BorderRadius.circular(context.shape.radiusXs),
          // The legend alone needs a swatch for zero. A zero date has no box.
          border: tier == _YearHeatTier.zero
              ? Border.all(
                  color: ink.dividerSubtle,
                  width: AppSpacing.dividerWidth,
                )
              : null,
        ),
      ),
    );
  }
}

class _YearDayMark extends StatelessWidget {
  final bool expanded;
  const _YearDayMark({
    required this.expanded,
    required this.day,
    required this.count,
    required this.today,
    required this.denseDayInk,
  });

  final int day;
  final int count;
  final bool today;
  final Color? denseDayInk;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final tier = _YearHeatTier.forCount(count);
    return Center(
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (tier != _YearHeatTier.zero)
            _YearHeatSwatch(
              tier: tier,
              decorationKey: const ValueKey('year-heat-fill'),
              expanded: expanded,
            ),
          Text(
            '$day',
            maxLines: 1,
            softWrap: false,
            style: PartnerTypography.monoNum(
              tier == _YearHeatTier.many
                  ? denseDayInk ?? ink.textPrimary
                  : ink.textPrimary,
              size: expanded
                  ? PartnerTypography.bodySmall
                  : PartnerTypography.micro,
              weight: FontWeight.w400,
            ),
          ),
          if (today)
            Positioned(
              bottom: AppSpacing.none,
              child: SizedBox.fromSize(
                size: const Size(AppSpacing.s1_5, AppSpacing.dividerWidth),
                child: ColoredBox(
                  key: const ValueKey('year-today-marker'),
                  color: ink.primaryText,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MonthHeat extends StatelessWidget {
  final bool expanded;
  const _MonthHeat({
    required this.year,
    required this.month,
    required this.count,
    required this.daily,
    required this.firstDayOfWeek,
    required this.today,
    required this.denseDayInk,
    required this.open,
    required this.expanded,
  });

  final int year;
  final int month;
  final int count;
  final Map<DateTime, int> daily;
  final int firstDayOfWeek;
  final DateTime today;
  final Color? denseDayInk;
  final ValueChanged<DateTime> open;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final first = DateTime(year, month);
    final layout = CalendarMonthLayout(first, firstDayOfWeek);
    final offset = layout.offset;
    final length = layout.length;
    final current = year == today.year && month == today.month;
    void openMonth() => open(current ? today : first);
    return Column(
      key: ValueKey('year-month-$month'),
      children: [
        Expanded(
          flex: 2,
          child: Semantics(
            button: true,
            label: '$month月，$count 件任务，打开月历',
            onTap: openMonth,
            excludeSemantics: true,
            child: GestureDetector(
              onTap: openMonth,
              behavior: HitTestBehavior.opaque,
              child: Row(
                children: [
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '$month月',
                        style: PartnerTypography.sectionTitleOf(
                          ink,
                          size: expanded
                              ? PartnerTypography.bodyLarge
                              : PartnerTypography.bodyMedium,
                          color: current ? ink.primaryText : ink.textPrimary,
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        '$count 件',
                        style: TextStyle(
                          color: ink.textSecondary,
                          fontSize: PartnerTypography.label,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (expanded)
          Expanded(
            child: Row(
              children: [
                for (int i = 0; i < 7; i++)
                  Expanded(
                    child: Center(
                      child: Text(
                        '一二三四五六日'[(i + firstDayOfWeek - 1) % 7],
                        style: TextStyle(
                          fontSize: PartnerTypography.label,
                          color: ink.textSecondary,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        for (int row = 0; row < 6; row++)
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (int i = 0; i < 7; i++)
                  Expanded(
                    child: _day(context, row * 7 + i + 1 - offset, length),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _day(BuildContext context, int day, int length) {
    if (day < 1 || day > length) return const SizedBox.shrink();
    final date = DateTime(year, month, day);
    final value = daily[date] ?? 0;
    final isToday = date == today;
    return Semantics(
      button: true,
      label: '$month月$day日，$value 件任务',
      value: isToday ? '今天' : null,
      excludeSemantics: true,
      onTap: () => open(date),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: ValueKey('heat-$month-$day'),
          behavior: HitTestBehavior.opaque,
          onTap: () => open(date),
          child: Tooltip(
            message: '$month月$day日 · $value 件任务',
            excludeFromSemantics: true,
            textStyle: PartnerTypography.fieldValue.copyWith(
              color: Theme.of(context).colorScheme.onInverseSurface,
            ),
            child: _YearDayMark(
              expanded: expanded,
              day: day,
              count: value,
              today: isToday,
              denseDayInk: denseDayInk,
            ),
          ),
        ),
      ),
    );
  }
}
