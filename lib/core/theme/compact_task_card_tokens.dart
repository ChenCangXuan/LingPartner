class TaskCardTokens {
  TaskCardTokens._();

  static const double paddingH = 12.0;
  static const double paddingV = 8.0;
  static const double checkboxSize = 14.0;
  static const double titleCheckboxGap = 8.0;
  static const double titlePillGap = 4.0;

  static const double titleFontSize = 13.0;
  static const double titleLineHeight = 1.25;

  static const double pillFontSize = 9.0;
  static const double pillPaddingH = 4.0;
  static const double pillPaddingV = 0.5;
  static const double pillSpacing = 3.0;
  static const double pillRunSpacing = 1.0;
}

class CompactTaskCardTokens {
  CompactTaskCardTokens._();

  static const double paddingH = 10.0;
  static const double paddingV = 6.0;
  static const double checkboxSize = 12.0;
  static const double titleCheckboxGap = 6.0;
  static const double titlePillGap = 3.0;

  static const double titleFontSize = 12.0;
  static const double titleLineHeight = 1.2;

  static const double pillFontSize = 8.0;
  static const double pillPaddingH = 3.0;
  static const double pillPaddingV = 0.0;
  static const double pillSpacing = 2.0;
  static const double pillRunSpacing = 0.5;
}

class CardTokens {
  final double paddingH;
  final double paddingV;
  final double checkboxSize;
  final double titleCheckboxGap;
  final double titlePillGap;
  final double titleFontSize;
  final double titleLineHeight;
  final double pillFontSize;
  final double pillPaddingH;
  final double pillPaddingV;
  final double pillSpacing;
  final double pillRunSpacing;

  const CardTokens({
    required this.paddingH,
    required this.paddingV,
    required this.checkboxSize,
    required this.titleCheckboxGap,
    required this.titlePillGap,
    required this.titleFontSize,
    required this.titleLineHeight,
    required this.pillFontSize,
    required this.pillPaddingH,
    required this.pillPaddingV,
    required this.pillSpacing,
    required this.pillRunSpacing,
  });

  static CardTokens resolve(bool compact) => compact
      ? const CardTokens(
          paddingH: CompactTaskCardTokens.paddingH,
          paddingV: CompactTaskCardTokens.paddingV,
          checkboxSize: CompactTaskCardTokens.checkboxSize,
          titleCheckboxGap: CompactTaskCardTokens.titleCheckboxGap,
          titlePillGap: CompactTaskCardTokens.titlePillGap,
          titleFontSize: CompactTaskCardTokens.titleFontSize,
          titleLineHeight: CompactTaskCardTokens.titleLineHeight,
          pillFontSize: CompactTaskCardTokens.pillFontSize,
          pillPaddingH: CompactTaskCardTokens.pillPaddingH,
          pillPaddingV: CompactTaskCardTokens.pillPaddingV,
          pillSpacing: CompactTaskCardTokens.pillSpacing,
          pillRunSpacing: CompactTaskCardTokens.pillRunSpacing,
        )
      : const CardTokens(
          paddingH: TaskCardTokens.paddingH,
          paddingV: TaskCardTokens.paddingV,
          checkboxSize: TaskCardTokens.checkboxSize,
          titleCheckboxGap: TaskCardTokens.titleCheckboxGap,
          titlePillGap: TaskCardTokens.titlePillGap,
          titleFontSize: TaskCardTokens.titleFontSize,
          titleLineHeight: TaskCardTokens.titleLineHeight,
          pillFontSize: TaskCardTokens.pillFontSize,
          pillPaddingH: TaskCardTokens.pillPaddingH,
          pillPaddingV: TaskCardTokens.pillPaddingV,
          pillSpacing: TaskCardTokens.pillSpacing,
          pillRunSpacing: TaskCardTokens.pillRunSpacing,
        );
}
