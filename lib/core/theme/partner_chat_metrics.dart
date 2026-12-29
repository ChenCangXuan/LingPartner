import 'package:flutter/painting.dart' show BorderRadius, Radius;

import 'app_radius.dart';
import 'app_spacing.dart';
import 'app_top_bar_geometry.dart';

/// 批 UI-W2：完整对话页、聊天正文与行内表情的几何真源。
///
/// 为什么要有这个文件：`scripts/check_design_tokens.py` 禁止在 `lib/` 新增
/// 尺寸 / 圆角 / 内距字面量（基线只减不增），而 `lib/core/theme/` 是它排除的
/// 令牌层，天然是数字的收容所。本批所有新几何数字必须写在这里，页面与
/// `chat_rich_text.dart` 一律引用常量，不得自带字面量。
///
/// 对应施工真源：`docs/reports/2026-11-22-全应用UI与交互系统性重构方案.md`
/// §3.1（六层骨架）、§3.2（席位）、§3.3（气泡）、§3.4（正文与行内表情）、
/// §3.5（输入胶囊）；裁定见 `docs/decisions/2026-11-22-行内表情尺寸归并与W2落地.md`。
abstract final class PartnerChatMetrics {
  // ----------------------------------------------------------
  // 行内表情（§3.4 + 裁定：22dp 归一，专用常量，不复用 AppIconSize）
  // ----------------------------------------------------------

  /// 行内表情直径（dp）。取 22 的理由：正文 `chatBody` 15.5sp × 1.52 ≈ 23.5dp
  /// 行高，22dp 恰好坐在行内、不撑开行距。
  static const double inlineEmojiSize = 22;

  // ----------------------------------------------------------
  // 页面栅格与浮层净空（§3.1）
  // ----------------------------------------------------------

  /// 页面左右外边距，与 `AppSpacing.pageMargin` 同值（显式声明便于判读对齐）。
  static const double pageMargin = AppSpacing.pageMargin;

  /// 顶部浮钮距状态栏下沿的距离（蓝图 `top: 6`）。
  static const double topChromeInset = 6;

  /// 顶部净空呼吸（列表初始滚动顶部时，首条气泡起点让出单行名牌下沿）。
  static const double topChromeBreath = AppSpacing.section + AppSpacing.sm;

  /// 顶部渐隐托底在顶栏高之外额外向下延伸的高度（覆盖默认席位 + 双行状态名牌 + 24dp 恢复区）。
  static const double chromeFadeExtra = 88;

  /// 顶部渐隐在席位名牌下沿之后完成 `0.15 -> 1.0` 正文平滑恢复的纵向跨度（dp）。
  static const double chromeFadeTopRecovery = 24;

  /// 单行名牌胶囊参考高度（字号 14.5sp + 上下 6dp 内距）。
  static const double seatSingleLinePillHeight = 32;

  /// 双行状态名牌胶囊参考高度（名字行 + 间距 + 状态副行，含折行余量）。
  static const double seatDualLinePillHeight = 56;

  /// 顶栏右侧双动作胶囊总宽（42×2 + 1dp 分隔线）。
  static const double topBarRightCapsuleWidth = 85;

  /// 居中名牌与左右顶栏操作件之间的安全水平留白。
  static const double seatPillSideGap = AppSpacing.sm;

  /// 窄屏下名牌文本最小保护宽度。
  static const double seatPillMinTextWidth = 72;

  /// 名牌宽度上限（宽屏/平板不拉成通栏）。
  static const double seatPillMaxWidth = 216;

  /// 按当前屏宽与右侧胶囊占宽动态计算居中状态名牌的文本最大宽度，避免撞到右侧双动作胶囊。
  static double seatPillMaxWidthFor(
    double screenWidth, {
    double rightChromeWidth = topBarRightCapsuleWidth,
  }) {
    final double sideOccupied =
        AppTopBarGeometry.horizontalPadding +
        rightChromeWidth +
        seatPillSideGap;
    final double maxOuter = screenWidth - sideOccupied * 2;
    final double maxText = maxOuter - seatNamePadH * 2;
    if (maxText >= seatPillMaxWidth) return seatPillMaxWidth;
    if (maxText <= seatPillMinTextWidth) return seatPillMinTextWidth;
    return maxText;
  }

  /// 按当前席位尺寸档位计算顶部渐隐总高：
  /// 保证被盖住的正文从顶端到双行状态名牌下沿全程保持淡出（透明度 <= 0.15），
  /// 离开名牌下沿后的 [chromeFadeTopRecovery] 区间再从 0.15 平滑恢复到 1.0。
  static double topScrimHeight(
    double statusBarTop, {
    required double seatDiameterDp,
    required double seatOverlapDp,
    bool hasStatusLine = true,
  }) {
    final double pillHeight = hasStatusLine
        ? seatDualLinePillHeight
        : seatSingleLinePillHeight;
    final double seatSpan =
        topChromeInset + seatDiameterDp - seatOverlapDp + pillHeight;
    final double target = statusBarTop + seatSpan + chromeFadeTopRecovery;
    final double base =
        statusBarTop + AppTopBarGeometry.barHeight + chromeFadeExtra;
    return target > base ? target : base;
  }

  /// 顶部渐隐托底的色标位置（批 UI-FIX2 F1）：
  /// `0.0 -> 0.85` 压到名牌下沿之前不露半截亮字，最后 `0.85 -> 1.0` 完成 `0.15 -> 1.0` 恢复。
  static const List<double> chromeFadeStops = <double>[0.0, 0.56, 0.85, 1.0];

  /// 底部渐隐专用 stop 档位（蓝图 §3.1 层 4；任务书 §2.1 / 裁定 §2.3）。
  ///
  /// 三段式：0 → [chromeFadeBottomHoldStop] 全不透明（把胶囊与回底钮压住，
  /// 胶囊周围不露列表内容），再在剩下的一小段里把 alpha 收到 0。
  /// 雾化必须贴身：只剩带顶这一小段过渡，正文不会被大面积罩灰。
  /// 与顶部拆开，顶部仍用 [chromeFadeStops]。
  static const List<double> chromeFadeStopsBottomUp = <double>[
    0.0,
    chromeFadeBottomHoldStop,
    1.0,
  ];

  /// 底部渐隐里「全不透明段」占整条渐隐带的比例。
  ///
  /// 由几何反推：带高 ≈ 胶囊全高 66 + 回底钮 48 + 上探量 40 = 154dp，
  /// 不透明段盖住胶囊与回底钮直到上探段下沿（154 - 40 = 114dp），
  /// 114 / 154 ≈ 0.74；剩下 0.26（≈40dp）整段都是淡出段。
  ///
  /// 雾化必须贴身：这一档决定「从胶囊上沿往上多少 dp 内把 alpha 收到 0」，
  /// 上探量之外的区域 alpha 恒为 0，正文不会被大面积罩灰。
  static const double chromeFadeBottomHoldStop = 0.74;

  /// 底部渐隐在「回底钮 + 胶囊」之上的上探量（任务书 §2.1 修订口径）：
  /// 取一到两行正文的实测行高。正文 `chatBody` 15.5sp × 1.52 ≈ 23.5dp，
  /// 两行 ≈ 47dp；取 `AppSpacing.section` = 40dp 落在 40–48dp 区间内。
  ///
  /// 不再用 `AppSpacing.section * 2`（80dp）：那样渐隐带上沿会抬到离屏底
  /// 270dp，同时雾化两三条气泡，正文看着像被罩成灰带。
  static const double chromeFadeBottomRise = AppSpacing.section;

  /// Alpha 通道列表上下缘贴边渐隐宽度（12–16dp 黄金区间取 14dp）。
  static const double edgeAlphaFadeDp = 14;

  /// 顶部渐隐托底四条色标的透明度（自顶向下到 0.85 保持正文可见度 <= 0.15，
  /// 然后在最后一个区间从 0.15 平滑恢复到 1.0）。
  static const List<double> chromeFadeAlphasTopDown = <double>[
    1.0,
    0.92,
    0.85,
    0.0,
  ];

  /// 底部渐隐托底的透明度，**按色标顺序自底向上**排列（index 0 = 渐隐带最底、
  /// 贴着输入胶囊，最后一个 = 渐隐带上沿、朝向正文）。
  ///
  /// 底部必须是不透明端（正文滚到胶囊背后被彻底压住、胶囊周围不露列表内容），
  /// 上沿必须是透明端（正文在渐隐带里平滑淡出，不能在上沿被一刀切成平灰带）。
  /// 历史实现把这两个端弄反了：上沿不透明、底部透明，于是正文在带上沿被整段
  /// 罩成灰带，正是用户报的「把一行正文罩成灰带」。
  ///
  /// 前两档同为 1.0 是刻意的：不透明段要盖住胶囊与回底钮（[chromeFadeBottomHoldStop]），
  /// 雾化只留在带顶那 ≈40dp，别把两三条气泡一起调暗。
  static const List<double> chromeFadeAlphasBottomUp = <double>[1.0, 1.0, 0.0];

  /// 输入区外沿内距：左 16 / 上 12 / 右 16 / 下 8（蓝图 §3.1 层 4）。
  static const double composerGapTop = AppSpacing.md;
  static const double composerGapBottom = AppSpacing.sm;

  /// 「回到底部」浮钮与输入胶囊之间的间距（蓝图 `bottom: composerTotalHeight + 10`）。
  static const double scrollToBottomGap = AppSpacing.s2_5;

  /// 顶部浮层净空：状态栏高 + 顶栏高 + 呼吸。
  static double topOverlayClearance(double statusBarTop) =>
      statusBarTop + AppTopBarGeometry.barHeight + topChromeBreath;

  // ----------------------------------------------------------
  // 席位（§3.2）
  // ----------------------------------------------------------

  /// 席位名牌胶囊圆角（沿用既有 34dp 造型）。
  static const double seatNameRadius = 34;

  /// 席位名牌内距：横向 14 / 纵向 6。
  static const double seatNamePadH = 14;
  static const double seatNamePadV = 6;

  /// 席位名字号 14.5sp（`w600`）。
  static const double seatNameFontSize = 14.5;

  /// 席位异常 / 思考态副行字号 11.5sp。
  static const double seatStatusFontSize = 11.5;

  // ----------------------------------------------------------
  // 气泡（§3.3）
  // ----------------------------------------------------------

  /// 气泡可用宽度 = 屏宽 - 左右外边距 × 2。
  static double bubbleAvailWidth(double screenWidth) =>
      screenWidth - pageMargin * 2;

  /// 我方气泡最大宽度 = min(可用宽度 × 0.82, 520)。
  ///
  /// 收窄只留给**我方**发言：短句右对齐时留白让「谁在说」一眼可分。
  /// 伙伴回复不走这条（见 [bubblePartnerWidthFactor]）。
  static const double bubbleWidthFactor = 0.82;

  /// 伙伴气泡的宽度系数：**吃满可用宽度**，只由 [pageMargin] 留呼吸。
  ///
  /// ## 为什么两侧不再共用 0.82
  ///
  /// 用户 2026-12-01 报：「伙伴回复的气泡做得太窄，为什么留那么大空隙，
  /// 手机横向宽度很宝贵」。实测 360dp 屏上可用宽 328dp，乘 0.82 只剩 269dp，
  /// 右侧白扔 75dp——伙伴回复是本页的**正文**，不是旁白，收窄等于每行少放
  /// 五六个字，长答复的行数整体涨两成。
  ///
  /// 对标豆包与真珠：助手气泡几乎占满整行，留白只靠页边距。故伙伴侧取 1.0，
  /// 上限仍受 [bubbleMaxWidth] 约束（平板 / 横屏不拉成一条通栏）。
  static const double bubblePartnerWidthFactor = 1.0;

  /// 气泡宽度绝对上限（平板 / 横屏时不至于拉成整行）。
  static const double bubbleMaxWidth = 520;

  /// 我方气泡最大宽度（给定屏宽）。
  static double bubbleMaxWidthFor(double screenWidth) {
    final double avail = bubbleAvailWidth(screenWidth);
    final double factored = avail * bubbleWidthFactor;
    return factored < bubbleMaxWidth ? factored : bubbleMaxWidth;
  }

  /// 伙伴气泡最大宽度（给定屏宽）：可用宽 × 1.0，上限同 [bubbleMaxWidth]。
  static double bubblePartnerMaxWidthFor(double screenWidth) {
    final double avail = bubbleAvailWidth(screenWidth);
    final double factored = avail * bubblePartnerWidthFactor;
    return factored < bubbleMaxWidth ? factored : bubbleMaxWidth;
  }

  /// 常规圆角。
  static const double bubbleRadius = 20;

  /// 同方连续发言时接缝侧的圆角。
  static const double bubbleSeamRadius = 8;

  /// Shared shape: only corners on the sender side can meet adjacent bubbles.
  static BorderRadius messageBubbleBorderRadius({
    required bool fromPartner,
    bool seamAbove = false,
    bool seamBelow = false,
  }) {
    const Radius regular = Radius.circular(bubbleRadius);
    const Radius seam = Radius.circular(bubbleSeamRadius);
    return BorderRadius.only(
      topLeft: fromPartner && seamAbove ? seam : regular,
      topRight: !fromPartner && seamAbove ? seam : regular,
      bottomLeft: fromPartner && seamBelow ? seam : regular,
      bottomRight: !fromPartner && seamBelow ? seam : regular,
    );
  }

  /// 不同发言方之间的垂直间距。
  static const double bubbleGap = AppSpacing.md;

  /// 同一方连续发言之间的垂直间距。
  static const double bubbleGapTight = AppSpacing.xs;

  /// 气泡内距：横向 16 / 纵向 12。
  static const double bubblePadH = AppSpacing.lg;
  static const double bubblePadV = AppSpacing.md;

  // ----------------------------------------------------------
  // 远控工作台（v1.7 W3）：对话流与输入栏同源取值
  //
  // 下面这些是**只增不改**的同源别名：伙伴对话页继续用上面那组
  // 既有取值，远控页在自身几何上取这里声明的口径，两页共享同一
  // 组常量与同一条公式，避免第二份硬编码。
  // ----------------------------------------------------------

  /// 远控气泡最大宽度：与伙伴页同一公式（可用宽度 × 0.82，上限 520）。
  static double remoteBubbleMaxWidthFor(double screenWidth) =>
      bubbleMaxWidthFor(screenWidth);

  /// 换轮之间的垂直间距（24dp）。
  static const double remoteTurnGap = AppSpacing.xl;

  /// 同一轮内部（含同人连发接缝）的垂直间距（8dp）。
  static const double remoteTurnItemGap = AppSpacing.sm;

  /// 工具卡里参数 / 结果 / diff 区块的限高（超出走全文页）。
  static const double remoteToolBlockMaxHeight = 280;

  /// 阅读列内容最大宽度（宽屏时居中，气泡上限仍取 520）。
  static const double remoteReadingColumnMaxWidth = 720;

  // ----------------------------------------------------------
  // 输入胶囊（§3.5）
  // ----------------------------------------------------------

  /// 单行时与发送键同心。展开后留出适合多行文字的圆角。
  static const double composerRadius = sendButtonSize / 2 + composerPadV;

  static const double composerMultilineRadius = composerRadius;

  /// 输入框端部留白与发送键外围的上下留白相等。
  static const double composerPadLeft = 18;
  static const double composerPadRight = composerPadV;
  static const double composerPadV = AppSpacing.s1_5;

  /// 发送钮直径（全圆角正圆）。
  static const double sendButtonSize = 34;

  /// 发送钮底色的空态↔可用态过渡时长。
  static const int sendButtonMorphMs = 160;

  // ----------------------------------------------------------
  // 回到底部浮钮（§3.1 层 5）
  // ----------------------------------------------------------

  /// 圆钮直径。
  static const double scrollToBottomSize = 38;

  /// 上滑超过这么远才浮现。
  static const double scrollToBottomThreshold = 180;

  /// 浮现 / 隐去的过渡时长。
  static const int scrollToBottomFadeMs = 180;

  // ----------------------------------------------------------
  // 聊天正文 markdown 子集（§3.4，与原生 LightMarkdownStyler 逐项对称）
  // ----------------------------------------------------------

  /// 段落间距。
  static const double paragraphSpacing = AppSpacing.s2_5;

  /// 块间距（列表项之间 / 列表与段落之间）。
  static const double blockSpacing = AppSpacing.sm;

  /// 行内代码圆角。
  static const double inlineCodeRadius = AppSpacing.xs;

  /// 行内代码左右内距。
  static const double inlineCodePadH = AppSpacing.xs;

  /// 行内代码上下内距。
  static const double inlineCodePadV = 0.5;

  /// 行内代码字号。
  static const double inlineCodeFontSize = 13.5;

  /// 列表缩进（原生与 Dart 两侧同值）。
  static const double listIndent = AppSpacing.lg;

  /// 列表符号与正文之间的间距。
  static const double listBulletGap = AppSpacing.s1_5;

  // ----------------------------------------------------------
  // 多模态附件预览与输入栏暂存条（Batch 3）
  // ----------------------------------------------------------

  static const double bubbleImagePreviewSize = 96;
  static const double bubbleFileNameMaxWidth = 160;
  static const double stagedAttachmentsBarHeight = 54;
  static const double stagedImageThumbSize = 52;
  static const double stagedFileChipHeight = 44;
  static const double stagedFileNameMaxWidth = 140;
  static const double stagedRemoveBadgeSize = 18;
  static const double stagedRemoveIconSize = 11;
  static const double attachmentLibraryDialogMaxHeight = 340;

  // ----------------------------------------------------------
  // 富文本底座：流式光标、代码块、列表与折叠（W4-1）
  // ----------------------------------------------------------

  /// 流式光标竖线宽度。
  static const double streamingCursorWidth = 2.5;

  /// 流式光标竖线高度（正文行高的 ~72%）。
  static const double streamingCursorHeight = 18;

  /// 流式光标高度占正文行高的比例。
  static const double streamingCursorHeightEm = 0.66;

  /// 流式光标圆角。
  static const double streamingCursorRadius = AppRadius.quarter;

  /// 流式光标一次呼吸（1.0 ↔ 0.25）的时长。
  static const Duration streamingCursorBreath = Duration(milliseconds: 900);

  /// 关闭动效时光标的定格时长。
  static const Duration streamingCursorReducedMotion = Duration.zero;

  /// 正文分块渲染的单块最小字符数；短于此不切块。
  static const int markdownBlockMinLength = 2000;

  /// 分块之间与块内段落之间的竖直间距。
  static const double markdownBlockSpacing = AppSpacing.sm;

  /// 代码块语言标签栏高度。
  static const double codeBlockHeaderHeight = 36;

  /// 代码块语言标签栏按钮高度。
  static const double codeBlockHeaderButtonHeight = 28;

  /// 代码块语言标签栏左右内距。
  static const double codeBlockHeaderPadLeft = AppSpacing.lg;
  static const double codeBlockHeaderPadRight = AppSpacing.sm;

  /// 代码块正文内距。
  static const double codeBlockBodyPadLeft = AppSpacing.lg;
  static const double codeBlockBodyPadTop = AppSpacing.md;
  static const double codeBlockBodyPadRight = AppSpacing.lg;
  static const double codeBlockBodyPadBottom = AppSpacing.md;

  /// 代码块紧凑态（气泡内）内距。
  static const double codeBlockDensePad = AppSpacing.md;
  static const double codeBlockDensePadTop = AppSpacing.xs;

  /// 代码块行号槽左右内距。
  static const double codeBlockGutterPadLeft = AppSpacing.lg;
  static const double codeBlockGutterPadTop = AppSpacing.md;
  static const double codeBlockGutterPadBottom = AppSpacing.md;

  /// 代码块圆角与边框宽度。
  static const double codeBlockRadius = AppRadius.panel;
  static const double codeBlockBorderWidth = AppSpacing.hairline;

  /// 代码块与上下文的竖直间距。
  static const double codeBlockMarginV = AppSpacing.sm;

  /// 语言标签字号与复制图标尺寸。
  static const double codeBlockLabelFontSize = 12;
  static const double codeBlockCopyIconSize = 14;
  static const double codeBlockCopyGap = AppSpacing.xs;

  /// 复制成功提示的保持时长。
  static const Duration codeBlockCopiedHold = Duration(milliseconds: 1200);

  /// 列表悬挂缩进：整列宽度的 em 下界与项目符号到正文的 em 间距。
  static const double listGutterEm = 1.375;
  static const double listMarkerGapEm = 0.375;

  /// 无序列表圆点直径与基线微调系数（相对字号）。
  static const double listDotDiameterEm = 0.3125;
  static const double listDotInsetEm = 0.4375;

  /// 任务勾选框边长与到正文的间距。
  static const double taskBoxSize = 18;
  static const double taskBoxGap = AppSpacing.xs;

  /// 折叠块箭头尺寸、箭头与标题间距（相对字号）。
  static const double disclosureIconEm = 1.25;
  static const double disclosureGapEm = 0.25;

  /// 折叠块展开内容的左缩进与上间距（相对字号）。
  static const double disclosureIndentEm = 1.5;
  static const double disclosureTopEm = 0.25;

  /// 折叠块展开 / 收起的过渡时长。
  static const Duration disclosureDuration = Duration(milliseconds: 200);

  // ----------------------------------------------------------
  // 顶部非线性渐隐曲线（V1.6-W1 模块 A §3.1）
  // ----------------------------------------------------------

  /// 顶部渐隐终点（自上而下，alpha 归 0）：贴顶栏上沿、避开最顶端留白。
  static double topFadeStart(double statusBarTop) =>
      statusBarTop + topChromeInset;

  /// 顶部渐隐起点（自上而下，alpha 恢复 1.0）：落在席位/名牌下沿净空处，
  /// 使消息滚入席位区域时从席位下缘起柔和淡入，初段轻微不抢读。
  static double topFadeEnd(double statusBarTop) =>
      topOverlayClearance(statusBarTop);

  /// 顶部 Alpha 遮罩的色标位置（契约 08 §8.4.4「席位名牌净空」）。
  ///
  /// 返回值与 [topMaskAlphas] 一一对应，共 10 档：
  ///
  /// ```
  ///  0.0         列表顶边（状态栏之上，本来就没有正文）
  ///  ×6          恢复段内的非线性色标，首档即名牌下缘
  ///  bottomStart 底部遮罩起点
  ///  bottomEnd   底部遮罩收尾
  ///  1.0         列表底边
  /// ```
  ///
  /// **顶栏带（0.0 到 [bandBottom]）内 alpha 恒为 0**：正文在名牌下缘之上
  /// 完全不可见，这是净空条要求的硬约束，不是观感微调。恢复段
  /// [recoveryStart] 到 [recoveryEnd] 才把正文从不可见放到全亮。
  static List<double> topMaskStops({
    required double height,
    required double bandBottom,
    double topZero = 0.0,
    double? recoveryStart,
    double? recoveryEnd,
    required double bottomStart,
    required double bottomEnd,
  }) {
    final double h = height <= 0 ? 1.0 : height;
    final double start = topZero.clamp(0.0, h);
    final double end = bandBottom.clamp(start, h);
    final double bStart = bottomStart.clamp(end, h);
    final double bEnd = bottomEnd.clamp(bStart, h);
    final List<double> ramp = <double>[
      for (final double t in topFadeStops)
        ((start + (end - start) * t) / h).clamp(0.0, 1.0),
    ];
    return <double>[
      0.0,
      ...ramp,
      (bStart / h).clamp(ramp.last, 1.0),
      (bEnd / h).clamp((bStart / h).clamp(0.0, 1.0), 1.0),
      1.0,
    ];
  }

  /// 顶部 Alpha 遮罩的透明度，与 [topMaskStops] 一一对应（共 10 档）。
  ///
  /// 首档（列表顶边到名牌下缘的整段）恒为 0.0：顶栏带内正文一律不可见。
  static List<double> get topMaskAlphas => <double>[
    0.0,
    ...topFadeAlphas,
    1.0,
    0.0,
    0.0,
  ];

  /// 顶部非线性 Ease-In 渐隐色标（自 `topFadeStart` 的 0.0 → `topFadeEnd` 的 1.0）。
  static const List<double> topFadeStops = <double>[
    0.0,
    0.13,
    0.28,
    0.48,
    0.72,
    1.0,
  ];

  /// 与 [topFadeStops] 逐点对应的透明度（由顶至下从 0.0 渐亮至 1.0；
  /// 自下而上滚入席位时即 `1.0 → 0.94 → 0.82 → 0.58 → 0.26 → 0.0`）。
  static const List<double> topFadeAlphas = <double>[
    0.0,
    0.26,
    0.58,
    0.82,
    0.94,
    1.0,
  ];

  // ----------------------------------------------------------
  // 快聊悬浮卡片外框参数（V1.6-W1 路线 B）
  // ----------------------------------------------------------

  /// 悬浮快聊卡片水平外边距（16dp）。
  static const double quickOverlayMarginH = AppSpacing.lg;

  /// 悬浮快聊卡片距状态栏顶边距（12dp）。
  static const double quickOverlayMarginTop = AppSpacing.md;

  /// 悬浮快聊卡片最大宽度（540dp）。
  static const double quickOverlayMaxWidth = 540;

  /// 悬浮快聊卡片占可用高度的最大比例。
  static const double quickOverlayMaxHeightFactor = 0.78;

  /// 悬浮快聊卡片最小高度（340dp）。
  static const double quickOverlayMinHeight = 340;
}
