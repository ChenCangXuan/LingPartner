import 'package:flutter/material.dart';

import 'partner_colors.dart';
import 'partner_token_colors.dart';

/// Partner 排印系统。
///
/// 正文与控件采用 `Google Sans`（西文/数字，400/500/600/700 静态子集）搭配
/// `Noto Sans SC`（中文思源黑体全字重可变子集）；仅代码块、终端输出、
/// 日志、文件名与闹钟大号时间使用 Antigravity 同源的 `Google Sans Code`。
class PartnerTypography {
  PartnerTypography._();

  // ============================================================
  // 字体族
  // ============================================================

  /// 西文与数字主字族（Google Sans 静态多字重子集）。
  static const String fontFamilySans = 'Google Sans';

  /// 中文主字族（思源黑体 Noto Sans SC 可变字重子集）。
  static const String fontFamilySansCJK = 'Noto Sans SC';

  /// 等宽代码字族（Antigravity 同源 Google Sans Code，仅用于代码块、终端、日志、路径与闹钟时间）。
  static const String fontFamilyMono = 'Google Sans Code';

  /// 随包的静态展示字体，范围限日期索引和重点阅读标题。
  static const String fontFamilyDay = 'Source Serif 4';
  static const String fontFamilyReading = 'Source Han Serif CN';

  /// 全局默认无衬线中文回退链（优先走随包思源黑体，保证跨机型 100% 观感一致）。
  static const List<String> fontFamilySansFallback = <String>[
    fontFamilySansCJK,
    'Noto Sans CJK SC',
    'MiSans',
    'HarmonyOS Sans SC',
    'PingFang SC',
    'Roboto',
    'sans-serif',
  ];

  /// 兼容别名：指向全站统一的无衬线中文回退链。
  static const List<String> fontFamilyFallback = fontFamilySansFallback;

  /// 等宽代码场景的中文回退链（拉丁/数字/符号走 Google Sans Code，汉字落到统一垂直度量的思源黑体）。
  static const List<String> fontFamilyFallbackMono = <String>[
    fontFamilySansCJK,
    'Noto Sans Mono CJK SC',
    'MiSans',
    'HarmonyOS Sans SC',
    'Noto Sans CJK SC',
    'PingFang SC',
    'Roboto',
    'sans-serif',
  ];

  // ============================================================
  // Type Scale (字号 px)
  // ============================================================

  static const double display = 32;
  static const double h1 = 28;
  static const double h2 = 24;
  static const double h3 = 20;
  static const double titleLarge = 18;
  static const double titleMedium = 16;
  static const double bodyLarge = 16;
  static const double bodyMedium = 14;
  static const double bodySmall = 13;
  static const double caption = 12;
  static const double label = 11;
  static const double button = 15;
  static const double micro = 9;
  static const double tiny = 10;
  static const double metricValueSize = 22;

  // ============================================================
  // UI 语义字号别名
  // ============================================================

  /// 正文 / 标题 / 按钮 / 列表 / 树行。
  static const double uiBase = 14;

  /// 时间戳 / 次级元信息 / 徽标。
  static const double uiSmall = 12;

  /// 空态问候 / 次级标题。
  static const double uiLarge = 16;

  /// 空态主标题 / 页面主标题。
  static const double uiTitle = 20;

  /// 长文正文（行高 24.5，比 uiBase 的 21 更松，用于对话正文）。
  static const double uiLong = 14;

  /// 数字 / 代码 / 时间。
  static const double uiMono = 12;

  /// 长文行高：24.5 = 1.75 × 14。
  static const double uiLongLineHeight = 24.5;

  /// 标准行高：1.5 × 14 = 21。
  static const double uiBaseLineHeight = 21;

  /// 闹钟响铃界面专用时间字号（与原生 AlarmUiTokens.TEXT_TIME=56f 对齐）。
  static const double alarmTime = 56;

  /// 闹钟时间完整 TextStyle。
  static const TextStyle alarmTimeStyle = TextStyle(
    fontFamily: fontFamilyMono,
    fontFamilyFallback: fontFamilyFallbackMono,
    fontWeight: FontWeight.w400,
    fontSize: alarmTime,
    height: 1.1,
    letterSpacing: -1,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  /// 等宽齐线日号。紧凑日期列减小字号，不改变数字字形。
  static const TextStyle dayNumber = TextStyle(
    fontFamily: fontFamilyDay,
    fontFamilyFallback: [fontFamilySans, ...fontFamilySansFallback],
    fontWeight: FontWeight.w700,
    fontSize: h2,
    height: 1.1,
    leadingDistribution: TextLeadingDistribution.even,
    letterSpacing: 0,
    fontFeatures: [FontFeature.tabularFigures(), FontFeature.liningFigures()],
  );

  /// 阅读标题。列表的封面标题用默认字号，整篇阅读可使用 h1。
  static const TextStyle readingTitle = TextStyle(
    fontFamily: fontFamilyReading,
    fontFamilyFallback: [fontFamilySans, ...fontFamilySansFallback],
    fontWeight: FontWeight.w600,
    fontSize: h3,
    height: 1.36,
    leadingDistribution: TextLeadingDistribution.even,
    letterSpacing: 0,
  );

  /// 指标大数字（Google Sans 粗体 + 等宽数字对齐）。
  static const TextStyle metricDigit = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w700,
    fontSize: 28,
    height: 1.2,
    letterSpacing: -0.5,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle metricLabel = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w400,
    fontSize: caption,
    height: 1.3,
    letterSpacing: 0.2,
  );

  /// 紧凑胶囊与徽标（现代全黑体 + 等宽数字对齐 + 均分上下行距）。
  static const TextStyle pill = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w500,
    fontVariations: [FontVariation('wght', 500)],
    fontSize: 10.5,
    height: 1.2,
    leadingDistribution: TextLeadingDistribution.even,
    letterSpacing: 0.15,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  static const TextStyle fieldValue = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w400,
    fontSize: bodySmall,
    height: 1.4,
    letterSpacing: 0.1,
  );

  static const TextStyle sectionTitle = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w600,
    fontVariations: [FontVariation('wght', 600)],
    fontSize: 15,
    height: 1.4,
    letterSpacing: 0,
  );

  static const TextStyle tabLabelSelected = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w600,
    fontVariations: [FontVariation('wght', 600)],
    fontSize: bodyMedium,
    height: 1.43,
    letterSpacing: 0.1,
  );

  static const TextStyle tabLabelUnselected = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w400,
    fontSize: bodyMedium,
    height: 1.43,
    letterSpacing: 0.1,
  );

  static const TextStyle segmentLabelSelected = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w600,
    fontVariations: [FontVariation('wght', 600)],
    fontSize: bodySmall,
    height: 1.4,
    letterSpacing: 0.1,
  );

  static const TextStyle segmentLabelUnselected = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w500,
    fontVariations: [FontVariation('wght', 500)],
    fontSize: bodySmall,
    height: 1.4,
    letterSpacing: 0.1,
  );

  static const TextStyle navLabelSelected = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w600,
    fontVariations: [FontVariation('wght', 600)],
    fontSize: bodySmall,
    height: 1.38,
    letterSpacing: 0.1,
  );

  static const TextStyle navLabelUnselected = TextStyle(
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontWeight: FontWeight.w500,
    fontVariations: [FontVariation('wght', 500)],
    fontSize: bodySmall,
    height: 1.38,
    letterSpacing: 0.1,
  );

  // ============================================================
  // 文字缩放
  // ============================================================

  static double clampedTextScale(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(1.0);
    return scale.clamp(0.85, 1.3);
  }

  static TextScaler effectiveTextScaler(BuildContext context) {
    return TextScaler.linear(clampedTextScale(context));
  }

  // ============================================================
  // 工厂方法
  // ============================================================

  /// 构建浅色文字主题（文字色走令牌槽位，保证换肤生效）。
  static TextTheme buildLightTextTheme([PartnerTokenColors? tokens]) {
    return _buildTextTheme(
      textPrimary: tokens?.textPrimary ?? PartnerColors.textPrimary,
      textSecondary: tokens?.textSecondary ?? PartnerColors.textSecondary,
      textTertiary: tokens?.textTertiary ?? PartnerColors.textTertiary,
    );
  }

  /// 构建深色文字主题（走令牌槽位）。
  static TextTheme buildDarkTextTheme([PartnerTokenColors? tokens]) {
    return _buildTextTheme(
      textPrimary: tokens?.textPrimary ?? PartnerColors.textPrimaryDark,
      textSecondary: tokens?.textSecondary ?? PartnerColors.textSecondaryDark,
      textTertiary: tokens?.textTertiary ?? PartnerColors.textTertiaryDark,
    );
  }

  /// 等宽对齐数字/标识样式，用于代码、文件名、子代理 ID、版本号与精确指标。
  static TextStyle monoLabel(Color color) => TextStyle(
    fontSize: caption,
    fontWeight: FontWeight.w400,
    height: 1.33,
    fontFamily: fontFamilyMono,
    fontFamilyFallback: fontFamilyFallbackMono,
    fontFeatures: const [FontFeature.tabularFigures()],
    color: color,
  );

  /// 通用等宽对齐数字样式（普通界面时间戳/计数器统一走 Google Sans + tabularFigures，不混入第三套字体）。
  static TextStyle monoNum(
    Color color, {
    double size = label,
    FontWeight weight = FontWeight.w500,
  }) => TextStyle(
    fontSize: size,
    fontWeight: weight,
    fontVariations: <FontVariation>[FontVariation('wght', weight.value.toDouble())],
    height: 1.3,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    fontFeatures: const [FontFeature.tabularFigures()],
    color: color,
  );

  /// 卡片主标题现代黑体半粗样式。
  static TextStyle cardTitle(
    PartnerTokenColors tokens, {
    double size = bodyMedium,
    FontWeight weight = FontWeight.w600,
    Color? color,
  }) => TextStyle(
    fontSize: size,
    fontWeight: weight,
    fontVariations: [FontVariation('wght', weight.value.toDouble())],
    height: 1.4,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    color: color ?? tokens.textPrimary,
  );

  /// 页面分节标题现代黑体半粗样式。
  static TextStyle sectionTitleOf(
    PartnerTokenColors tokens, {
    double size = 15,
    Color? color,
  }) => TextStyle(
    fontSize: size,
    fontWeight: FontWeight.w600,
    fontVariations: const [FontVariation('wght', 600)],
    height: 1.4,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    color: color ?? tokens.textPrimary,
  );

  /// 空态主标题（整页空态）：uiTitle 20 / 行高 28 / w600。
  static TextStyle emptyTitle(Color color) => TextStyle(
    fontSize: uiTitle,
    fontWeight: FontWeight.w600,
    height: 1.4,
    letterSpacing: 0.1,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    color: color,
  );

  /// 空态区块标题（区块内空态与行内空态）：uiBase 14 / w600。
  static TextStyle emptyTitleSection(Color color) => TextStyle(
    fontSize: uiBase,
    fontWeight: FontWeight.w600,
    height: 1.5,
    letterSpacing: 0.1,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    color: color,
  );

  /// 空态行内标题（行内空态）：uiBase 14 / w500。
  static TextStyle emptyTitleInline(Color color) => TextStyle(
    fontSize: uiBase,
    fontWeight: FontWeight.w500,
    height: 1.5,
    letterSpacing: 0.1,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    color: color,
  );

  /// 空态说明文字：uiBase 14 / 行高 21。
  static TextStyle emptyDescription(Color color) => TextStyle(
    fontSize: uiBase,
    fontWeight: FontWeight.w400,
    height: 1.5,
    letterSpacing: 0.1,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
    color: color,
  );

  // ============================================================
  // 对话正文 / 输入样式
  // ============================================================

  /// 对话正文（气泡内长段落）。
  static TextStyle chatBodyStyle(Color color) => TextStyle(
    fontSize: 15.5,
    height: 1.52,
    letterSpacing: 0.1,
    fontWeight: FontWeight.w400,
    color: color,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
  );

  /// 输入框文字（单行/多行输入胶囊内）。
  static TextStyle chatInputStyle(Color color) => TextStyle(
    fontSize: 15.0,
    height: 1.4,
    color: color,
    fontFamily: fontFamilySans,
    fontFamilyFallback: fontFamilySansFallback,
  );

  /// 对话正文，色值取令牌 `bubbleTextPrimary`（气泡高对比正文主色）。
  static TextStyle chatBody(PartnerTokenColors tokens) =>
      chatBodyStyle(tokens.bubbleTextPrimary);

  /// 输入框文字，色值取令牌 `bubbleTextPrimary`。
  static TextStyle chatInput(PartnerTokenColors tokens) =>
      chatInputStyle(tokens.bubbleTextPrimary);

  // ============================================================
  // 内部构建
  // ============================================================

  static TextTheme _buildTextTheme({
    required Color textPrimary,
    required Color textSecondary,
    required Color textTertiary,
  }) {
    return TextTheme(
      // --- Display ---
      displayLarge: TextStyle(
        fontSize: display,
        fontWeight: FontWeight.w700,
        height: 1.2,
        letterSpacing: -0.5,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      displayMedium: TextStyle(
        fontSize: h1,
        fontWeight: FontWeight.w700,
        height: 1.25,
        letterSpacing: -0.3,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      displaySmall: TextStyle(
        fontSize: h2,
        fontWeight: FontWeight.w600,
        height: 1.3,
        letterSpacing: -0.2,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      // --- Headline ---
      headlineLarge: TextStyle(
        fontSize: h2,
        fontWeight: FontWeight.w700,
        height: 1.3,
        letterSpacing: -0.2,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      headlineMedium: TextStyle(
        fontSize: h3,
        fontWeight: FontWeight.w600,
        height: 1.35,
        letterSpacing: -0.1,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      headlineSmall: TextStyle(
        fontSize: titleLarge,
        fontWeight: FontWeight.w600,
        height: 1.4,
        letterSpacing: 0,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      // --- Title ---
      titleLarge: TextStyle(
        fontSize: titleLarge,
        fontWeight: FontWeight.w600,
        height: 1.4,
        letterSpacing: 0,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      titleMedium: TextStyle(
        fontSize: titleMedium,
        fontWeight: FontWeight.w600,
        height: 1.5,
        letterSpacing: 0.1,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      titleSmall: TextStyle(
        fontSize: bodyMedium,
        fontWeight: FontWeight.w600,
        height: 1.43,
        letterSpacing: 0.1,
        color: textSecondary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      // --- Body ---
      bodyLarge: TextStyle(
        fontSize: bodyLarge,
        fontWeight: FontWeight.w400,
        height: 1.5,
        letterSpacing: 0.1,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      bodyMedium: TextStyle(
        fontSize: bodyMedium,
        fontWeight: FontWeight.w400,
        height: 1.5,
        letterSpacing: 0.1,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      bodySmall: TextStyle(
        fontSize: bodySmall,
        fontWeight: FontWeight.w400,
        height: 1.45,
        letterSpacing: 0.1,
        color: textSecondary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      // --- Label ---
      labelLarge: TextStyle(
        fontSize: button,
        fontWeight: FontWeight.w600,
        fontVariations: const [FontVariation('wght', 600)],
        height: 1.43,
        letterSpacing: 0.1,
        color: textPrimary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      labelMedium: TextStyle(
        fontSize: caption,
        fontWeight: FontWeight.w500,
        fontVariations: const [FontVariation('wght', 500)],
        height: 1.38,
        letterSpacing: 0.2,
        color: textSecondary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
      labelSmall: TextStyle(
        fontSize: label,
        fontWeight: FontWeight.w600,
        fontVariations: const [FontVariation('wght', 600)],
        height: 1.45,
        letterSpacing: 0.25,
        color: textTertiary,
        fontFamily: fontFamilySans,
        fontFamilyFallback: fontFamilySansFallback,
      ),
    );
  }
}
