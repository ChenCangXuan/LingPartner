import 'package:flutter/material.dart';

import '../extensions/context_extension.dart';
import 'partner_colors.dart';
import 'partner_token_colors.dart';

class SemanticColors {
  SemanticColors._();

  // ============================================================
  // 状态色（主题装配用，无 BuildContext）
  // ============================================================
  //
  // `PartnerThemeData` 在 `ThemeData` 工厂里没有 BuildContext，而 `*Of(context)`
  // 系列需要它。这里提供按令牌取值的版本，让主题装配不再直引
  // `PartnerColors.*` 常量（那是旧代令牌泄漏到 ColorScheme 的唯一通道）。
  //
  // 2026-12-06 起状态色进调色板：取值全部来自 `PartnerTokenColors`，各套预设
  // 可按自己的配色体系设定；同一状态只允许一个实色、一个前景、一个淡染
  // （此前危险色在深色下同时存在 0xFFFCA5A5 与 0xFFD4A0A0 两个取值）。

  static Color errorFor(PartnerTokenColors tokens) => tokens.statusError;

  static Color onErrorFor(PartnerTokenColors tokens) => tokens.statusErrorFg;

  static Color successFor(PartnerTokenColors tokens) => tokens.statusSuccess;

  static Color onSuccessFor(PartnerTokenColors tokens) => tokens.statusSuccessFg;

  static Color infoFor(PartnerTokenColors tokens) => tokens.statusInfo;

  // ============================================================
  // 模块分类色（现存模块：task / note / knowledge / file_library / tag）
  // ============================================================
  //
  // R2–R6 已把 finance / bill / food / price / review / other 六个模块全部退场
  // （`ModuleName.all` 现为 `[task, note, knowledge, file_library, tag]`）。
  // 原实现留了 22 个 case 分支指向这些模块，是「退役了但分支还在」的典型残留：
  // 新增模块时会被误导去照着加 case。收敛为现存模块 + default 兜底；
  // 未知 module（含已退场的旧名）一律走中性档。

  static Color moduleBackground(String module, bool isDark) {
    switch (module) {
      case 'task':
        return isDark ? PartnerColors.primaryDark : PartnerColors.primary300;
      case 'note':
        return isDark ? PartnerColors.infoDark : PartnerColors.info;
      case 'knowledge':
        return isDark ? PartnerColors.infoDark : PartnerColors.info;
      case 'file_library':
        return isDark ? PartnerColors.successDark : PartnerColors.success;
      case 'tag':
        return isDark ? PartnerColors.defaultTagColorDark : PartnerColors.defaultTagColor;
      default:
        return isDark ? PartnerColors.gray600 : PartnerColors.gray400;
    }
  }

  static Color moduleForegroundFromColor(
    Color backgroundColor, {
    bool isDark = false,
  }) {
    if (isDark) return const Color(0xFF1a1a2e);
    final luminance = backgroundColor.computeLuminance();
    return luminance > 0.5 ? const Color(0xFF09090b) : const Color(0xFFfafafa);
  }

  // ============================================================
  // 边框色方法
  // ============================================================

  static Color borderSubtle(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return isDark
        ? const Color(0xFFFFFFFF).withValues(alpha: 0.10)
        : const Color(0xFF000000).withValues(alpha: 0.08);
  }

  static Color borderInteractive(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return isDark ? PartnerColors.outlineDark : PartnerColors.gray500;
  }

  /// 弱描边（按亮度）：`app_filter_sheet` 等无 token 扩展的独立面板用。
  /// 主题内组件一律走 `context.tokenColors.dividerSubtle`，本方法只是把
  /// 「按亮度二选一」这个模式从消费层收回到主题层。
  static Color outlineVariantFor(Brightness brightness) =>
      brightness == Brightness.dark
      ? PartnerColors.outlineVariantDark
      : PartnerColors.gray300;

  /// 无标签 / 未分类的中性色（按亮度）。任务色、历史记录色、图表兜底色共用。
  static Color defaultTagColorFor(Brightness brightness) =>
      brightness == Brightness.dark
      ? PartnerColors.defaultTagColorDark
      : PartnerColors.defaultTagColor;

  /// OKLCH 感知均匀分类色板（按亮度）。
  static List<Color> categoryPaletteFor(Brightness brightness) =>
      brightness == Brightness.dark
      ? PartnerColors.categoryPaletteDark
      : PartnerColors.categoryPalette;

  // ============================================================
  // 层级引导线（嵌套层级树的竖线 + 横肘线）
  // ============================================================

  /// 引导线可见度阶梯（按嵌套深度取，值为 [Color.withValues] 的 alpha）。
  ///
  /// 设计依据（像素级实测参考图，2026-09-26）：参考图竖线**各层同色**，
  /// 暗度恒为背景 −23 / 对比度约 9.7%，层级只由「缩进 + 竖线」表达。
  ///
  /// 实测教训：曾把阶梯做成"外层淡、内层实"（0.45→1.0），最外层实测暗度只有
  /// 14.7（参考图 23），外层线发虚、整体层级反而更糊——**可见度不足才是层级
  /// 不清的主因，不是"缺少深浅区分"**。故基准 α=0.72（gray400 落在纸色底上
  /// 正好得到 ≈23 的暗度，与参考图等实），深层仅 +4% 微增（最多 0.83），
  /// 保住统一可见度，不做大幅淡出。
  ///
  /// [depth] 从 1 起（第 1 层 = 最外层祖先线）。
  static const List<double> _guideOpacityLadder = [0.72, 0.76, 0.80, 0.83];

  /// 第 [depth] 层引导线的不透明度（超出阶梯取末档）。
  static double guideOpacityAt(int depth) {
    if (depth <= 0) return 0;
    final i = depth - 1;
    return i < _guideOpacityLadder.length
        ? _guideOpacityLadder[i]
        : _guideOpacityLadder.last;
  }

  /// 层级引导线本色基线：纸色主题里比背景略深的一档暖灰。
  ///
  /// 不用 `outlineVariant`（gray300）——实测参考图的线仅比背景深约 10%，
  /// 用 gray300 会明显偏重、把留白压死；这里取 gray400 再叠深度不透明度，
  /// 基准层落到与参考图同一量级。
  static Color _guideBase(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return isDark ? PartnerColors.gray600 : PartnerColors.gray400;
  }

  /// 层级引导线颜色（竖线用）。[depth] 从 1 起。
  ///
  /// **纯几何函数**：本方法不得接受任何任务状态入参；完成态不得改变返回值。
  /// 引导线是层级几何的视觉表达，与任务业务状态（完成/过期/选中等）完全解耦；
  /// 返回值只由「当前主题亮度 + [depth]」决定，同一 depth 多次调用结果恒等。
  static Color guideLine(BuildContext context, int depth) {
    assert(() {
      // 防回归断言：同一主题下同一 depth 的结果必须稳定（幂等、无状态泄漏）。
      final a = _guideBase(context)
          .withValues(alpha: guideOpacityAt(depth).clamp(0.0, 1.0));
      final b = _guideBase(context)
          .withValues(alpha: guideOpacityAt(depth).clamp(0.0, 1.0));
      return a == b;
    }());
    return _guideBase(
      context,
    ).withValues(alpha: guideOpacityAt(depth).clamp(0.0, 1.0));
  }

  // ============================================================
  // 选中态令牌
  // ============================================================

  /// 选中行/选中段的底色（primary 10%）。
  static Color selectionSurface(BuildContext context) =>
      Theme.of(context).colorScheme.primary.withValues(alpha: 0.10);

  /// 选中段描边。
  static Color selectionBorder(BuildContext context) =>
      Theme.of(context).colorScheme.primary;

  /// 多选模式下「未选中行」的弱边。
  static Color selectionBorderSoft(BuildContext context) =>
      Theme.of(context).colorScheme.primary.withValues(alpha: 0.30);

  // 旧名兼容层：三个旧调用名委托到上面的新令牌，语义逐一同名对应
  // （Active=selectionBorder、Inactive=selectionBorderSoft、
  // BackgroundActive=selectionSurface），不引入任何新值。
  static Color selectionBorderActive(BuildContext context) =>
      selectionBorder(context);

  static Color selectionBorderInactive(BuildContext context) =>
      selectionBorderSoft(context);

  static Color selectionBackgroundActive(BuildContext context) =>
      selectionSurface(context);

  // ============================================================
  // 静态色
  // ============================================================

  static const Color transparent = Colors.transparent;
  static const Color white = Colors.white;

  static Color categoryColor(int index, [bool isDark = false]) {
    final palette = isDark
        ? PartnerColors.categoryPaletteDark
        : PartnerColors.categoryPalette;
    return palette[index % palette.length];
  }

  /// 基于字符串 key 生成稳定的色板下标，用于自定义板块等无预设语义的场景。
  /// 同一 key 跨会话稳定，浅色/暗色取到同一色相。
  static Color categoryColorForKey(String key, [bool isDark = false]) {
    var h = 0;
    for (final c in key.codeUnits) {
      h = (h * 31 + c) & 0x7FFFFFFF;
    }
    return categoryColor(h, isDark);
  }

  // ============================================================
  // 图表色板 (支持暗色模式)
  // ============================================================

  static Color chartColor(int index, [bool isDark = false]) {
    final palette = isDark
        ? PartnerColors.chartPaletteDark
        : PartnerColors.chartPalette;
    return palette[index % palette.length];
  }

  static Color topNColor(int index, [bool isDark = false]) {
    final palette = isDark
        ? PartnerColors.topNPaletteDark
        : PartnerColors.topNPalette;
    return palette[index % palette.length];
  }

  // ============================================================
  // 状态色 (主题感知)
  // ============================================================
  //
  // 消费层一律用 `*Of(context)`；带 `bool isDark` 的旧签名已删除，
  // 取值统一走调色板槽位（实色 / 实色上的前景 / 淡染）。

  static Color statusSuccessOf(BuildContext context) =>
      context.tokenColors.statusSuccess;
  static Color statusSuccessFgOf(BuildContext context) =>
      context.tokenColors.statusSuccessFg;
  static Color statusSuccessTintOf(BuildContext context) =>
      context.tokenColors.statusSuccessTint;
  static Color statusWarningOf(BuildContext context) =>
      context.tokenColors.statusWarning;
  static Color statusWarningFgOf(BuildContext context) =>
      context.tokenColors.statusWarningFg;
  static Color statusWarningTintOf(BuildContext context) =>
      context.tokenColors.statusWarningTint;
  static Color statusErrorOf(BuildContext context) =>
      context.tokenColors.statusError;
  static Color statusErrorFgOf(BuildContext context) =>
      context.tokenColors.statusErrorFg;
  static Color statusErrorTintOf(BuildContext context) =>
      context.tokenColors.statusErrorTint;
  static Color statusInfoOf(BuildContext context) =>
      context.tokenColors.statusInfo;
  static Color statusInfoFgOf(BuildContext context) =>
      context.tokenColors.statusInfoFg;
  static Color statusInfoTintOf(BuildContext context) =>
      context.tokenColors.statusInfoTint;

  /// 「待前置」属性色（D5）：中性灰，去红去数字；与「有风险/等外部」（warning）、
  /// 「已超期」（error，唯一红）构成语义三级。
  static Color statusBlocked(bool isDark) =>
      isDark ? PartnerColors.gray500 : PartnerColors.gray600;

  // ============================================================
  // 导入状态色
  // ============================================================

  static Color importSuccess(bool isDark) =>
      isDark ? PartnerColors.successDark : PartnerColors.success;
  static Color importSkipped(bool isDark) =>
      isDark ? PartnerColors.warningDark : PartnerColors.warning;
  static Color importFailed(bool isDark) =>
      isDark ? PartnerColors.errorDark : PartnerColors.error;

  // ============================================================
  // 高对比度背景前景色
  // ============================================================

  static Color onHighContrastBackground(bool isDark) {
    return isDark ? const Color(0xFFfafafa) : const Color(0xFF09090b);
  }

  // ============================================================
  // 上下文感知语义色 (消除 isDark 三元表达式)
  // ============================================================

  static Color warningOf(BuildContext context) =>
      context.tokenColors.statusWarning;

  static Color errorOf(BuildContext context) =>
      context.tokenColors.statusError;

  static Color successOf(BuildContext context) =>
      context.tokenColors.statusSuccess;

  static Color infoOf(BuildContext context) => context.tokenColors.statusInfo;

  static Color primaryOf(BuildContext context) {
    return context.tokenColors.primaryText;
  }

  static Color textTertiaryOf(BuildContext context) {
    return PartnerColors.textTertiaryOf(context);
  }

  static Color textSecondaryOf(BuildContext context) {
    return PartnerColors.textSecondaryOf(context);
  }

  static Color textPrimaryOf(BuildContext context) {
    return PartnerColors.textPrimaryOf(context);
  }
}
