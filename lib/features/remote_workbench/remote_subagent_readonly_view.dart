/// 子代理只读视图（契约 08 §8.17.1 L2 下钻页）：
/// - 顶栏返回 + 「子代理名 · 父会话名」；
/// - 顶部常驻提示「只读 · 从父会话下发指示」；
/// - 正文两段：上方元信息卡，下方按子代理自己的会话 id 订阅的只读对话流；
/// - 按 id 订阅拿不到内容时不拿父会话兜底：3 秒无事件或订阅失败即降级为诚实说明；
/// - 不接输入栏，不给审批/答问/分支/引导任何入口（契约 08 §8.17.6）。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_card.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_top_bar.dart';
import 'remote_message_stream.dart' show RemoteMessageStream;
import 'remote_workbench_models.dart';
import 'stream/remote_stream_empty_and_headers.dart' show formatRemoteTimeDivider;

import 'package:dshpartner/core/theme/app_icons.dart';

/// 耗时的人话文案：不足 1 分钟给秒，分钟档给「X 分 Y 秒」，小时档给「X 小时 Y 分」。
///
/// 列表行与信息卡共用这一处，页面上不出现「25m0s」这类机器口径。
String formatRemoteSubagentElapsed(Duration duration) {
  if (duration.isNegative) return '0 秒';
  final int seconds = duration.inSeconds;
  if (seconds < 60) return '$seconds 秒';
  final int minutes = duration.inMinutes;
  if (minutes < 60) {
    final int restSeconds = seconds % 60;
    return '$minutes 分 $restSeconds 秒';
  }
  final int hours = minutes ~/ 60;
  final int restMinutes = minutes % 60;
  return '$hours 小时 $restMinutes 分';
}

/// 子代理模式的人话说明。
String formatRemoteSubagentMode(SubagentMode mode) {
  switch (mode) {
    case SubagentMode.continuable:
      return '可续对话';
    case SubagentMode.oneShot:
      return '一次性';
    case SubagentMode.external:
      return '外部执行';
    case SubagentMode.unknown:
      return '子任务';
  }
}

/// 信息卡里标签列的固定宽度：给四字标签留足位，长标签不挤压取值。
const double _rowLabelWidth = 72;

/// 空流判定窗：订阅后这么久还没有任何事件，就切到降级态。
const Duration _subagentStreamEmptyWait = Duration(seconds: 3);

/// 只读流的说明：既挡住输入，也说明为什么不能在这里操作。
const String _subagentReadOnlyReason = '子代理会话只读，不能输入或操作';

/// 子代理只读视图：看子代理自己的运行情况与对话，不能对它说话。
class RemoteSubagentReadonlyView extends StatefulWidget {
  const RemoteSubagentReadonlyView({
    super.key,
    required this.gateway,
    required this.parentSessionId,
    required this.entry,
    this.parentSessionTitle,
  });

  /// 远控网关；本页只读调用。
  final RemoteWorkbenchGateway gateway;

  /// 父会话 id，仅用于标题归属描述，绝不用于订阅对话流。
  final String parentSessionId;

  /// 父会话标题；为空时归属处退化为「父会话 + 短 id」。
  final String? parentSessionTitle;

  /// 子代理目录条目。
  final SubagentCatalogEntry entry;

  @override
  State<RemoteSubagentReadonlyView> createState() =>
      _RemoteSubagentReadonlyViewState();
}

class _RemoteSubagentReadonlyViewState
    extends State<RemoteSubagentReadonlyView> {
  SubagentTiming? _timing;

  /// 只读转录：只折叠子代理自己的会话流事件。
  final ChatTranscript _transcript = ChatTranscript();
  StreamSubscription<DshEvent>? _streamSub;
  Timer? _emptyTimer;
  bool _receivedEvent = false;
  int _revision = 0;
  String? _downgradeReason;

  @override
  void initState() {
    super.initState();
    unawaited(_loadTiming());
    _subscribeSubagentStream();
  }

  /// 按子代理自己的会话 id 订阅。绝不传 parentSessionId 兜底，
  /// 宁可降级也不把父会话的对话冒充成子代理的过程记录。
  void _subscribeSubagentStream() {
    StreamSubscription<DshEvent> sub;
    try {
      sub = widget.gateway.watchSession(widget.entry.id).listen(
        (DshEvent event) {
          // 身份核对：远端若把子代理会话解析到别的会话（实测 mock 现场会
          // 直接回父会话的流），宁可降级也不能把别人的对话当子代理过程记录。
          final String eventSession = event is SessionSnapshotEvent
              ? event.sessionId.trim()
              : '';
          if (eventSession.isNotEmpty && eventSession != widget.entry.id) {
            _emptyTimer?.cancel();
            unawaited(_streamSub?.cancel() ?? Future<void>.value());
            _streamSub = null;
            if (!mounted) return;
            setState(() {
              _downgradeReason = '远端把该子代理会话解析到了别的会话';
            });
            return;
          }
          _emptyTimer?.cancel();
          _receivedEvent = true;
          _revision++;
          _transcript.apply(event);
          if (mounted) setState(() {});
        },
        onError: (Object error, StackTrace stack) {
          _emptyTimer?.cancel();
          if (!mounted) return;
          setState(() {
            _downgradeReason = '订阅失败';
          });
        },
        onDone: () {
          _emptyTimer?.cancel();
          if (!mounted || _receivedEvent || _downgradeReason != null) return;
          setState(() {
            _downgradeReason = '远端返回空流';
          });
        },
      );
    } on Object {
      if (mounted) {
        setState(() {
          _downgradeReason = '订阅失败';
        });
      }
      return;
    }
    _streamSub = sub;
    _emptyTimer = Timer(_subagentStreamEmptyWait, () {
      if (!mounted || _receivedEvent || _downgradeReason != null) return;
      setState(() {
        _downgradeReason = '远端返回空流';
      });
    });
  }

  @override
  void dispose() {
    _emptyTimer?.cancel();
    final StreamSubscription<DshEvent>? sub = _streamSub;
    _streamSub = null;
    if (sub != null) unawaited(sub.cancel());
    super.dispose();
  }

  /// 读一次子代理自己的耗时投影；读不到就留空，不影响其余信息展示。
  Future<void> _loadTiming() async {
    SubagentTiming? timing;
    try {
      final SessionProjections? projections = await widget.gateway
          .loadSessionProjections(widget.entry.id);
      timing = SubagentTiming.fromJson(projections?.values['subagentTiming']);
    } on Object {
      timing = null;
    }
    if (!mounted) return;
    setState(() {
      _timing = timing;
    });
  }

  /// 归属描述：父会话标题优先，缺失时给「父会话 + 短 id」。
  String get _parentDescriptor {
    final String title = (widget.parentSessionTitle ?? '').trim();
    if (title.isNotEmpty) return title;
    final String id = widget.parentSessionId;
    final String shortId = id.length <= 8 ? id : id.substring(id.length - 8);
    return '父会话 $shortId';
  }

  /// 运行中判定：目录自带的历史提示优先，缺失时看子代理是否还有活跃轮次。
  bool get _running {
    final bool? hint = widget.entry.running;
    if (hint != null) return hint;
    return _timing?.activeSince != null;
  }

  /// 累计耗时文本；投影读不到时退化为「自创建起的时长」。
  String? get _elapsedText {
    final SubagentTiming? timing = _timing;
    if (timing != null) return formatRemoteSubagentElapsed(timing.total);
    final DateTime? createdAt = widget.entry.createdAt;
    if (createdAt == null) return null;
    final Duration age = DateTime.now().difference(createdAt);
    if (age.isNegative) return null;
    return formatRemoteSubagentElapsed(age);
  }

  /// 子代理会话 id 尾 8 位：够认人，又不把整条 id 铺满屏幕。
  /// 截断时前面缀省略号，免得读者把后 8 位误当完整 id。
  String get _shortId {
    final String id = widget.entry.id;
    return id.length <= 8 ? id : '…${id.substring(id.length - 8)}';
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String label = widget.entry.label ?? widget.entry.id;
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '$label · $_parentDescriptor',
            leading: AppTopBarButton.back(context),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
              vertical: AppSpacing.xs,
            ),
            color: tokens.surfaceCard,
            child: Row(
              children: <Widget>[
                Icon(
                  AppIcons.observation,
                  size: AppIconSize.sm,
                  color: tokens.textSecondary,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    '只读 · 从父会话下发指示',
                    style: TextStyle(
                      fontSize: PartnerTypography.caption,
                      color: tokens.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(child: _buildBody(context)),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String? elapsed = _elapsedText;
    final DateTime? createdAt = widget.entry.createdAt;
    final List<({String label, String value})> rows =
        <({String label, String value})>[
          (label: '模式', value: formatRemoteSubagentMode(widget.entry.mode)),
          (
            label: '起始时间',
            value: createdAt == null
                ? '未知'
                : formatRemoteTimeDivider(createdAt, now: DateTime.now()),
          ),
          (label: '耗时', value: elapsed ?? '未知'),
          (label: '当前状态', value: _running ? '运行中' : '已结束'),
          (label: '子代理会话', value: _shortId),
        ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.md,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppCard(
            inset: AppCardInset.standard,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (final ({String label, String value}) row in rows) ...<Widget>[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      SizedBox(
                        width: _rowLabelWidth,
                        child: Text(
                          row.label,
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          row.value,
                          style: TextStyle(
                            fontSize: PartnerTypography.bodyMedium,
                            color: tokens.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (row != rows.last) const SizedBox(height: AppSpacing.sm),
                ],
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          Text(
            '只读对话流',
            style: TextStyle(
              fontSize: PartnerTypography.label,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Expanded(child: _buildReadOnlyStream(context)),
        ],
      ),
    );
  }

  /// 三段态：降级说明 / 等待首帧 / 只读对话流。
  Widget _buildReadOnlyStream(BuildContext context) {
    final String? reason = _downgradeReason;
    if (reason != null) {
      return SingleChildScrollView(
        child: AppEmptyState(
          size: EmptyStateSize.section,
          icon: AppIcons.observation,
          title: '子代理过程记录暂不可读',
          description:
              '这个子代理自己的对话记录本机暂时读不到（远端还没开放按子代理寻址读取会话流），'
              '这里只展示它的身份与运行情况。要让它做事，请在父会话里给它下发指示。'
              '\n具体原因：$reason。',
        ),
      );
    }
    if (!_receivedEvent) {
      return const Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: AppIconSize.sm,
              height: AppIconSize.sm,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: AppSpacing.sm),
            Text('正在读取子代理对话流…'),
          ],
        ),
      );
    }
    // 换 key 强制消息流重建行缓存：转录是原地变更的同一个实例。
    return RemoteMessageStream(
      key: ValueKey<int>(_revision),
      sessionId: widget.entry.id,
      transcript: _transcript,
      feedbackByMessageId: const <String, MessageFeedback>{},
      loadingMore: false,
      onLoadMore: () async {},
      onDecideApproval: (
        ApprovalRequest request,
        ApprovalDecision decision,
      ) async {},
      onAnswerQuestion: (
        UserQuestionRequest request,
        List<QuestionAnswer> answers,
      ) async {},
      onRejectQuestion: (UserQuestionRequest request) async {},
      onToggleFeedback: (String messageId, FeedbackRating rating) async {},
      onForkFromSeq: (int seq) async {},
      onSteerPending: (String itemId) async {},
      onRemovePending: (String itemId) async {},
      readOnlyReason: _subagentReadOnlyReason,
      // 不接 composer；下列入口全部留空，只保留「复制」这一项行内动作。
      onRegenerate: null,
      onQuote: null,
      onRetryStream: null,
      onCancelConnect: null,
      onFillGap: null,
      onRetryPage: null,
      onRetrySend: null,
      onSwitchReplyVersion: null,
      onExpandTruncatedTool: null,
      onOpenFilePreview: null,
      verifyBarePath: null,
      versionSelectionFor: null,
      imageLoader: null,
    );
  }
}
