/// 会话轨迹单步钻取页（V1.1-W4 会话详情整体重做）。
///
/// 展示一次模型请求或工具调用的时间、名称、首字与解码时延、输入输出摘要、错误与耗时。
/// 字段全部来自 packages/dsh_client/lib/src/transcript.dart::TraceSpan，不新增端点。
///
/// 契约依据：docs/spec/08-界面与在场.md §8.17.6（轨迹可下钻单步）。
/// 实施依据：AgentTasks/2026/1128_2311_远控工作台对标重构/计划_W4_详情与工具箱.md §3。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_top_bar.dart';
import 'remote_detail_widgets.dart';
import 'models/remote_diff_models.dart';
import 'models/remote_file_preview_request.dart';
import 'models/remote_turn_artifacts.dart';
import 'remote_long_text_page.dart';
import 'stream/remote_message_selection.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 轨迹单步在详情页的类型别名（真实类型来自 dsh_client）。
typedef RemoteTraceSpan = TraceSpan;

/// 模型段落的时延与用量快照。
class ModelSegment {
  const ModelSegment({
    required this.firstToken,
    required this.lastToken,
    required this.ttft,
    required this.decoding,
    this.provider,
    this.model,
    this.usage,
  });

  /// 首个输出 token 的时刻。
  final DateTime? firstToken;

  /// 末个输出 token 的时刻。
  final DateTime? lastToken;

  /// 首字时延。
  final Duration? ttft;

  /// 解码时延。
  final Duration? decoding;

  /// 供应商。
  final String? provider;

  /// 模型标识。
  final String? model;

  /// 该步用量。
  final TokenUsage? usage;

  /// 由轨迹单步派生模型段落。
  factory ModelSegment.fromSpan(RemoteTraceSpan span) => ModelSegment(
    firstToken: span.firstToken,
    lastToken: span.lastToken,
    ttft: span.ttft,
    decoding: span.decoding,
    provider: span.provider,
    model: span.model,
    usage: span.usage,
  );
}

/// 会话轨迹单步钻取页。
class RemoteStepDetailPage extends StatelessWidget {
  const RemoteStepDetailPage({
    super.key,
    required this.span,
    required this.modelSegment,
    this.sessionId = '',
    this.hostId = '',
    this.cwd,
    this.onOpenFilePreview,
    this.onQuote,
    this.workbenchRoute,
  });

  /// 被钻取的轨迹单步。
  final RemoteTraceSpan span;

  /// 模型段落信息；工具、审批、提问等非模型步为 null。
  final ModelSegment? modelSegment;

  final String sessionId;
  final String hostId;
  final String? cwd;
  final RemoteOpenFilePreview? onOpenFilePreview;

  /// 子页「引用」回传工作台回调（搭配 [workbenchRoute] 自动 `popUntil` 退回工作台并插入芯片）。
  final ValueChanged<String>? onQuote;
  final Route<dynamic>? workbenchRoute;

  static String _formatClock(DateTime? time) {
    if (time == null) return '—';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  }

  static String _formatDuration(Duration? d) {
    if (d == null) return '—';
    if (d.inMilliseconds < 1000) return '${d.inMilliseconds}ms';
    return '${(d.inMilliseconds / 1000).toStringAsFixed(1)}s';
  }

  static String _stepName(RemoteTraceSpan span) {
    return switch (span.kind) {
      TraceKind.model => '模型推理${span.model == null ? '' : ' · ${span.model}'}',
      TraceKind.tool => span.toolName ?? '工具执行',
      TraceKind.approval => '等待执行确认',
      TraceKind.question => '等待补充回答',
    };
  }

  static String _outputSummary(RemoteTraceSpan span) {
    final List<String> parts = <String>[];
    if (span.hasText) parts.add('含文本回复');
    if (span.hasReasoning) parts.add('含思考过程');
    if (span.outcome != null) parts.add('审批结果 ${span.outcome!.name}');
    if (parts.isEmpty) return '本步无可见输出';
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteTraceSpan s = span;
    final ModelSegment? model = modelSegment;
    final String? provider = model?.provider;
    final String? modelName = model?.model;
    final TokenUsage? stepUsage = model?.usage;
    final String inputText = s.arguments ?? '';
    final String? errorText = _errorText(s);
    final RemoteOpenFilePreview? effectiveOpener =
        onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    final String? targetPath = extractRemoteToolTargetPath(
      arguments: inputText,
      cwd: cwd,
    );
    void openPreview() {
      if (targetPath == null || effectiveOpener == null) return;
      unawaited(
        effectiveOpener(
          context,
          RemoteFilePreviewRequest(
            sessionId: sessionId,
            hostId: hostId,
            path: targetPath,
            displayName: remoteArtifactBaseName(targetPath),
            label: remoteArtifactBaseName(targetPath),
            mimeType: remoteArtifactMimeOf(targetPath),
          ),
        ),
      );
    }

    final ValueChanged<String>? quoteAndPop = onQuote == null
        ? null
        : (String selected) => quoteFromRemoteSubpageAndPopToWorkbench(
            context,
            text: selected,
            onQuote: onQuote!,
            workbenchRoute: workbenchRoute,
          );
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '单步详情',
            leading: AppTopBarButton.back(context),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              if (targetPath != null && effectiveOpener != null)
                AppOverflowMenuItem(
                  icon: AppIcons.observation,
                  label: '预览文件',
                  onTap: openPreview,
                ),
              if (quoteAndPop != null && inputText.trim().isNotEmpty)
                AppOverflowMenuItem(
                  icon: AppIcons.quote,
                  label: '引用输入参数',
                  onTap: () => quoteAndPop(inputText),
                ),
              AppOverflowMenuItem(
                icon: AppIcons.copy,
                label: '复制正文',
                onTap: () => _copyBody(context),
              ),
            ],
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                AppSpacing.xs,
                AppSpacing.pageMargin,
                AppSpacing.xl,
              ),
              children: <Widget>[
                RemotePaperItem(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              _stepName(s),
                              style: TextStyle(
                                fontSize: PartnerTypography.titleMedium,
                                fontWeight: FontWeight.w600,
                                color: tokens.textPrimary,
                              ),
                            ),
                          ),
                          if (targetPath != null && effectiveOpener != null)
                            AppButton(
                              key: const ValueKey<String>(
                                'remote.step.detail.preview',
                              ),
                              label: '预览',
                              icon: AppIcons.observation,
                              variant: AppButtonVariant.text,
                              size: AppButtonSize.small,
                              onPressed: openPreview,
                            ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.md),
                      _DetailRow(
                        label: '单步时间',
                        value: s.open
                            ? '${_formatClock(s.start)} 起 · 进行中'
                            : '${_formatClock(s.start)} — ${_formatClock(s.end)}',
                      ),
                      _DetailRow(
                        label: '耗时',
                        value: s.open ? '进行中' : _formatDuration(s.duration),
                      ),
                      if (model != null && model.ttft != null)
                        _DetailRow(
                          label: '首字时延',
                          value: _formatDuration(model.ttft),
                        ),
                      if (model != null && model.decoding != null)
                        _DetailRow(
                          label: '解码时延',
                          value: _formatDuration(model.decoding),
                        ),
                      if (provider != null)
                        _DetailRow(label: '供应商', value: provider),
                      if (modelName != null)
                        _DetailRow(label: '模型', value: modelName),
                      if (stepUsage != null)
                        _DetailRow(
                          label: '用量',
                          value:
                              '输入 ${stepUsage.inputTokens} · 输出 ${stepUsage.outputTokens}',
                        ),
                    ],
                  ),
                ),
                RemotePaperItem(
                  divided: true,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '输入摘要',
                        style: TextStyle(
                          fontSize: PartnerTypography.bodyMedium,
                          fontWeight: FontWeight.w600,
                          color: tokens.textPrimary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      RemoteMessageSelection(
                        text: inputText.isEmpty
                            ? (s.kind == TraceKind.model
                                  ? '模型步无工具参数'
                                  : '本步无输入参数')
                            : inputText,
                        onQuote: quoteAndPop,
                        child: Text(
                          inputText.isEmpty
                              ? (s.kind == TraceKind.model
                                    ? '模型步无工具参数'
                                    : '本步无输入参数')
                              : inputText,
                          maxLines: 6,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: PartnerTypography.fontFamilyMono,
                            fontSize: PartnerTypography.caption,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ),
                      if (inputText.length > 240) ...<Widget>[
                        const SizedBox(height: AppSpacing.sm),
                        AppButton(
                          label: '查看全文',
                          icon: AppIcons.fileText,
                          variant: AppButtonVariant.text,
                          size: AppButtonSize.small,
                          onPressed: () => openRemoteLongText(
                            context,
                            title: '输入参数',
                            text: inputText,
                            monospace: true,
                            onQuote: onQuote,
                            workbenchRoute: workbenchRoute,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                RemotePaperItem(
                  divided: true,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '输出摘要',
                        style: TextStyle(
                          fontSize: PartnerTypography.bodyMedium,
                          fontWeight: FontWeight.w600,
                          color: tokens.textPrimary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      RemoteMessageSelection(
                        text: _outputSummary(s),
                        onQuote: quoteAndPop,
                        child: Text(
                          _outputSummary(s),
                          style: TextStyle(
                            fontSize: PartnerTypography.bodySmall,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (errorText != null) ...<Widget>[
                  RemotePaperItem(
                    divided: true,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Icon(
                              AppIcons.error,
                              size: AppIconSize.sm,
                              color: context.colorScheme.error,
                            ),
                            const SizedBox(width: AppSpacing.xs),
                            Text(
                              '错误',
                              style: TextStyle(
                                fontSize: PartnerTypography.bodyMedium,
                                fontWeight: FontWeight.w600,
                                color: context.colorScheme.error,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        RemoteMessageSelection(
                          text: errorText,
                          onQuote: quoteAndPop,
                          child: Text(
                            errorText,
                            style: TextStyle(
                              fontSize: PartnerTypography.bodySmall,
                              color: context.colorScheme.error,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String? _errorText(RemoteTraceSpan s) {
    final List<String> parts = <String>[];
    if (s.failed) parts.add('本步执行失败');
    if (s.interrupted) parts.add('本步被中断');
    if (s.retryFailures.isNotEmpty) {
      parts.add('重试失败：${s.retryFailures.join('；')}');
    }
    if (parts.isEmpty) return null;
    return parts.join(' · ');
  }

  Future<void> _copyBody(BuildContext context) async {
    final RemoteTraceSpan s = span;
    final ModelSegment? model = modelSegment;
    final String inputText = (s.arguments ?? '').trim();
    final String? errorText = _errorText(s);
    final StringBuffer buf = StringBuffer()
      ..writeln(_stepName(s))
      ..writeln(
        '单步时间：${s.open ? '${_formatClock(s.start)} 起 · 进行中' : '${_formatClock(s.start)} — ${_formatClock(s.end)}'}',
      )
      ..writeln('耗时：${s.open ? '进行中' : _formatDuration(s.duration)}');
    if (model?.provider != null) {
      buf.writeln('供应商：${model!.provider}');
    }
    if (model?.model != null) {
      buf.writeln('模型：${model!.model}');
    }
    if (inputText.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('输入参数：')
        ..writeln(inputText);
    }
    buf
      ..writeln()
      ..writeln('输出摘要：${_outputSummary(s)}');
    if (errorText != null) {
      buf.writeln('错误：$errorText');
    }
    await Clipboard.setData(ClipboardData(text: buf.toString().trim()));
    if (!context.mounted) return;
    AppToast.show(context, message: '已复制正文', type: ToastType.success);
  }
}

/// 概要行：左标签右取值。
class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: AppSpacing.space12 + AppSpacing.xl,
            child: Text(
              label,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textTertiary,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
