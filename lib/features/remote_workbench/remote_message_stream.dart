/// 远控电脑工作台对话流（W2-B 双向中心锚定 `CustomScrollView(center:)` 五件套 + 流式零掉帧缓存）：
/// - `before`（历史反向延展段）+ `after`（正向流式段 `SliverList(key: _centerKey)`）以输入栏上沿锚定；
/// - 五件套：[RemoteFollowScrollPhysics] 同帧贴底 + `_fingers` 手指锁 + [RemoteTopBoundedScrollPosition]
///   短会话贴顶消死白 + [RemoteOverscrollForwarder] 内嵌穿透 + `_prependAnchor / _prependCorrection` 上翻补偿；
/// - `awaitingLiveSnapshot` 守卫（待首帧快照对齐后再锁 `_splitKey`），[RemoteChatRowsCache] 行级缓存 +
///   Widget 构建缓存 + [RemoteHeldSelectables] 流式期延后选区注册；
/// - 浮层状态条置于顶部 `ShaderMask` 外层，短会话留足安全顶距不遮挡。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/chat_reading_edges.dart';
import '../../widgets/common/min_touch_target.dart';
import 'preview/remote_file_preview_wiring.dart';
import 'remote_step_detail_page.dart';
import 'remote_workbench_models.dart';
import 'stream/remote_chat_rows_cache.dart';
import 'stream/remote_stream_empty_and_headers.dart';
import 'stream/remote_stream_row_builder.dart';
import 'stream/remote_stream_row_widget.dart';
import 'stream/remote_stream_scroll_mechanics.dart';

export 'stream/remote_approval_card.dart'
    show RemoteApprovalOutcomeLabel, remoteApprovalOutcomeText;
export 'stream/remote_stream_bubbles.dart'
    show
        RemoteClippedText,
        clipRemoteLongText,
        kClipHeadLines,
        kClipMaxChars,
        kClipMaxLines,
        kClipTailLines;
export 'stream/remote_stream_empty_and_headers.dart'
    show formatRemoteTimeDivider, remoteNoticeDetail, remoteNoticeLabel;
export 'stream/remote_stream_row_builder.dart'
    show RemotePendingEcho, RemoteRevokedNotice, generateRemoteUserRequestId;

part 'stream/remote_message_stream_scroll_ops.dart';
part 'remote_message_stream_scroll_button.dart';

typedef _BuiltRemoteRow =
    ({
      RemoteStreamRow row,
      double gap,
      RemoteStreamBubbleSeams bubbleSeams,
      int? slot,
      Widget widget,
    });

/// 阅读列最宽（屏宽更窄时取屏宽减去左右页边距）。
const double kRemoteReadingColumnMaxWidth = 720;

/// 顶部悬浮状态条在短会话模式下预留的安全顶距（含状态条高度与上下呼吸间距）。
const double kRemoteFloatingStatusBarClearance = 60;

/// 流式富消息流视图（双向中心锚定五件套）。
class RemoteMessageStream extends StatefulWidget {
  const RemoteMessageStream({
    super.key,
    required this.transcript,
    this.onRowsBuilt,
    required this.feedbackByMessageId,
    required this.loadingMore,
    required this.onLoadMore,
    required this.onDecideApproval,
    required this.onAnswerQuestion,
    required this.onRejectQuestion,
    required this.onToggleFeedback,
    required this.onForkFromSeq,
    required this.onSteerPending,
    required this.onRemovePending,
    this.sessionId = '',
    this.hostId = '',
    this.awaitingLiveSnapshot = false,
    this.onRegenerate,
    this.onQuote,
    this.echoes = const <RemotePendingEcho>[],
    this.onDismissEcho,
    this.phase,
    this.streamDetail,
    this.onRetryStream,
    this.onCancelConnect,
    this.onOpenLinkDetails,
    this.gapNotice,
    this.onFillGap,
    this.pageReceipt,
    this.onRetryPage,
    this.readOnlyReason,
    this.sendReceipt,
    this.onRetrySend,
    this.imageLoader,
    this.onExpandTruncatedTool,
    this.onOpenFilePreview,
    this.verifyBarePath,
    this.versionSelectionFor,
    this.onSwitchReplyVersion,
    this.bottomOverlayInset = 0.0,
    this.topOverlayInset,
    this.topFadeRecoveryBottom,
    this.bottomOpaqueDockHeight = 0.0,
  });

  final ChatTranscript transcript;
  final void Function(ChatTranscript transcript, bool hasBody)? onRowsBuilt;
  final Map<String, MessageFeedback> feedbackByMessageId;
  final bool loadingMore;
  final Future<void> Function() onLoadMore;
  final Future<void> Function(
    ApprovalRequest request,
    ApprovalDecision decision,
  )
  onDecideApproval;
  final Future<void> Function(
    UserQuestionRequest request,
    List<QuestionAnswer> answers,
  )
  onAnswerQuestion;
  final Future<void> Function(UserQuestionRequest request) onRejectQuestion;
  final Future<void> Function(String messageId, FeedbackRating rating)
  onToggleFeedback;
  final Future<void> Function(int seq) onForkFromSeq;
  final Future<void> Function(String itemId) onSteerPending;
  final Future<void> Function(String itemId) onRemovePending;

  final String sessionId;
  final String hostId;

  /// 首屏先绘本地 SQLite `RemoteSessionCache`、尚未收到首帧在线快照时为真；
  /// 为真期间暂缓永久锁定 `_splitKey`，待首帧快照对齐后再定分界或平滑重锚。
  final bool awaitingLiveSnapshot;

  final Future<void> Function(int assistantSeq)? onRegenerate;
  final ValueChanged<String>? onQuote;
  final List<RemotePendingEcho> echoes;
  final ValueChanged<String>? onDismissEcho;
  final RemoteStreamPhase? phase;
  final String? streamDetail;
  final VoidCallback? onRetryStream;
  final VoidCallback? onCancelConnect;
  final VoidCallback? onOpenLinkDetails;
  final String? gapNotice;
  final VoidCallback? onFillGap;
  final String? pageReceipt;
  final VoidCallback? onRetryPage;
  final String? readOnlyReason;
  final String? sendReceipt;
  final VoidCallback? onRetrySend;
  final Future<Uint8List?> Function(ImageAttachment image)? imageLoader;
  final Future<bool> Function(int seq)? onExpandTruncatedTool;
  final RemoteOpenFilePreview? onOpenFilePreview;
  final Future<bool> Function(String path)? verifyBarePath;
  final RemoteReplyVersionSelection? Function(int assistantSeq)?
  versionSelectionFor;
  final Future<void> Function(String sessionId)? onSwitchReplyVersion;

  /// 底部悬浮输入区总高度（含微胶囊与输入框）：消息流据此预留底距并抬高回底浮钮，
  /// 使末条气泡不被挡住，同时上滑时文字完整透出在微胶囊整行空白处下方。
  final double bottomOverlayInset;

  /// Non-null only for the live workbench's measured header overlay.
  final double? topOverlayInset;

  /// Only for a live overlay: this paint edge does not affect scroll insets.
  final double? topFadeRecoveryBottom;

  /// Existing standalone stream behavior (read-only detail and debug).
  final double bottomOpaqueDockHeight;

  @override
  State<RemoteMessageStream> createState() => RemoteMessageStreamState();
}

class RemoteMessageStreamState extends State<RemoteMessageStream> {
  late final RemoteTopBoundedScrollController _scroll =
      RemoteTopBoundedScrollController(
        leadingBoundary: _leadingBoundary,
        prependCorrection: _prependCorrection,
      );
  final GlobalKey _centerKey = GlobalKey();
  final GlobalKey _beforeKey = GlobalKey();
  final GlobalKey _historyKey = GlobalKey();
  final RemoteApprovalHoldController _approvalHold =
      RemoteApprovalHoldController();
  final RemoteChatRowsCache _rowCache = RemoteChatRowsCache();

  late final RemoteFollowScrollPhysics _physics = RemoteFollowScrollPhysics(
    follows: () => _pinned && !_held && _fingers == 0,
  );

  /// 供测试核查五件套滚动状态与缓存命中情况。
  @visibleForTesting
  ScrollController get debugScrollController => _scroll;

  @visibleForTesting
  RemoteChatRowsCache get debugRowsCache => _rowCache;

  @visibleForTesting
  int get debugBuiltRowCount => _debugRowBuildCalls;
  int _debugRowBuildCalls = 0;

  @visibleForTesting
  String? get debugSplitKey => _splitKey;

  @visibleForTesting
  bool get debugSplitLocked => _splitChosen;

  double _anchorPixels = 0;
  double _topInset = AppSpacing.md;
  double? _lastViewport;

  /// 贴底跟随总开关。
  bool _pinned = true;

  /// 手指点按列表内展开/收起交互后暂缓追底，直到新数据或滚动开始解除。
  bool _held = false;

  /// 触屏手指计数器锁：只要 `_fingers > 0`，绝不把列表拉回底部。
  int _fingers = 0;

  bool _goingUp = false;
  bool _followWaiting = false;
  bool _followNow = false;
  bool _followScheduled = false;

  final ValueNotifier<bool> _showJump = ValueNotifier<bool>(false);
  int _seenNewestSeq = -1;
  int _lastEchoCount = 0;

  /// 双向中心锚定分界：`_splitKey` 为 `before` 段最后一行的稳定主键。
  String? _splitKey;
  bool _splitChosen = false;
  int? _oldestRowSeq;
  ({String key, double offset})? _prependAnchor;

  List<RemoteStreamRow> _rows = const <RemoteStreamRow>[];
  Map<String, int> _index = const <String, int>{};

  /// Widget 构建缓存：仅尾部流式草稿增长时复用历史行 Widget，避免整表重建。
  final Map<String, _BuiltRemoteRow> _built = <String, _BuiltRemoteRow>{};
  SliverList? _historySliver;
  Brightness? _builtBrightness;

  static const double _kBottomPad = AppSpacing.lg;
  static const double _kAtBottomSlop = 24;

  bool get _userHasList =>
      _fingers > 0 ||
      (_scroll.hasClients && _scroll.position.isScrollingNotifier.value);

  bool _atBottom([double slop = _kAtBottomSlop]) {
    if (!_scroll.hasClients) return true;
    final ScrollPosition p = _scroll.position;
    return p.maxScrollExtent - p.pixels <= slop;
  }

  double? _leadingBoundary() {
    final RenderObject? before = _beforeKey.currentContext?.findRenderObject();
    final RenderObject? header = _historyKey.currentContext?.findRenderObject();
    if (before is! RenderSliver || header is! RenderSliver) return null;
    final double? rowsExtent = before.geometry?.scrollExtent;
    final double? historyExtent = header.geometry?.scrollExtent;
    if (rowsExtent == null || historyExtent == null) return null;
    return _anchorPixels - rowsExtent - historyExtent - _topInset;
  }

  int get _split {
    final String? key = _splitKey;
    if (key == null) return 0;
    final int? idx = _index[key];
    return idx == null ? 0 : idx + 1;
  }

  @override
  void initState() {
    super.initState();
    _seenNewestSeq = widget.transcript.newestSeq ?? -1;
    _lastEchoCount = widget.echoes.length;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncApprovalHold();
    });
  }

  @override
  void didUpdateWidget(RemoteMessageStream oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncApprovalHold();
    if (oldWidget.sessionId != widget.sessionId ||
        oldWidget.readOnlyReason != widget.readOnlyReason ||
        oldWidget.loadingMore != widget.loadingMore ||
        oldWidget.onOpenFilePreview != widget.onOpenFilePreview ||
        oldWidget.imageLoader != widget.imageLoader ||
        oldWidget.onExpandTruncatedTool != widget.onExpandTruncatedTool ||
        oldWidget.versionSelectionFor != widget.versionSelectionFor ||
        oldWidget.feedbackByMessageId != widget.feedbackByMessageId) {
      _forgetBuiltRows();
    }
    if (widget.echoes.length > _lastEchoCount) {
      // 用户刚发出新指令：无条件回底跟随。
      _pinned = true;
      _goingUp = false;
      _followNow = true;
      _held = false;
      _scheduleFollow();
    }
    _lastEchoCount = widget.echoes.length;
  }

  @override
  void dispose() {
    _approvalHold.dispose();
    _scroll.dispose();
    _showJump.dispose();
    super.dispose();
  }

  void _forgetBuiltRows() {
    _built.clear();
    _historySliver = null;
  }

  void _syncApprovalHold() {
    _approvalHold.project(widget.transcript.pendingApprovals.values);
    _approvalHold.armTimer(() {
      if (!mounted) return;
      setState(() {});
    });
  }

  late final RemoteOpenFilePreview _defaultPreviewOpener =
      buildDefaultRemoteFilePreviewOpener();

  RemoteOpenFilePreview get _effectivePreviewOpener =>
      widget.onOpenFilePreview ??
      RemoteFilePreviewBridge.defaultOpener ??
      _defaultPreviewOpener;

  void _openStepDetail(TraceSpan span) {
    final Route<dynamic>? workbenchRoute = ModalRoute.of(context);
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (BuildContext _) => RemoteStepDetailPage(
            span: span,
            modelSegment: null,
            sessionId: widget.sessionId,
            hostId: widget.hostId,
            cwd: widget.transcript.header?.cwd,
            onOpenFilePreview: _effectivePreviewOpener,
            onQuote: widget.onQuote,
            workbenchRoute: workbenchRoute,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Brightness brightness = Theme.of(context).brightness;
    if (_builtBrightness != brightness) {
      _builtBrightness = brightness;
      _forgetBuiltRows();
    }

    final List<ChatItem> items = widget.transcript.items;
    final List<ApprovalRequest> standaloneApprovals = <ApprovalRequest>[
      for (final ApprovalRequest req
          in widget.transcript.pendingApprovals.values)
        if (!hasToolForRemoteApproval(items, req)) req,
    ];
    final List<ApprovalRequest> heldApprovals = _approvalHold.project(
      standaloneApprovals,
    );
    _approvalHold.armTimer(() {
      if (!mounted) return;
      setState(() {});
    });
    final List<RemoteRevokedNotice> revokedNotices =
        _approvalHold.takeRevokedNotices();
    final List<UserQuestionRequest> pendingQuestions = widget
        .transcript
        .pendingQuestions
        .values
        .toList();
    final List<RemoteTurnArtifactsGroup> artifactGroups =
        deriveRemoteTurnArtifacts(transcript: widget.transcript);

    _deriveRowsAndSplit(
      items: items,
      heldApprovals: heldApprovals,
      pendingQuestions: pendingQuestions,
      artifactGroups: artifactGroups,
      revokedNotices: revokedNotices,
    );

    // 只认已排入显示列表的正文、工具和请求；占位、回执、日期和本地回显不算。
    widget.onRowsBuilt?.call(
      widget.transcript,
      _rows.any((row) => switch (row) {
        UserRow() || ToolRow() || ToolGroupRow() || ApprovalRow() ||
        QuestionRow() || ChangeCardRow() || ArtifactRow() => true,
        AssistantRow(:final item) =>
          item.text.isNotEmpty || item.reasoning.isNotEmpty,
        _ => false,
      }),
    );
    final double topChrome = widget.topOverlayInset ?? 0;
    final bool hasHeaderContent =
        widget.transcript.hasMoreHistory || widget.pageReceipt != null;
    if (_rows.isEmpty && !hasHeaderContent) {
      if (topChrome == 0) return _buildEmptyState();
      return Padding(
        padding: EdgeInsets.only(top: topChrome),
        child: _buildEmptyState(),
      );
    }

    final int split = _split;
    final int newCount = remoteStreamUnseenCount(
      items,
      atBottom: _pinned,
      seenNewestSeq: _seenNewestSeq,
    );
    final int waitingCount =
        standaloneApprovals.length + pendingQuestions.length;
    final bool hasFloatingStatus = widget.phase != null;
    _topInset = topChrome +
        (hasFloatingStatus ? kRemoteFloatingStatusBarClearance : AppSpacing.md);

    Widget readingEdges(Widget child) {
      const maskKey = ValueKey<String>('remote-chat-alpha-edge-mask');
      if (widget.topOverlayInset != null) {
        return ChatReadingTopFade(
          maskKey: maskKey,
          recoveryBottom: widget.topFadeRecoveryBottom ?? topChrome,
          treatment: ChatReadingTopTreatment.floatingSeat,
          child: child,
        );
      }
      final opaqueMask = tokens.surfaceBase;
      return ShaderMask(
        key: maskKey,
        blendMode: BlendMode.dstIn,
        shaderCallback: (Rect bounds) {
          final double height = bounds.height <= 0 ? 1.0 : bounds.height;
          final double fadeDp = PartnerChatMetrics.edgeAlphaFadeDp;
          final double topStop = (fadeDp / height).clamp(0.0, 0.2);
          final double dockH = widget.bottomOpaqueDockHeight.clamp(
            0.0,
            height,
          );
          final double bottomFadeStart =
              (height - dockH - fadeDp).clamp(topStop * height, height);
          final double bottomFadeEnd =
              (height - dockH).clamp(bottomFadeStart, height);
          final double bStartStop =
              (bottomFadeStart / height).clamp(topStop, 1.0);
          final double bEndStop =
              (bottomFadeEnd / height).clamp(bStartStop, 1.0);
          return LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: <Color>[
              SemanticColors.transparent,
              opaqueMask,
              opaqueMask,
              SemanticColors.transparent,
              SemanticColors.transparent,
            ],
            stops: <double>[0.0, topStop, bStartStop, bEndStop, 1.0],
          ).createShader(bounds);
        },
        child: child,
      );
    }

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double viewport = constraints.maxHeight;
        if (_lastViewport != null && _lastViewport != viewport && _pinned) {
          _scheduleFollow();
        }
        final double effectiveBottomPad = _kBottomPad + widget.bottomOverlayInset;
        final double anchor = viewport <= 0
            ? 1.0
            : ((viewport - effectiveBottomPad) / viewport).clamp(0.0, 1.0);
        final double anchorPixels = viewport * anchor;
        if (_lastViewport != null && !_pinned && _scroll.hasClients) {
          final double shift = anchorPixels - _anchorPixels;
          if (shift != 0) _scroll.position.correctBy(shift);
        }
        _lastViewport = viewport;
        _anchorPixels = anchorPixels;

        return Stack(
          children: <Widget>[
            readingEdges(
              Listener(
                onPointerDown: (_) {
                  _fingers += 1;
                  _held = true;
                },
                onPointerUp: (_) => _onFingerUp(),
                onPointerCancel: (_) => _onFingerUp(),
                child: NotificationListener<ScrollMetricsNotification>(
                  onNotification: _onMetricsNotification,
                  child: NotificationListener<ScrollNotification>(
                    onNotification: _onScrollNotification,
                    child: CustomScrollView(
                      key: const ValueKey<String>(
                        'remote-chat-center-scroll-view',
                      ),
                      controller: _scroll,
                      physics: _physics,
                      dragStartBehavior: DragStartBehavior.down,
                      scrollBehavior: ScrollConfiguration.of(
                        context,
                      ).copyWith(overscroll: false),
                      center: _centerKey,
                      anchor: anchor,
                      slivers: <Widget>[
                        SliverToBoxAdapter(
                          child: SizedBox(height: _topInset),
                        ),
                        SliverToBoxAdapter(
                          key: _historyKey,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.pageMargin,
                            ),
                            child: Align(
                              alignment: Alignment.topCenter,
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: kRemoteReadingColumnMaxWidth,
                                ),
                                child: RemoteStreamHistoryHeader(
                                  pageReceipt: widget.pageReceipt,
                                  hasMoreHistory:
                                      widget.transcript.hasMoreHistory,
                                  loadingMore: widget.loadingMore,
                                  onRetryPage: widget.onRetryPage,
                                  onLoadMore: widget.onLoadMore,
                                ),
                              ),
                            ),
                          ),
                        ),
                        _historySliver ??= SliverList(
                          key: _beforeKey,
                          delegate: SliverChildBuilderDelegate(
                            (BuildContext ctx, int i) =>
                                _buildRowCached(ctx, split - 1 - i),
                            childCount: split,
                            findChildIndexCallback: (Key key) {
                              final int? i = key is ValueKey<String>
                                  ? _index[key.value]
                                  : null;
                              return i == null || i >= split
                                  ? null
                                  : split - 1 - i;
                            },
                          ),
                        ),
                        SliverList(
                          key: _centerKey,
                          delegate: SliverChildBuilderDelegate(
                            (BuildContext ctx, int i) =>
                                _buildRowCached(ctx, split + i, slot: i),
                            childCount: _rows.length - split,
                            findChildIndexCallback: (Key key) {
                              final int? i = key is ValueKey<String>
                                  ? _index[key.value]
                                  : null;
                              return i == null || i < split ? null : i - split;
                            },
                          ),
                        ),
                        SliverToBoxAdapter(
                          child: SizedBox(height: effectiveBottomPad),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            // 浮层状态条置于顶部 ShaderMask 外层，保持 100% 清晰不被渐隐遮罩吃掉。
            if (hasFloatingStatus)
              Positioned(
                top: topChrome + AppSpacing.sm,
                left: AppSpacing.pageMargin,
                right: AppSpacing.pageMargin,
                child: KeyedSubtree(
                  key: const ValueKey<String>('remote-chat-floating-status-bar'),
                  child: RemoteStreamStatusBar(
                    phase: widget.phase!,
                    detail: widget.streamDetail,
                    onOpenLinkDetails: widget.onOpenLinkDetails,
                    onRetry: widget.onRetryStream,
                    onCancelConnect: widget.onCancelConnect,
                  ),
                ),
              ),
            Positioned(
              right: AppSpacing.pageMargin,
              bottom:
                  PartnerChatMetrics.scrollToBottomGap +
                  widget.bottomOverlayInset,
              child: ValueListenableBuilder<bool>(
                valueListenable: _showJump,
                builder: (BuildContext context, bool visible, Widget? _) {
                  if (!visible) return const SizedBox.shrink();
                  return _ScrollToBottomButton(
                    newCount: newCount,
                    waitingCount: waitingCount,
                    onTap: _scrollToBottom,
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The transient return-to-bottom control owns this one approved elevation recipe.
Decoration _remoteScrollControlDecoration(
  BuildContext context,
  PartnerTokenColors tokens,
) =>
    smoothDecoration(
      color: AppElevation.floatingControlFill(context, tokens),
      radius: context.shape.scrollButtonPebble,
      shadows: AppElevation.floatingControl(context),
      borderColor: context.isDarkMode
          ? tokens.glassOverlayBorder
          : tokens.dividerLine,
      borderWidth: AppSpacing.dividerWidth,
    );
