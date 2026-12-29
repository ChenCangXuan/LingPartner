/// 手开 Codex 会话的事实、当前能力与无法接手时的下一步。
library;

import 'package:flutter/material.dart';

import '../../core/theme/app_spacing.dart';
import 'desktop_codex_thread_contract.dart';
import 'execution_view_contract.dart';

/// 手开 Codex 会话的事实与当前能力。
///
/// 目录、模型和原会话权限只显示后端给出的短标签。当前能力单独成行，
/// 未接手时明确写“仅查看”，不把原工具里的可写权限说成这里的能力。
class CodexThreadFacts extends StatelessWidget {
  const CodexThreadFacts({
    super.key,
    required this.facts,
    required this.running,
    required this.status,
    required this.operable,
    required this.canContinue,
  });

  final DesktopCodexThreadFacts facts;
  final bool? running;
  final TimelineStatus status;
  final bool operable;
  final bool canContinue;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final blocker = facts.resumeBlocker;
    final showPermissionNote =
        facts.isExternal &&
        facts.permission == DesktopCodexThreadPermission.workspaceWrite;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        LayoutBuilder(
          builder: (context, box) {
            final columns = box.maxWidth >= 960
                ? 4
                : box.maxWidth >= 520
                ? 2
                : 1;
            final width =
                (box.maxWidth - (columns - 1) * AppSpacing.lg) / columns;
            return Wrap(
              spacing: AppSpacing.lg,
              runSpacing: AppSpacing.sm,
              children: [
                for (final row in [
                  _FactRow(
                    label: '原目录',
                    value: _directoryFact(facts.directoryLabel),
                    warning:
                        blocker ==
                        DesktopCodexThreadResumeBlocker.directoryMismatch,
                  ),
                  _FactRow(
                    label: '原模型',
                    value: _modelFact(facts.modelLabel),
                    warning:
                        blocker ==
                        DesktopCodexThreadResumeBlocker.modelUnavailable,
                  ),
                  _FactRow(
                    label: '原会话权限',
                    value: _permissionFact(facts.permission),
                    warning:
                        blocker ==
                        DesktopCodexThreadResumeBlocker.permissionMismatch,
                  ),
                  _FactRow(
                    label: '当前能力',
                    value: _currentAbility(),
                    emphasized: true,
                  ),
                ])
                  SizedBox(width: width, child: row),
              ],
            );
          },
        ),
        if (showPermissionNote) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          Text(
            '原会话权限为可写，这是原工具里的设置。当前只能查看，接手后才可编辑。',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  String _currentAbility() {
    if (facts.isManaged) {
      if (!operable) return '仅查看';
      return facts.permission == DesktopCodexThreadPermission.readOnly
          ? '可继续对话'
          : '可继续操作';
    }
    final decision = DesktopCodexThreadPolicy.evaluate(
      facts: facts,
      running: running,
      status: status,
    );
    if (!decision.canOfferContinue || !canContinue) return '仅查看';
    if (facts.permission == DesktopCodexThreadPermission.workspaceWrite) {
      return '仅查看，授权后可编辑';
    }
    return '仅查看，授权后可继续对话';
  }
}

/// 外部手开 Codex 会话不能直接操作时的原因和下一步。
///
/// 接手按钮由会话行统一提供，这里只负责把人话原因和可行下一步说清楚。
class CodexExternalThreadPanel extends StatelessWidget {
  const CodexExternalThreadPanel({
    super.key,
    required this.threadId,
    required this.facts,
    required this.running,
    required this.status,
    required this.hasContinueEntry,
  });

  final String threadId;
  final DesktopCodexThreadFacts facts;
  final bool? running;
  final TimelineStatus status;
  final bool hasContinueEntry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final decision = DesktopCodexThreadPolicy.evaluate(
      facts: facts,
      running: running,
      status: status,
    );
    if (decision.controlled) return const SizedBox.shrink();
    final String reason;
    final String nextStep;
    if (decision.readOnly) {
      reason = DesktopCodexThreadPolicy.reason(decision.blocker!);
      nextStep = _nextStep(decision.blocker!);
    } else if (!hasContinueEntry) {
      reason = '当前只能查看，尚未提供接手入口。';
      nextStep = '可以先查看活动记录。当前没有提供接手入口，请稍后再核对。';
    } else {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          reason,
          key: ValueKey<String>('desktop.execution.codex.reason.$threadId'),
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          nextStep,
          key: ValueKey<String>('desktop.execution.codex.next.$threadId'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

final class _FactRow extends StatelessWidget {
  const _FactRow({
    required this.label,
    required this.value,
    this.warning = false,
    this.emphasized = false,
  });

  final String label;
  final String value;
  final bool warning;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final valueStyle = theme.textTheme.bodyMedium?.copyWith(
      color: warning ? theme.colorScheme.error : theme.colorScheme.onSurface,
      fontWeight: emphasized ? FontWeight.w600 : FontWeight.w500,
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: AppSpacing.xxl * 3,
          child: Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(child: Text(value, style: valueStyle)),
      ],
    );
  }
}

String _nextStep(DesktopCodexThreadResumeBlocker blocker) => switch (blocker) {
  DesktopCodexThreadResumeBlocker.running => '可以先查看活动记录，等这轮结束后再回来接手。',
  DesktopCodexThreadResumeBlocker.directoryMismatch ||
  DesktopCodexThreadResumeBlocker.modelUnavailable ||
  DesktopCodexThreadResumeBlocker.permissionMismatch =>
    '可以先查看活动记录。如需继续操作，请回到原来的工具处理。',
  DesktopCodexThreadResumeBlocker.occupied => '可以先查看活动记录，等原会话在别处结束后再回来接手。',
  DesktopCodexThreadResumeBlocker.stateUnknown => '可以先查看活动记录，重新核对确认空闲后再试。',
  DesktopCodexThreadResumeBlocker.unavailable ||
  DesktopCodexThreadResumeBlocker.unknown => '可以先查看活动记录，也可以回到原来的工具继续。',
};

String _directoryFact(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return '未核实';
  final parts = value
      .replaceAll(r'\', '/')
      .split('/')
      .where((part) => part.trim().isNotEmpty)
      .toList(growable: false);
  final label = parts.isEmpty ? value : parts.last;
  return _clipFact(label, 24);
}

String _modelFact(String? raw) {
  final value = raw?.trim() ?? '';
  return value.isEmpty ? '未核实' : _clipFact(value, 40);
}

String _permissionFact(DesktopCodexThreadPermission permission) =>
    switch (permission) {
      DesktopCodexThreadPermission.readOnly => '只读',
      DesktopCodexThreadPermission.workspaceWrite => '可写',
      DesktopCodexThreadPermission.unknown => '未核实',
    };

String _clipFact(String value, int max) =>
    value.length <= max ? value : '${value.substring(0, max)}…';
