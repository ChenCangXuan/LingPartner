/// 顶栏几何令牌（契约 08 §8.17.3；验收 S21）。
///
/// ## 为什么需要这个文件
///
/// 用户 2026-11-08 当面指出：「顶部 APP bar 只允许左一个右一个两个按钮，
/// 居然对话页面跟其他页面那两个按钮的位置还在上下给我跳」。
///
/// 实测差值是 **6dp**：统一顶栏把 44dp 的圆形按钮居中在 56dp 里
/// （`(56 - 44) / 2 = 6`），而伙伴对话页自绘顶栏用
/// `Positioned(top: AppSpacing.none = 0)` 贴顶。
///
/// 根因不是「某页写错了」，是**这几个数从来没有进令牌**：
/// 直径 44 是 `AppTopBarButton` 的类内 `static const`，高度 56 是
/// `app_top_bar.dart` 里的裸字面量，6 是两者相减得到的**隐式值**——
/// 三个数各在不同地方，改任一个另外两个就错位，而门禁扫不到它们。
///
/// ## 归属
///
/// - [barHeight] 同时是底部导航栏高度（`AppBottomNavBar.barHeight`）——
///   **同值不同源**曾是另一处隐患：改顶栏高度不会改底栏，两处会漂移。
///   现在两处都从这里取。
/// - [buttonDiameter] 是圆形按钮直径，[buttonInset] 是它在顶栏内的
///   上下内距，两者必须满足 `buttonInset * 2 + buttonDiameter == barHeight`。
///   这个等式由 [AppTopBarGeometry.validate] 在调试期断言。
/// - [leftSlotWidth]、[titlePillHeight]、[titlePillPebble]、[titleGap] 与
///   [titlePillLineCount] 是 2026-12-11 裁定落地的标题药丸几何：药丸与
///   顶栏按钮同高、圆角取顶栏圆石比例、标题区两侧留最小间距、标题文字
///   按「一行 → 两行 → 省略号」自适应。
library;

import 'package:flutter/painting.dart';

import 'app_spacing.dart';

/// 顶栏（与底部导航栏）的几何常量。
abstract final class AppTopBarGeometry {
  /// 顶栏本体高度。底部导航栏复用同一个值。
  static const double barHeight = 56;

  /// 圆形按钮直径（左槽与右槽的固定宽度也用它）。
  static const double buttonDiameter = 44;

  /// 圆形按钮在顶栏内的上下内距。
  ///
  /// **对话页自绘顶栏也必须用它**：贴顶（0）会让按钮在切页时上跳 6dp。
  static const double buttonInset = (barHeight - buttonDiameter) / 2;

  /// 左右槽的水平内距。
  ///
  /// **等于页面边距**（`AppSpacing.pageMargin = 16`，2026-11-22 裁定）：
  /// 顶栏按钮外缘、页面内容左右边距、对话页气泡与输入胶囊左右边缘落在
  /// 同一条垂线上。改这一处，四处同时对齐。
  static const double horizontalPadding = AppSpacing.pageMargin;

  /// 左槽预留宽度（dp）。
  ///
  /// **恒占一个槽位宽**（= [buttonDiameter]）：左槽空置时也保留，各页标题
  /// 位置因此不随按钮数量漂移。右槽按 `AppTopBarRightSlot` 取 44 或 84.5，
  /// 两侧**不等宽**——契约 08 §8.17.3 从未写过等宽，把左槽镜像成右槽宽
  /// 会让「左一右二」的页面白空出 40.5dp 全落在左边（2026-12-11 裁定第三节）。
  static const double leftSlotWidth = buttonDiameter;

  /// 标题药丸高度（dp）。
  ///
  /// 与 [AppTopBarButton]、`TopBarDualActionCapsule` 同高：药丸是顶栏里的
  /// 一枚控件，不另立一套尺寸。高度**固定、不随标题行数变化**，切会话时
  /// 只换文字量，顶栏不跳。
  static const double titlePillHeight = buttonDiameter;

  /// 单行和双行标题都与顶栏按钮等高，两端为半圆。
  static const double titlePillPebble = titlePillHeight / 2;

  /// 标题区与左右槽之间的最小间距（dp）。
  ///
  /// 两侧各一，不得零间距贴着右槽（契约 08 §8.17.3）。标题区宽 =
  /// 顶栏内容宽 − 左槽 − 右槽 − 两侧间距。
  static const double titleGap = AppSpacing.sm;

  /// 右槽预留宽度（dp）。
  ///
  /// **闭集，不是自由数值**：顶栏容积契约只有「单槽」与「双槽胶囊」两种形态
  /// （§8.17.3），右槽宽度因此也只有两个合法值。允许调用方传任意 double
  /// 等于允许第三、第四种形态，那正是这条契约要挡的东西。
  ///
  /// 单槽 = 一个槽位宽。左槽另按 [leftSlotWidth] 取宽，两侧不要求等宽。
  static const double rightSlotSingle = buttonDiameter;

  /// 双槽胶囊形态。84.5 是 `TopBarDualActionCapsule` 的真实几何
  /// （42 + 0.5 + 42），与 `PartnerChatMetrics.topBarRightCapsuleWidth`（85）
  /// 相差 0.5dp 是有意的：令牌是「预留宽度」，比实宽略宽只多出单侧 0.25dp
  /// 余量，反过来会把标题顶到胶囊上。
  static const double actionSlot = buttonDiameter - AppSpacing.half;
  static const double rightSlotDual = actionSlot * 2 + AppSpacing.dividerWidth;

  /// 几何自洽断言（调试期调用，release 期为空操作）。
  ///
  /// 返回问题描述列表，空表示通过。不抛异常是为了让它能在测试里
  /// 直接断言返回值，而不是靠 try/catch。
  static List<String> validate() {
    final List<String> problems = <String>[];
    if (barHeight <= 0) problems.add('barHeight_not_positive');
    if (buttonDiameter <= 0) problems.add('buttonDiameter_not_positive');
    if (buttonInset < 0) {
      problems.add('button_taller_than_bar:$buttonDiameter>$barHeight');
    }
    final double sum = buttonInset * 2 + buttonDiameter;
    if ((sum - barHeight).abs() > 0.001) {
      problems.add('inset_does_not_center_button:sum=$sum,bar=$barHeight');
    }
    if (leftSlotWidth <= 0) problems.add('leftSlotWidth_not_positive');
    if (titlePillHeight <= 0) problems.add('titlePillHeight_not_positive');
    if (titlePillHeight > barHeight) {
      problems.add('titlePill_taller_than_bar');
    }
    if (titleGap < 0) problems.add('titleGap_negative');
    return problems;
  }
}

/// 标题药丸文字行数的测量缓存。
///
/// 键 = 文本 + 字号（含字重/行高/字距）+ 可用宽 + 文本缩放。命中即返回，
/// 不每帧重量一遍 `TextPainter`。上限 [_titlePillLineCountCacheLimit] 条，
/// 超出直接清空——这是「测量结果」而不是「业务状态」，清了只是下一帧重量。
final Map<String, int> _titlePillLineCountCache = <String, int>{};
const int _titlePillLineCountCacheLimit = 64;

/// 标题药丸该用几行：单行放得下返回 1，否则返回 2。
///
/// 规则来自契约 08 §8.17.3（2026-12-11 裁定第二节）：
///
/// 1. 先按 [maxWidth] 以 `maxLines: 1` 量一次，未超宽 → 一行；
/// 2. 超宽则用两行——两行仍放不下时由调用点的 `TextOverflow.ellipsis`
///    在第二行尾部收尾，所以这里只区分 1 与 2，不返回 3 及以上；
/// 3. 宽度非正或文本为空时按一行处理（空标题不该撑成两行）。
///
/// 放在令牌文件里而不是组件里，是为了让纯函数能被单测直接覆盖：
/// 行数错了会让标题要么白占一行、要么该折的地方不折。
int titlePillLineCount(
  String text,
  TextStyle style,
  double maxWidth, {
  TextScaler textScaler = TextScaler.noScaling,
}) {
  if (text.isEmpty || maxWidth <= 0) {
    return 1;
  }
  final String key = <String>[
    text,
    style.fontSize?.toString() ?? '',
    style.fontWeight?.value.toString() ?? '',
    style.height?.toString() ?? '',
    style.letterSpacing?.toString() ?? '',
    maxWidth.toStringAsFixed(2),
    textScaler.toString(),
  ].join('|');
  final int? cached = _titlePillLineCountCache[key];
  if (cached != null) {
    return cached;
  }
  final int lines = _measureTitlePillLines(text, style, maxWidth, textScaler);
  if (_titlePillLineCountCache.length >= _titlePillLineCountCacheLimit) {
    _titlePillLineCountCache.clear();
  }
  _titlePillLineCountCache[key] = lines;
  return lines;
}

int _measureTitlePillLines(
  String text,
  TextStyle style,
  double maxWidth,
  TextScaler textScaler,
) {
  final TextPainter single = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: 1,
    textDirection: TextDirection.ltr,
    textAlign: TextAlign.left,
    textScaler: textScaler,
  )..layout(maxWidth: maxWidth);
  final bool singleOverflowed = single.didExceedMaxLines;
  single.dispose();
  if (!singleOverflowed) {
    return 1;
  }
  // 两行量一次只是为了让「两行也放不下」这条分支在调试时可见；
  // 返回值都是 2，省略号由 Text 自己收尾。
  final TextPainter double2 = TextPainter(
    text: TextSpan(text: text, style: style),
    maxLines: 2,
    textDirection: TextDirection.ltr,
    textAlign: TextAlign.left,
    textScaler: textScaler,
  )..layout(maxWidth: maxWidth);
  double2.dispose();
  return 2;
}
