/// 对话页的消息列表与滚动内核（P3 笔 5b 从页面拆出）。
///
/// 列表与「贴底」判定必须在同一个文件里：[PartnerScrollKernel] 的字段与
/// 方法是一套机制，被补滚、量高、状态条撑高三处调用；拆成两处就会变成
/// 「列表持控制器、页面持判定」的跨文件耦合。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../widgets/common/chat_reading_edges.dart';
import '../../core/partner/partner_copy.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/cockpit_tokens.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import 'partner_chat_view_models.dart';
import 'partner_preparing_bubble.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
export 'partner_chat_view_models.dart'
    show
        MessageTimestampDetailLevel,
        PartnerDayPeriod,
        computeBubbleSeams,
        computeMessageTimestampAnchors,
        dayPeriodOf,
        formatDetailedMessageTimestamp,
        formatMessageTimestamp,
        formatPreciseMessageTimestamp,
        formatTimestampForLevel,
        shouldShowMessageTimestamp;
part 'partner_timestamp_visibility.dart';

part 'partner_message_history_anchor.dart';

/// 消息列表的滚动内核：贴底判定、连帧补滚、回底浮钮的浮现条件。
///
/// 由页面建（与注入的 [ScrollController] 同寿命），列表只读它的数字：
/// 「谁来跳」与「谁说了算」是同一个对象，不存在页面持判定、列表持控制器
/// 的双源。
class PartnerScrollKernel {
  PartnerScrollKernel(
    this._scroll, {
    this.onAwayChanged,
    this.bottomTolerance = kPinnedToBottomSlack,
    required this.readHistoryLayout,
  });

  /// 触屏允许贴底误差，桌面滚轮微调后也应按用户的阅读位置停留。
  final double bottomTolerance;
  final Object? Function() readHistoryLayout;
  late final _history = _PartnerHistoryAnchor(this);

  final ScrollController _scroll;

  /// 「离底超过阈值」翻转时回调（页面据此重画回底浮钮）。
  final void Function(bool away)? onAwayChanged;

  /// 用户当前是否贴在底部（判定口径见 [::_onScrollChanged]）。
  bool pinnedToBottom = true;

  /// 「贴底」最多连跑几帧。
  ///
  /// 惰性列表的 maxScrollExtent 是估出来的：跳到当前底部会把之前没构建过的
  /// 条目建出来，估算随之变大，于是「到底」之后还能再往下。实测一跳之后
  /// 底部还会再涨 36dp，跳到旧底部等于停在半路。
  ///
  /// 给固定上限而不是 while：布局万一永远收敛不了，pumpAndSettle 会直接
  /// 超时，测试里表现为「莫名其妙卡住」。
  static const int _bottomPasses = 4;

  int _stickPasses = 0;
  bool _programmaticJump = false;

  /// 回底浮钮是否该浮现（只在翻转时回调一次）。
  bool showScrollToBottom = false;

  void attach() => _scroll.addListener(_onScrollChanged);

  void detach() {
    _history.detach();
    _scroll.removeListener(_onScrollChanged);
  }

  /// Dimensions come only from the actual outer message viewport.
  void onListMetrics(ScrollPosition position) {
    if (_history.update(position)) scrollToBottomAfterViewportResize();
  }

  /// 滚到底。
  ///
  /// ## 为什么要跑两遍（2026-11-22 W2）
  ///
  /// 六层骨架把列表底部留白改成「输入区实测高度」：首帧量到高度后列表会
  /// **再涨一截**，于是「帧后滚一次」拿到的 maxScrollExtent 是涨之前的，
  /// 滚完仍差那截留白（实测 36dp，正好是发送钮档）。第二遍排在**下一帧**，
  /// 那时留白已生效，拿到的才是真底部。
  ///
  /// 两遍都是 jumpTo：这里要的是「到位」，不是「看着它滚」。用 animateTo
  /// 时第二遍会打断第一遍的动画，滚动控制器停在半路，贴底断言与「补滚后
  /// 仍在底部」的判定都跟着漂。
  void scrollToBottom() {
    _history.clear();
    // 显式要到底 = 用户此刻就在底部：把「贴底」记下来，后续自动补滚才有依据。
    // 不写这一笔时，用户上翻后自己发一条消息，跳到底的那次被
    // _programmaticJump 挡在判定之外，pinnedToBottom 仍是 false，
    // 于是回复来了也不跟——正是「发了消息却看不见回话」的由来。
    pinnedToBottom = true;
    _stickPasses = _bottomPasses;
    _stickToBottom();
  }

  /// 只有视口自动贴底要让位给已开始的手势或惯性；手动回底与恢复照旧。
  void scrollToBottomAfterViewportResize() {
    if (!_scroll.hasClients ||
        !pinnedToBottom ||
        _scroll.position.isScrollingNotifier.value) {
      return;
    }
    _stickPasses = _bottomPasses;
    _stickToBottom(onlyWhileIdle: true);
  }

  /// 一帧一跳，跳到不再动为止（最多 [_bottomPasses] 跳）。
  ///
  /// **必须显式 scheduleFrame**：帧后回调只在有帧时执行。跳转没改变
  /// pixels 时（估算还没更新）不会有新帧，递归就断在半路——这正是
  /// 「回填后差 36dp」的成因。
  void _stickToBottom({bool onlyWhileIdle = false}) {
    if (_stickPasses <= 0) return;
    _stickPasses--;
    final scheduledPosition = _scroll.hasClients ? _scroll.position : null;
    // 补滚是页面自己发起的，帧要自己排：帧后回调只在有帧时才执行。
    // 指望「调用方刚好也在 setState」会漏——状态条拿到数据后补滚、
    // 以及测试里直接触发的那几次，都不在重建路径上。
    WidgetsBinding.instance.scheduleFrame();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients || !pinnedToBottom) return;
      final ScrollPosition position = _scroll.position;
      // 首次恢复允许空列表的第一位；已有列表不能把补滚交给新位置。
      if (scheduledPosition != null && !identical(scheduledPosition, position)) {
        return;
      }
      // 进入拖动后首个事件可能还没挪像素；旧 pin 此时尚未来得及变。
      if (onlyWhileIdle && position.isScrollingNotifier.value) return;
      if (position.pixels < position.maxScrollExtent) {
        _programmaticJump = true;
        position.jumpTo(position.maxScrollExtent);
        _programmaticJump = false;
      }
      if (_stickPasses > 0) {
        WidgetsBinding.instance.scheduleFrame();
        _stickToBottom(onlyWhileIdle: onlyWhileIdle);
      }
    });
  }

  /// **取数后的条件补滚**：只有取数前用户已经在底部时才补滚。
  ///
  /// ## 为什么「还没有列表」视同原本就在底部
  ///
  /// 本页空态不建 ListView（[PartnerMessageList] 返回空态文案），而每次进
  /// 页面消息都是空的——历史回填正是「空 → 非空」的那一刻。此时同步判定
  /// 读到 hasClients == false，若按「没 client 就不滚」直接 return，冷启
  /// 恢复会停在最旧一条上，与 D54 的「取数后仍贴底」正好相反。
  ///
  /// ## 为什么不复制 animateTo
  ///
  /// 复用 [::scrollToBottom] 的 post-frame 语义：回调在帧后才读
  /// maxScrollExtent，那时列表已完成 layout，拿到的是**新**底部。
  ///
  /// **必须同步判断，不得 await 一帧**：帧后新 maxScrollExtent 已变大，
  /// 原本贴底的 pixels 会落到阈值以下，条件就不再成立。
  void scrollToBottomIfPinned() {
    // 还没有列表：视同原本就在底部（冷启恢复正是「空 → 非空」那一刻）。
    if (!_scroll.hasClients || pinnedToBottom) {
      scrollToBottom();
    }
    // 其余情况是用户在翻历史：不打断。
  }

  /// 滚动位置变了：决定「回到底部」浮钮是否浮现（§3.1 层 5）。
  ///
  /// 判定口径是「离底部超过 [PartnerChatMetrics.scrollToBottomThreshold]」，
  /// 不是「有没有滚动」：贴底时浮一个回底钮是噪音。
  void _onScrollChanged() {
    if (!_scroll.hasClients) return;
    final ScrollPosition position = _scroll.position;
    // 「是否贴底」要**记住**，不能每次现算：惰性列表的 maxScrollExtent
    // 是估出来的，跳到底之后它会自己再涨一截（实测 36dp），现算就会把
    // 刚刚贴底的人判成「上翻过」。自己跳的那几次不参与判定。
    if (!_programmaticJump) {
      pinnedToBottom =
          position.maxScrollExtent - position.pixels <= bottomTolerance;
      // 用户一动手翻历史，立刻叫停还在排队的那几帧补滚。
      //
      // _stickToBottom 一次要连跳最多 [_bottomPasses] 帧，每帧都把 pixels
      // 拽回底部。用户在这几帧里上滑，会被一帧一帧地拽回来，手感就是
      // 「滑不上去」。这里以「用户已经把视图拉离底部」为号，直接清空剩余
      // 跳数，把滚动权交回手指。
      if (!pinnedToBottom && _stickPasses > 0) {
        _stickPasses = 0;
      }
      _history.scrolled(position);
    }
    final bool away = position.maxScrollExtent - position.pixels >
        PartnerChatMetrics.scrollToBottomThreshold;
    if (away == showScrollToBottom) return;
    showScrollToBottom = away;
    onAwayChanged?.call(away);
  }
}

/// 一条气泡的构造器（保留单侧接缝旧签名以向后兼容既有测试调用方）。
typedef PartnerBubbleBuilder = Widget Function(
  BuildContext context,
  PartnerMessage message, {
  bool seamAbove,
});

/// 一条气泡的双向接缝构造器（跨时间分隔条时同时复位上下接缝圆角）。
typedef PartnerBubbleSeamBuilder = Widget Function(
  BuildContext context,
  PartnerMessage message, {
  bool seamAbove,
  bool seamBelow,
});

/// 对话页的消息列表（P3 笔 5b 从页面拆出；W4B 升级对话时间戳方案 A）。
///
/// 只负责「怎么排」：边缘羽化遮罩、自动时间锚点分隔条与原地切详略、跨分隔条
/// 接缝圆角复位、间距、末格流式气泡槽位、空态与底部留白。
/// 气泡本身与它挂的回调由 [seamBubbleBuilder] 或 [bubbleBuilder] 提供。
class PartnerMessageList extends StatefulWidget {
  const PartnerMessageList({
    super.key,
    required this.messages,
    required this.streamingBuilder,
    required this.bubbleBuilder,
    required this.scrollController,
    required this.statusBarTop,
    required this.composerHeight,
    this.seamBubbleBuilder,
    this.showPreparing = false,
    this.topClearanceOverride,
    this.topFadeRecoveryBottom,
    this.timestampNowProvider,
    this.quickOverlay = false,
    this.trailingReadingSpace = AppSpacing.md,
  });

  /// 当前上屏的消息（末格流式气泡不在其中）。
  final List<PartnerMessage> messages;

  /// 末格流式气泡；没有流式内容时返回 null（该格不存在）。
  final WidgetBuilder? streamingBuilder;

  /// 一条气泡的构造器（当未传 [seamBubbleBuilder] 时使用）。
  final PartnerBubbleBuilder bubbleBuilder;

  /// 支持上下双向接缝的气泡构造器（优先于 [bubbleBuilder]）。
  final PartnerBubbleSeamBuilder? seamBubbleBuilder;

  /// 列表控制器（由页面持有：补滚与测试都要用它）。
  final ScrollController scrollController;

  /// 状态栏高度（快捷浮窗下为 0）。
  final double statusBarTop;
  final bool quickOverlay;

  /// 输入区实测高度（0 表示还没量到）。
  final double composerHeight;

  /// 是否在列表末尾展示三点呼吸准备气泡（首字到达前）。
  final bool showPreparing;

  /// 列表初始顶部净空，不随绘制层头部恢复界改变。
  final double? topClearanceOverride;

  /// 渐隐恢复界：实排悬浮头部下沿在本阅读区内的位置，只影响绘制。
  final double? topFadeRecoveryBottom;

  /// 可选时钟注入（仅用于确定性格式化测试；生产默认读取系统当前时间）。
  final DateTime Function()? timestampNowProvider;

  /// Extra space below the last bubble, separate from the measured dock.
  final double trailingReadingSpace;

  @override
  State<PartnerMessageList> createState() => PartnerMessageListState();
}

/// 向下透传当前被定位滚回高亮的消息键，避免改动既有气泡构造器签名。
class PartnerMessageHighlightScope extends InheritedWidget {
  const PartnerMessageHighlightScope({
    super.key,
    required this.highlightedKey,
    required super.child,
  });

  final String? highlightedKey;

  static bool isHighlighted(BuildContext context, String messageKey) {
    final PartnerMessageHighlightScope? scope =
        context.dependOnInheritedWidgetOfExactType<PartnerMessageHighlightScope>();
    return scope != null && scope.highlightedKey == messageKey;
  }

  @override
  bool updateShouldNotify(covariant PartnerMessageHighlightScope oldWidget) =>
      highlightedKey != oldWidget.highlightedKey;
}

class PartnerMessageListState extends State<PartnerMessageList> {
  static const Duration _timestampSwitchDuration = Duration(milliseconds: 160);
  static const Duration _highlightDuration = Duration(milliseconds: 1200);
  static const double _locateAlignment = 0.22;
  static const double _defaultEstimatedItemHeight = 88.0;

  /// 每个时间锚点独立的原地详略状态（绑定稳定消息主键，不依赖易漂移的列表 index）。
  final Map<String, MessageTimestampDetailLevel> _timestampLevels =
      <String, MessageTimestampDetailLevel>{};

  /// 已挂载气泡的高度缓存与定位键，用于长列表避障渐进滚回。
  final Map<String, double> _heightCache = <String, double>{};
  final Map<String, GlobalKey> _itemKeys = <String, GlobalKey>{};
  String? _highlightedKey;
  Timer? _highlightTimer;
  int _readingLayoutRevision = 0;

  /// A saved pixel addresses the same row only while layout is unchanged.
  Object? get readingLayoutVersion {
    if (!mounted || widget.showPreparing || widget.streamingBuilder != null) {
      return null;
    }
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    return (
      widget.messages,
      box.size.width,
      widget.statusBarTop,
      widget.topClearanceOverride,
      widget.composerHeight,
      widget.trailingReadingSpace,
      MediaQuery.textScalerOf(context),
      Directionality.of(context),
      Localizations.maybeLocaleOf(context),
      _readingLayoutRevision,
    );
  }

  /// 当前呼吸高亮命中的稳定消息键（仅测试读取；生产只靠 [PartnerMessageHighlightScope] 下发）。
  @visibleForTesting
  String? get highlightedMessageKeyForTest => _highlightedKey;

  @override
  void dispose() {
    _highlightTimer?.cancel();
    super.dispose();
  }

  String _anchorKey(PartnerMessage message) => message.stableTimestampKey;

  GlobalKey _keyForMessage(PartnerMessage message) =>
      _itemKeys.putIfAbsent(message.stableTimestampKey, GlobalKey.new);

  void _recordMeasuredHeight(String key, GlobalKey itemKey) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final RenderObject? box = itemKey.currentContext?.findRenderObject();
      if (box is RenderBox && box.hasSize && box.size.height > 0) {
        _heightCache[key] = box.size.height;
      }
    });
  }

  /// 按稳定消息键定位原消息：高度缓存渐进跳入 + 避开顶部席位名牌（`alignment ≈ 0.22`）+ 1.2s 高亮。
  Future<bool> scrollToMessage(String messageKey) async {
    final int targetIndex = _findMessageIndex(messageKey);
    if (targetIndex < 0 || targetIndex >= widget.messages.length) return false;
    _readingLayoutRevision++;
    final PartnerMessage target = widget.messages[targetIndex];
    final String key = target.stableTimestampKey;
    final GlobalKey itemKey = _keyForMessage(target);

    _triggerHighlight(key);

    if (itemKey.currentContext != null) {
      await _ensureTargetVisible(itemKey.currentContext!);
      return true;
    }
    if (!widget.scrollController.hasClients) return false;

    for (int pass = 0; pass < 4; pass += 1) {
      if (!mounted || !widget.scrollController.hasClients) return false;
      final BuildContext? ctx = itemKey.currentContext;
      if (ctx != null && ctx.mounted) {
        await _ensureTargetVisible(ctx);
        return true;
      }
      final ScrollPosition pos = widget.scrollController.position;
      double estimatedTop = 0;
      for (int i = 0; i < targetIndex; i += 1) {
        final String k = widget.messages[i].stableTimestampKey;
        estimatedTop += _heightCache[k] ?? _defaultEstimatedItemHeight;
      }
      final double desired =
          (estimatedTop - pos.viewportDimension * _locateAlignment)
              .clamp(pos.minScrollExtent, pos.maxScrollExtent)
              .toDouble();
      pos.jumpTo(desired);
      await WidgetsBinding.instance.endOfFrame;
    }

    if (!mounted) return false;
    final BuildContext? finalCtx = itemKey.currentContext;
    if (finalCtx != null && finalCtx.mounted) {
      await _ensureTargetVisible(finalCtx);
      return true;
    }
    return false;
  }

  Future<void> _ensureTargetVisible(BuildContext targetContext) async {
    if (!mounted) return;
    final Duration duration = MotionHelper.effectiveDuration(
      context,
      const Duration(milliseconds: 260),
    );
    await Scrollable.ensureVisible(
      targetContext,
      alignment: _locateAlignment,
      duration: duration,
      curve: Curves.easeOutCubic,
    );
  }

  void _triggerHighlight(String key) {
    _highlightTimer?.cancel();
    if (!mounted) return;
    setState(() => _highlightedKey = key);
    _highlightTimer = Timer(_highlightDuration, () {
      if (!mounted) return;
      if (_highlightedKey == key) {
        setState(() => _highlightedKey = null);
      }
    });
  }

  /// 稳定消息键到列表下标：从尾部倒查，同键以最近一条为准。
  int _findMessageIndex(String messageKey) {
    for (int i = widget.messages.length - 1; i >= 0; i -= 1) {
      if (widget.messages[i].stableTimestampKey == messageKey) return i;
    }
    return -1;
  }

  void _toggleTimestampDetail(PartnerMessage message) {
    final String key = _anchorKey(message);
    final MessageTimestampDetailLevel current =
        _timestampLevels[key] ?? MessageTimestampDetailLevel.compact;
    final MessageTimestampDetailLevel next =
        current == MessageTimestampDetailLevel.compact
        ? MessageTimestampDetailLevel.detailed
        : MessageTimestampDetailLevel.compact;
    setState(() {
      _readingLayoutRevision++;
      if (next == MessageTimestampDetailLevel.compact) {
        _timestampLevels.remove(key);
      } else {
        _timestampLevels[key] = next;
      }
    });
  }

  void _toggleTimestampPrecise(PartnerMessage message) {
    final String key = _anchorKey(message);
    final MessageTimestampDetailLevel current =
        _timestampLevels[key] ?? MessageTimestampDetailLevel.compact;
    final MessageTimestampDetailLevel next =
        current == MessageTimestampDetailLevel.precise
        ? MessageTimestampDetailLevel.compact
        : MessageTimestampDetailLevel.precise;
    setState(() {
      _readingLayoutRevision++;
      if (next == MessageTimestampDetailLevel.compact) {
        _timestampLevels.remove(key);
      } else {
        _timestampLevels[key] = next;
      }
    });
  }

  /// 列表底部留白：等于输入区实测高度（含它自己的上下留白）。
  ///
  /// 首帧还没量到高度时用「单行胶囊 + 上下留白」兜底——那时宁可多留一点，
  /// 也不能让最后一行露在胶囊底下。
  double get _bottomComposerClearance {
    if (widget.composerHeight > 0) return widget.composerHeight;
    return PartnerChatMetrics.composerGapTop +
        PartnerChatMetrics.composerGapBottom +
        PartnerChatMetrics.sendButtonSize +
        PartnerChatMetrics.composerPadV * 2;
  }

  @override
  Widget build(BuildContext context) {
    // **待答卡不再铺在气泡流里**（2026-12-02 裁定，契约 08 §8.10、02 §2.5.9）。
    //
    // 改之前这里是「消息在前、待答卡垫底 + 补滚」：理由是卡片排在末尾才一定
    // 落在眼前。那个理由在「一条请求」时成立，在「宿主连着发几条」时反过来
    // 咬人——主对话被别人的审批卡灌满，用户自己的对话被挤到看不见。裁定把
    // 两类宿主请求统一收进「待处理」列表页，主对话只留一条入口。空态判定
    // 也就不用再算卡片了。
    final bool hasStreaming = widget.streamingBuilder != null;
    final bool hasTrailingSlot = hasStreaming || widget.showPreparing;
    if (widget.messages.isEmpty && !hasTrailingSlot) {
      return Center(
        child: Text(
          '和${PartnerCopy.name}说点什么',
          style: TextStyle(
            fontSize: PartnerTypography.bodyMedium,
            color: context.tokenColors.textTertiary,
          ),
        ),
      );
    }

    final int itemCount = widget.messages.length + (hasTrailingSlot ? 1 : 0);
    final List<bool> showTimestamps = computeMessageTimestampAnchors(
      widget.messages,
    );
    final double topClearance =
        widget.topClearanceOverride ??
        PartnerChatMetrics.topOverlayClearance(widget.statusBarTop);
    final double bottomClearance =
        _bottomComposerClearance + widget.trailingReadingSpace;
    return PartnerMessageHighlightScope(
      highlightedKey: _highlightedKey,
      child: ChatReadingTopFade(
      maskKey: const ValueKey<String>('chat-alpha-edge-mask'),
      treatment: ChatReadingTopTreatment.floatingSeat,
      recoveryBottom: (widget.topFadeRecoveryBottom ?? 0) > 0
          ? widget.topFadeRecoveryBottom!
          : topClearance,
      child: ListView.builder(
        controller: widget.scrollController,
        clipBehavior: Clip.none,
        padding: EdgeInsets.fromLTRB(
          PartnerChatMetrics.pageMargin,
          topClearance,
          PartnerChatMetrics.pageMargin,
          bottomClearance,
        ),
        itemCount: itemCount,
        itemBuilder: (BuildContext context, int index) {
          if (hasTrailingSlot && index == widget.messages.length) {
            final Duration morphDuration = MotionHelper.effectiveDuration(
              context,
              PartnerPreparingBubbleTokens.morphDuration,
            );
            final Widget trailingChild = hasStreaming
                ? KeyedSubtree(
                    key: const ValueKey<String>('partner_trailing_streaming'),
                    child: widget.streamingBuilder!(context),
                  )
                : const PartnerPreparingBubble(
                    key: ValueKey<String>('partner_trailing_preparing'),
                  );
            final Widget switcher = AnimatedSwitcher(
              duration: morphDuration,
              switchInCurve: MotionHelper.effectiveCurve(
                context,
                Curves.easeOut,
              ),
              switchOutCurve: MotionHelper.effectiveCurve(
                context,
                Curves.easeIn,
              ),
              layoutBuilder: (currentChild, previousChildren) => Stack(
                alignment: Alignment.topLeft,
                children: <Widget>[...previousChildren, ?currentChild],
              ),
              child: trailingChild,
            );
            return Padding(
              padding: EdgeInsets.only(
                top: widget.messages.isEmpty
                    ? AppSpacing.none
                    : PartnerChatMetrics.bubbleGap,
              ),
              child: morphDuration > Duration.zero
                  ? AnimatedSize(
                      duration: morphDuration,
                      curve: MotionHelper.effectiveCurve(
                        context,
                        Curves.easeOutCubic,
                      ),
                      alignment: Alignment.topLeft,
                      child: switcher,
                    )
                  : switcher,
            );
          }
          final PartnerMessage message = widget.messages[index];
          final PartnerMessage? previous =
              index > 0 ? widget.messages[index - 1] : null;
          final bool showTimestamp = showTimestamps[index];
          final ({bool seamAbove, bool seamBelow}) seams = computeBubbleSeams(
            messages: widget.messages,
            showTimestamps: showTimestamps,
            index: index,
          );
          final PartnerBubbleSeamBuilder? seamBuilder =
              widget.seamBubbleBuilder;
          final Widget bubble = seamBuilder != null
              ? seamBuilder(
                  context,
                  message,
                  seamAbove: seams.seamAbove,
                  seamBelow: seams.seamBelow,
                )
              : widget.bubbleBuilder(
                  context,
                  message,
                  seamAbove: seams.seamAbove,
                );
          final GlobalKey itemKey = _keyForMessage(message);
          _recordMeasuredHeight(message.stableTimestampKey, itemKey);
          Widget row;
          if (showTimestamp && message.createdAt != null) {
            row = Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _buildTimestampAnchor(
                  context,
                  index: index,
                  message: message,
                  createdAt: message.createdAt!,
                ),
                bubble,
              ],
            );
          } else if (previous != null) {
            final double gap = previous.fromPartner == message.fromPartner
                ? PartnerChatMetrics.bubbleGapTight
                : PartnerChatMetrics.bubbleGap;
            row = Padding(
              padding: EdgeInsets.only(top: gap),
              child: bubble,
            );
          } else {
            row = bubble;
          }
          return KeyedSubtree(key: itemKey, child: row);
        },
      ),
    ),
    );
  }
}

/// 层 5：「回到底部」浮钮。
///
/// 只在滑离底部超过 [PartnerChatMetrics.scrollToBottomThreshold] 时浮现；
/// 淡入与缩放同时走 180ms，隐藏时 IgnorePointer 让出底下的点击。
///
/// 单独导出：它挂在页面的 bottom-chrome-fade 里，与列表不同层，
/// 层级不能因为拆文件而变化。
class PartnerScrollToBottomButton extends StatelessWidget {
  const PartnerScrollToBottomButton({
    super.key,
    required this.visible,
    required this.onTap,
  });

  /// 是否浮现（贴底时为 false）。
  final bool visible;

  /// 点它回到底部。
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final double size = PartnerChatMetrics.scrollToBottomSize;
    const Duration fade = Duration(
      milliseconds: PartnerChatMetrics.scrollToBottomFadeMs,
    );
    return IgnorePointer(
      ignoring: !visible,
      child: Padding(
        padding: const EdgeInsets.only(
          bottom: PartnerChatMetrics.scrollToBottomGap,
          right: PartnerChatMetrics.pageMargin,
        ),
        // 贴右基准线而不是居中：居中会正压在一行正文的中间，把那句话挖掉两三个字；
        // 贴右后它压在气泡右缘之外，与顶栏右浮钮、输入胶囊同一条 16dp 垂线。
        child: Align(
          alignment: Alignment.centerRight,
          child: AnimatedOpacity(
            opacity: visible ? 1 : 0,
            duration: fade,
            child: AnimatedScale(
              scale: visible ? 1 : 0.85,
              duration: fade,
              child: Semantics(
                button: true,
                label: '回到底部',
                child: GestureDetector(
                  onTap: onTap,
                  child: Container(
                    width: size,
                    height: size,
                    decoration: smoothDecoration(
                      color: tokens.bubbleUserBg,
                      radius: context.shape.scrollButtonPebble,
                      shadows: AppElevation.floatingControl(context),
                    ),
                    child: Icon(
                      AppIcons.arrowDown,
                      size: AppIconSize.md,
                      color: tokens.bubbleTextPrimary,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}