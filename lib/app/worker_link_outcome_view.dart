/// 旧链接解析结果（多义候选 / 未找到 / 无权限）与过期提示的共用视图。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/semantic_colors.dart';
import '../core/work/work_types.dart' show WorkKey;
import '../worker/work_query.dart'
    show WorkDetailResult, WorkDetailSnapshot, WorkDetailState;
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_error_state.dart';
import '../widgets/common/app_info_pill.dart';
import '../widgets/common/app_top_bar.dart';
import 'worker_link_resolver.dart';

/// 旧链接解析后的页面主体：候选可点、未找到可重试/回列表、无权限不泄露标题。
class WorkerLinkOutcomeView extends StatelessWidget {
  const WorkerLinkOutcomeView({
    super.key,
    required this.resolution,
    required this.onRetry,
    required this.onBack,
    required this.onSelectCandidate,
  });

  final WorkerLinkResolution resolution;
  final VoidCallback onRetry;
  final VoidCallback onBack;
  final ValueChanged<WorkerLinkCandidate> onSelectCandidate;

  @override
  Widget build(BuildContext context) {
    final WorkerLinkResolution value = resolution;
    if (value is WorkerLinkCandidates) {
      return ListView(
        key: const ValueKey<String>('worker_link_candidates'),
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.pageMargin,
          AppSpacing.md,
          AppSpacing.pageMargin,
          AppSpacing.xl,
        ),
        children: <Widget>[
          Text(
            '这份旧链接对应不止一项工作，请选择要打开的一项。',
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              color: context.tokenColors.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          for (final WorkerLinkCandidate candidate in value.candidates)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: AppCard(
                key: ValueKey<String>('linkCandidate-${candidate.workId}'),
                onTap: () => onSelectCandidate(candidate),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      candidate.title,
                      style: PartnerTypography.cardTitle(
                        context.tokenColors,
                        size: PartnerTypography.bodyMedium,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Wrap(
                      spacing: AppSpacing.xs,
                      runSpacing: AppSpacing.xs,
                      children: <Widget>[
                        if ((candidate.workspace ?? '').trim().isNotEmpty)
                          AppInfoPill(
                            label: candidate.workspace!.trim(),
                            tone: AppInfoPillTone.secondary,
                          ),
                        if (candidate.statusLabel.trim().isNotEmpty)
                          AppInfoPill(
                            label: candidate.statusLabel.trim(),
                            tone: AppInfoPillTone.tertiary,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    }
    if (value is WorkerLinkDenied) {
      return AppEmptyState(
        key: const ValueKey<String>('worker_link_denied'),
        icon: AppIcons.lock,
        title: '无权限查看这项工作',
        description: '权限可能已经撤回，或这项工作已不在当前可查看范围。',
        primaryActionLabel: '重试',
        onPrimaryAction: onRetry,
        secondaryActionLabel: '返回',
        onSecondaryAction: onBack,
      );
    }
    return AppEmptyState(
      key: const ValueKey<String>('worker_link_missing'),
      icon: AppIcons.link,
      title: '没有找到这条工作链接',
      description: '没有匹配到可查看的工作，可以重试，或回到工作列表重新选择。',
      primaryActionLabel: '重试',
      onPrimaryAction: onRetry,
      secondaryActionLabel: '返回',
      onSecondaryAction: onBack,
    );
  }
}

/// 刷新失败但保留旧内容时的过期提示，带原地重试。
class WorkerStaleNotice extends StatelessWidget {
  const WorkerStaleNotice({
    super.key,
    required this.message,
    required this.onRetry,
  });

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final Color warning = SemanticColors.warningOf(context);
    return Row(
      key: const ValueKey<String>('worker_stale_notice'),
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Icon(AppIcons.warning, size: AppIconSize.xs, color: warning),
        const SizedBox(width: AppSpacing.xs),
        Expanded(
          child: Text(
            message,
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: warning,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        AppButton(
          variant: AppButtonVariant.neutralText,
          size: AppButtonSize.small,
          label: '重试',
          onPressed: onRetry,
        ),
      ],
    );
  }
}

/// 通过统一工作身份打开的单份详情：读取同一 [WorkDetailResult]，刷新失败保留
/// 旧内容并标过期。
class WorkerResolvedWorkDetailPage extends StatefulWidget {
  const WorkerResolvedWorkDetailPage({
    super.key,
    required this.resolver,
    required this.workKey,
    this.initialTitle,
  });

  final WorkerLinkResolver resolver;
  final WorkKey workKey;
  final String? initialTitle;

  @override
  State<WorkerResolvedWorkDetailPage> createState() =>
      _WorkerResolvedWorkDetailPageState();
}

class _WorkerResolvedWorkDetailPageState
    extends State<WorkerResolvedWorkDetailPage> {
  WorkDetailResult? _result;
  bool _loading = true;
  bool _stale = false;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final int request = ++_request;
    if (mounted) {
      setState(() => _loading = _result == null);
    }
    WorkDetailResult next;
    try {
      next = await widget.resolver.detail(widget.workKey);
    } on Object {
      next = (state: WorkDetailState.failed, detail: null);
    }
    if (!mounted || request != _request) return;
    setState(() {
      _loading = false;
      if (next.state == WorkDetailState.available) {
        _result = next;
        _stale = false;
      } else if (next.state == WorkDetailState.failed &&
          _result?.detail != null) {
        _stale = true;
      } else {
        _result = next;
        _stale = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '工作详情',
            leading: AppTopBarButton.back(context),
            menuItems: const [],
          ),
          Expanded(child: _body(context)),
        ],
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_loading && _result == null) {
      return const Center(child: Text('正在读取这件工作'));
    }
    final WorkDetailResult? result = _result;
    if (result == null || result.state == WorkDetailState.failed) {
      return AppErrorState(
        title: '这次没有读到这件工作',
        description: '内容可能已经变化，可以重试。',
        onRetry: () => unawaited(_load()),
      );
    }
    if (result.state == WorkDetailState.denied) {
      return AppEmptyState(
        icon: AppIcons.lock,
        title: '无权限查看这项工作',
        description: '权限可能已经撤回，或这项工作已不在当前可查看范围。',
        primaryActionLabel: '重试',
        onPrimaryAction: () => unawaited(_load()),
      );
    }
    final WorkDetailSnapshot? detail = result.detail;
    if (result.state == WorkDetailState.missing || detail == null) {
      return AppEmptyState(
        icon: AppIcons.searchEmpty,
        title: '没有找到这项工作',
        description: '它可能已经不在当前可查看范围。',
        primaryActionLabel: '重试',
        onPrimaryAction: () => unawaited(_load()),
      );
    }
    final tokens = context.tokenColors;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        key: ValueKey<String>('resolved_work_detail_${widget.workKey.workId}'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.pageMargin,
          AppSpacing.md,
          AppSpacing.pageMargin,
          AppSpacing.xl,
        ),
        children: <Widget>[
          if (_stale) ...<Widget>[
            WorkerStaleNotice(
              message: '刷新没有成功，仍显示上次读到的内容。',
              onRetry: () => unawaited(_load()),
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          Wrap(
            spacing: AppSpacing.xs,
            runSpacing: AppSpacing.xs,
            children: <Widget>[
              AppInfoPill(
                label: detail.statusLabel,
                tone: AppInfoPillTone.primary,
              ),
              if (detail.muted)
                const AppInfoPill(
                  label: '已静音',
                  tone: AppInfoPillTone.secondary,
                ),
              if (detail.stopped)
                const AppInfoPill(
                  label: '已暂停',
                  tone: AppInfoPillTone.warning,
                ),
              if (detail.cancelled)
                const AppInfoPill(
                  label: '已取消',
                  tone: AppInfoPillTone.secondary,
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            detail.title,
            style: PartnerTypography.cardTitle(
              tokens,
              size: PartnerTypography.h2,
            ),
          ),
          if ((detail.workspace ?? '').trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            AppInfoPill(
              label: detail.workspace!.trim(),
              tone: AppInfoPillTone.secondary,
            ),
          ],
          if ((detail.goal ?? '').trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            Text(
              '目标：${detail.goal!.trim()}',
              style: TextStyle(
                fontSize: PartnerTypography.bodyMedium,
                color: tokens.textPrimary,
              ),
            ),
          ],
          if (detail.currentRequirements.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            Text(
              '当前要求',
              style: PartnerTypography.sectionTitleOf(
                tokens,
                size: PartnerTypography.bodyMedium,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            for (final requirement in detail.currentRequirements)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        requirement.label,
                        style: TextStyle(
                          fontSize: PartnerTypography.bodySmall,
                          color: tokens.textPrimary,
                        ),
                      ),
                    ),
                    AppInfoPill(
                      label: requirement.stateLabel,
                      tone: AppInfoPillTone.secondary,
                    ),
                  ],
                ),
              ),
          ],
          if (detail.versions.length > 1) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            Text(
              '版本记录',
              style: PartnerTypography.sectionTitleOf(
                tokens,
                size: PartnerTypography.bodyMedium,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            for (final version in detail.versions)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '第 ${version.rev} 版',
                        style: TextStyle(
                          fontSize: PartnerTypography.bodySmall,
                          color: tokens.textPrimary,
                        ),
                      ),
                    ),
                    AppInfoPill(
                      label: version.statusLabel,
                      tone: AppInfoPillTone.secondary,
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}
