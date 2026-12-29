/// 手机自动化页里的多步规则区：两条样例、启停与编辑入口。
///
/// 只读取 [AutomationFlowRuntime] 提供的本机存储与生效版本，不自行推算下一次
/// 或执行结果。运行时未安装时整段隐藏。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/utils/task_date_utils.dart';
import '../../../observe/automation/automation_flow.dart';
import '../../../observe/automation/automation_flow_runtime.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_section_title.dart';
import '../../../widgets/common/app_toast.dart';
import '../partner_card_parts.dart';
import 'automation_flow_editor.dart';

class AutomationFlowSection extends StatefulWidget {
  const AutomationFlowSection({super.key, required this.runtime});

  final AutomationFlowRuntime? runtime;

  @override
  State<AutomationFlowSection> createState() => _AutomationFlowSectionState();
}

class _AutomationFlowSectionState extends State<AutomationFlowSection> {
  List<AutomationFlow> _flows = const <AutomationFlow>[];
  String? _busyId;
  String? _notice;
  StreamSubscription<void>? _updates;

  @override
  void initState() {
    super.initState();
    _subscribe();
    _read();
  }

  @override
  void didUpdateWidget(AutomationFlowSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.runtime, widget.runtime)) {
      _subscribe();
      setState(_read);
    }
  }

  void _subscribe() {
    _updates?.cancel();
    _updates = widget.runtime?.updates.listen((_) {
      if (mounted) setState(_read);
    });
  }

  @override
  void dispose() {
    _updates?.cancel();
    super.dispose();
  }

  void _read() {
    final AutomationFlowRuntime? runtime = widget.runtime;
    _flows = runtime == null
        ? const <AutomationFlow>[]
        : runtime.store
              .listFlows()
              .where((flow) => !flow.origin.startsWith('legacy_'))
              .toList();
  }

  Future<void> _toggle(AutomationFlow flow) async {
    final AutomationFlowRuntime? runtime = widget.runtime;
    if (runtime == null || _busyId != null) return;
    setState(() {
      _busyId = flow.flowId;
      _notice = null;
    });
    String? failure;
    try {
      if (runtime.isActive(flow)) {
        await runtime.pause(flow.flowId);
      } else {
        await runtime.enable(flow.flowId);
      }
    } on Object {
      failure = '没有更新成功，请核对安排后再试。';
    }
    if (!mounted) return;
    setState(() {
      _busyId = null;
      _notice = failure;
      _read();
    });
  }

  Future<void> _edit(AutomationFlow flow) async {
    final AutomationFlowRuntime? runtime = widget.runtime;
    if (runtime == null) return;
    final AutomationFlow? edited = await showAutomationFlowEditor(
      context,
      flow: flow,
    );
    if (edited == null || !mounted) return;
    String? failure;
    try {
      if (edited.revision == 0) {
        await runtime.create(edited);
      } else {
        await runtime.saveEdit(edited);
      }
    } on Object {
      failure = '没有保存成功，请核对安排后再试。';
    }
    if (!mounted) return;
    setState(() {
      _notice = failure;
      _read();
    });
    if (failure == null) {
      AppToast.show(context, message: '已保存修改');
    }
  }

  @override
  Widget build(BuildContext context) {
    final AutomationFlowRuntime? runtime = widget.runtime;
    if (runtime == null) return const SizedBox.shrink();
    final colors = context.tokenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppSectionTitle(
          '自动化规则',
          trailing: AppButton(
            label: '新建规则',
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: () => _edit(newNotificationSequence()),
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          '电脑离线时照常执行，暂停会停止正在进行的提醒。',
          style: context.textTheme.bodySmall?.copyWith(
            color: colors.textSecondary,
          ),
        ),
        if (runtime.alarmConfirmed == false)
          Text(
            '手机未确认后台定时，请检查精确定时权限。',
            style: context.textTheme.bodySmall?.copyWith(
              color: colors.statusError,
            ),
          ),
        if (_notice case final String notice) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          PartnerCardSurface(
            child: ColoredBox(
              color: colors.statusWarningTint,
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: Text(notice, style: context.textTheme.bodySmall),
              ),
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.md),
        if (_flows.isEmpty)
          const PartnerCardSurface(
            child: AppEmptyState(
              size: EmptyStateSize.inline,
              showIcon: false,
              title: '还没有自动化规则',
            ),
          )
        else
          for (int index = 0; index < _flows.length; index++) ...<Widget>[
            if (index > 0) const SizedBox(height: AppSpacing.md),
            _FlowCard(
              key: ValueKey<String>('automation_flow_${_flows[index].flowId}'),
              runtime: runtime,
              flow: _flows[index],
              busy: _busyId == _flows[index].flowId,
              onToggle: () => _toggle(_flows[index]),
              onEdit: () => _edit(_flows[index]),
            ),
          ],
      ],
    );
  }
}

class _FlowCard extends StatelessWidget {
  const _FlowCard({
    super.key,
    required this.runtime,
    required this.flow,
    required this.busy,
    required this.onToggle,
    required this.onEdit,
  });

  final AutomationFlowRuntime runtime;
  final AutomationFlow flow;
  final bool busy;
  final VoidCallback onToggle;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final bool active = runtime.isActive(flow);
    final DateTime? next = runtime.nextAt(flow);
    final AutomationFlowRun? last = runtime.latestRun(flow.flowId);
    final bool loops = flow.steps.any(
      (AutomationFlowStep step) => step.kind == AutomationFlowStepKinds.loop,
    );
    final int attempts = AutomationFlowRuntime.totalAttemptsOf(flow);
    final String status = active
        ? '已开启'
        : flow.enabled
        ? '待生效'
        : '已暂停';
    return PartnerCardSurface(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppSpacing.lg,
          AppSpacing.lg,
          AppSpacing.sm,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(flow.name, style: context.textTheme.titleSmall),
                ),
                Text(
                  status,
                  style: context.textTheme.bodySmall?.copyWith(
                    color: active ? colors.statusSuccess : colors.textSecondary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              formatFlowTrigger(flow.trigger),
              style: context.textTheme.bodyMedium,
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              <String>[
                if (loops) '最多提醒 $attempts 次',
                if (active && next != null)
                  '下一次 ${next.toLocal().toUiDateTime()}',
                if (active && next == null) '暂未安排下一次',
                if (last != null)
                  '上次：${AutomationFlowRunStatuses.labelFor(last.status)}',
              ].join(' · '),
              style: context.textTheme.bodySmall?.copyWith(
                color: colors.textSecondary,
              ),
            ),
            if (last != null && !last.isTerminal)
              Wrap(
                children: [
                  for (final leftHome in [
                    false,
                    if (flow.steps.any(
                      (s) => s.params['tag'] == 'key_reminder',
                    ))
                      true,
                  ])
                    AppButton(
                      variant: AppButtonVariant.neutralText,
                      size: AppButtonSize.small,
                      label: leftHome
                          ? '已离家'
                          : flow.steps.any(
                              (s) => s.params['tag'] == 'key_reminder',
                            )
                          ? '拿到了'
                          : '停止本次',
                      onPressed: () async {
                        try {
                          await runtime.finishToday(
                            last.runKey,
                            leftHome: leftHome,
                          );
                        } on Object {
                          if (context.mounted) {
                            AppToast.show(context, message: '未能停止本次提醒');
                          }
                        }
                      },
                    ),
                ],
              ),
            const SizedBox(height: AppSpacing.sm),
            Row(
              children: <Widget>[
                Expanded(
                  child: AppButton(
                    key: ValueKey<String>(
                      'automation_flow_toggle_${flow.flowId}',
                    ),
                    size: AppButtonSize.small,
                    width: AppButtonWidth.fill,
                    variant: AppButtonVariant.neutralText,
                    label: active ? '暂停' : '开启',
                    loading: busy,
                    loadingLabel: '提交中',
                    onPressed: busy ? null : onToggle,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: AppButton(
                    key: ValueKey<String>(
                      'automation_flow_edit_${flow.flowId}',
                    ),
                    size: AppButtonSize.small,
                    width: AppButtonWidth.fill,
                    variant: AppButtonVariant.neutralText,
                    label: '编辑',
                    onPressed: busy ? null : onEdit,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
