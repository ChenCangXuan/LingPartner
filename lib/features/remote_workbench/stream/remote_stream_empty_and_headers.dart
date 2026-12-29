/// 远控电脑对话流的首屏引导态、加载态、断流态、历史加载头、日期分割、回合脚注与状态条。
library;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_chat_metrics.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_card.dart';
import '../models/remote_session_summary.dart';
import 'remote_stream_row_builder.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';
const List<String> _kWeekdayNames = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];

String _twoDigits(int value) => value < 10 ? '0$value' : '$value';

/// 日期分隔文案：今天时分 / 昨天时分 / 一周内周几 / 更早按月日。
String formatRemoteTimeDivider(DateTime time, {required DateTime now}) {
  final DateTime day = DateTime(time.year, time.month, time.day);
  final DateTime today = DateTime(now.year, now.month, now.day);
  final int diff = today.difference(day).inDays;
  final String clock = '${_twoDigits(time.hour)}:${_twoDigits(time.minute)}';
  if (diff == 0) {
    return '今天 $clock';
  }
  if (diff == 1) {
    return '昨天 $clock';
  }
  if (diff > 1 && diff < 7) {
    return '${_kWeekdayNames[time.weekday - 1]} $clock';
  }
  return '${time.month}月${time.day}日 $clock';
}

/// 句子是否含中文（英文原文只作次要细节，不上主行）。
bool hasRemoteCjk(String text) => RegExp(r'[\u4e00-\u9fff]').hasMatch(text);

/// 把宿主英文系统串翻成人话；未命中时原样返回（由调用方决定是否降级成次要细节）。
String localizeRemoteSystemText(String raw) {
  final String text = raw.trim();
  if (text.isEmpty) return raw;
  if (text == 'The remote Harness stream failed.') return '电脑端的消息流中断了';
  if (text.startsWith('Remote stream transfer failed')) return '消息传输中断了';
  if (text == 'Too many Harness Remote streams are open.') {
    return '电脑端同时打开的消息流太多了';
  }
  if (text.startsWith('The stream ') &&
      text.contains('is not available over ds-harness-remote.')) {
    return '这个功能当前不可用';
  }
  return raw;
}

/// 系统事件（停止 / 失败 / 重试 / 中断 / 输出上限）的中文短句。
String remoteNoticeLabel(NoticeChatItem item) {
  final String raw = item.text.trim();
  final String localized = localizeRemoteSystemText(raw);
  // 已能翻成中文的英文原句直接上主行；已是中文的保留原话，不硬套模板。
  if (localized != raw) return localized;
  // 空文本与没命中词表的英文都退到按 kind 出的中文短句，英文原文只进次要细节。
  if (hasRemoteCjk(raw)) return raw;
  return switch (item.kind) {
    'aborted' => '已停止',
    'error' => '本轮失败',
    'max-tokens' => '输出达到上限',
    'blocked' => '本轮被拦截',
    'interrupted' => '电脑重启，本轮中断',
    'retry' => '正在重试模型请求',
    _ => '这一轮出了点问题',
  };
}

/// 系统事件里「次要细节」的取值：没有增量时返回空串，英文原文只进 Tooltip。
String remoteNoticeDetail(NoticeChatItem item) {
  final String raw = item.text.trim();
  if (raw.isEmpty) return '';
  final String label = remoteNoticeLabel(item);
  if (raw == label) return '';
  final String localized = localizeRemoteSystemText(raw);
  if (localized != raw && localized != label) return localized;
  return raw;
}

/// 顶部历史分页头：翻页失败回执 / 加载更早 / 已到最早。
class RemoteStreamHistoryHeader extends StatelessWidget {
  const RemoteStreamHistoryHeader({
    super.key,
    required this.pageReceipt,
    required this.hasMoreHistory,
    required this.loadingMore,
    required this.onRetryPage,
    required this.onLoadMore,
  });

  final String? pageReceipt;
  final bool hasMoreHistory;
  final bool loadingMore;
  final VoidCallback? onRetryPage;
  final Future<void> Function() onLoadMore;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    if (pageReceipt != null) {
      return Row(
        children: <Widget>[
          ExcludeSemantics(
            child: Icon(
              AppIcons.cloudOff,
              size: AppIconSize.xs,
              color: SemanticColors.errorOf(context),
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              pageReceipt!,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: SemanticColors.errorOf(context),
              ),
            ),
          ),
          AppButton(
            label: '重试',
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: onRetryPage,
          ),
        ],
      );
    }
    if (hasMoreHistory) {
      return Center(
        child: loadingMore
            ? Text(
                '正在加载更早消息…',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textTertiary,
                ),
              )
            : AppButton(
                label: '加载更早消息',
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                onPressed: onLoadMore,
              ),
      );
    }
    return Center(
      child: Text(
        '已到最早',
        style: TextStyle(
          fontSize: PartnerTypography.caption,
          color: tokens.textTertiary,
        ),
      ),
    );
  }
}

/// 空会话首屏引导态。
class RemoteStreamFirstPromptState extends StatelessWidget {
  const RemoteStreamFirstPromptState({super.key});

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xxl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ExcludeSemantics(
              child: Icon(
                AppIcons.workspaceTerminal,
                size: AppIconSize.xxl,
                color: tokens.textTertiary,
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              '直接向电脑发送你的第一条指令',
              style: TextStyle(
                fontSize: PartnerTypography.bodyMedium,
                color: tokens.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              '支持 @ 引用电脑工作区文件、/ 执行斜杠指令与实时查看工具执行',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 连接/拉取首屏时的骨架占位态。
class RemoteStreamLoadingState extends StatelessWidget {
  const RemoteStreamLoadingState({
    super.key,
    required this.phase,
    required this.detail,
    required this.onOpenLinkDetails,
    required this.onRetry,
    required this.onCancelConnect,
  });

  final RemoteStreamPhase phase;
  final String? detail;
  final VoidCallback? onOpenLinkDetails;
  final VoidCallback? onRetry;
  final VoidCallback? onCancelConnect;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final TextStyle body = PartnerTypography.chatBody(tokens);
    final double lineHeight = body.fontSize! * AppSpacing.textLineHeightRelaxed;
    final double rowHeight = lineHeight + PartnerChatMetrics.bubblePadV * 2;
    const List<double> widthFactors = <double>[0.62, 0.84, 0.46];
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.none,
          ),
          child: RemoteStreamStatusBar(
            phase: phase,
            detail: detail,
            onOpenLinkDetails: onOpenLinkDetails,
            onRetry: onRetry,
            onCancelConnect: onCancelConnect,
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.md,
              AppSpacing.pageMargin,
              AppSpacing.lg,
            ),
            itemCount: widthFactors.length,
            itemBuilder: (BuildContext context, int index) {
              return Padding(
                padding: const EdgeInsets.only(
                  bottom: PartnerChatMetrics.remoteTurnItemGap,
                ),
                child: Container(
                  height: rowHeight,
                  padding: const EdgeInsets.symmetric(
                    horizontal: PartnerChatMetrics.bubblePadH,
                    vertical: PartnerChatMetrics.bubblePadV,
                  ),
                  decoration: smoothDecoration(
                    color: tokens.surfaceCard,
                    radius: PartnerChatMetrics.bubbleRadius,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: widthFactors[index],
                      child: Container(
                        height: lineHeight,
                        decoration: smoothDecoration(
                          color: tokens.dividerSubtle,
                          radius: PartnerChatMetrics.bubbleRadius / 2,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// 空会话断流错误态。
class RemoteStreamBrokenState extends StatelessWidget {
  const RemoteStreamBrokenState({
    super.key,
    required this.phase,
    required this.detail,
    required this.onOpenLinkDetails,
    required this.onRetry,
    required this.onCancelConnect,
  });

  final RemoteStreamPhase phase;
  final String? detail;
  final VoidCallback? onOpenLinkDetails;
  final VoidCallback? onRetry;
  final VoidCallback? onCancelConnect;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.none,
          ),
          child: RemoteStreamStatusBar(
            phase: phase,
            detail: detail,
            onOpenLinkDetails: onOpenLinkDetails,
            onRetry: onRetry,
            onCancelConnect: onCancelConnect,
          ),
        ),
        Expanded(
          child: Center(
            child: AppCard(
              nesting: AppCardNesting.leaf,
              inset: AppCardInset.standard,
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xxl),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    ExcludeSemantics(
                      child: Icon(
                        AppIcons.cloudOff,
                        size: AppIconSize.xl,
                        color: SemanticColors.errorOf(context),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    Text(
                      '读取失败',
                      style: TextStyle(
                        fontSize: PartnerTypography.bodyMedium,
                        color: tokens.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      '暂时收不到新消息，已显示最后读到的内容',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        color: tokens.textSecondary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.md),
                    AppButton(
                      label: '重试',
                      variant: AppButtonVariant.primary,
                      size: AppButtonSize.small,
                      icon: AppIcons.refresh,
                      onPressed: onRetry,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 日期分隔：只在已落库的轮次之间出现，流式草稿不给日期锚点。
class RemoteDateDivider extends StatelessWidget {
  const RemoteDateDivider({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Row(
      children: <Widget>[
        Expanded(
          child: Divider(
            color: tokens.dividerLine,
            height: AppSpacing.hairline,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
          child: Text(
            label,
            style: TextStyle(
              fontSize: PartnerTypography.label,
              color: tokens.textTertiary,
            ),
          ),
        ),
        Expanded(
          child: Divider(
            color: tokens.dividerLine,
            height: AppSpacing.hairline,
          ),
        ),
      ],
    );
  }
}

/// 回合脚注：第 N 轮 · 模型 · 用时。
class RemoteTurnFootnote extends StatelessWidget {
  const RemoteTurnFootnote({super.key, required this.data});

  final RemoteFootnoteData data;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<String> parts = <String>[
      '第 ${data.turn} 轮',
      if (data.model != null && data.model!.isNotEmpty) data.model!,
      if (data.duration != null) '用时 ${_formatFootnoteDuration(data.duration!)}',
    ];
    return Align(
      alignment: Alignment.centerLeft,
      child: Text(
        parts.join(' · '),
        style: TextStyle(
          fontSize: PartnerTypography.label,
          color: tokens.textTertiary,
        ),
      ),
    );
  }
}

String _formatFootnoteDuration(Duration d) {
  if (d.inSeconds < 60) return '${d.inSeconds} 秒';
  final int minutes = d.inMinutes;
  final int seconds = d.inSeconds % 60;
  return seconds == 0 ? '$minutes 分' : '$minutes 分 $seconds 秒';
}

/// 七态连接状态条（沿用 W2 文案与动作映射）。
class RemoteStreamStatusBar extends StatelessWidget {
  const RemoteStreamStatusBar({
    super.key,
    required this.phase,
    required this.detail,
    required this.onOpenLinkDetails,
    required this.onRetry,
    required this.onCancelConnect,
  });

  final RemoteStreamPhase phase;
  final String? detail;
  final VoidCallback? onOpenLinkDetails;
  final VoidCallback? onRetry;
  final VoidCallback? onCancelConnect;

  Color _phaseColor(BuildContext context, PartnerTokenColors tokens) {
    return switch (phase) {
      RemoteStreamPhase.connecting ||
      RemoteStreamPhase.loading => tokens.primary,
      RemoteStreamPhase.streamBroken ||
      RemoteStreamPhase.offlineCache => SemanticColors.errorOf(context),
      RemoteStreamPhase.reconnecting ||
      RemoteStreamPhase.stopping ||
      RemoteStreamPhase.backoff => SemanticColors.warningOf(context),
    };
  }

  VoidCallback? _action() {
    return switch (phase) {
      RemoteStreamPhase.connecting => onCancelConnect,
      RemoteStreamPhase.streamBroken ||
      RemoteStreamPhase.offlineCache ||
      RemoteStreamPhase.backoff => onRetry,
      _ => onOpenLinkDetails,
    };
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String? action = formatRemoteStreamPhaseAction(phase);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.s1_5,
      ),
      decoration: smoothDecoration(
        color: tokens.surfaceCard,
        radius: context.shape.listItemRadius,
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: AppSpacing.sm,
            height: AppSpacing.sm,
            decoration: BoxDecoration(
              color: _phaseColor(context, tokens),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Row(
              children: <Widget>[
                Text(
                  formatRemoteStreamPhase(phase),
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    detail ?? formatRemoteStreamPhaseDetail(phase),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: PartnerTypography.caption,
                      color: tokens.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (action != null)
            AppButton(
              label: action,
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              onPressed: _action(),
            ),
        ],
      ),
    );
  }
}
