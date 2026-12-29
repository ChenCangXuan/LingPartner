import '../../../../widgets/common/app_choice_field.dart';
import 'package:flutter/material.dart';

import '../../../../app/runtime/home_shell_drafts.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../data/db/databases.dart' show TaskRow;
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_center_dialog.dart';
import '../../../../widgets/common/app_dialog_actions.dart';
import '../../../../widgets/common/app_input.dart';
import '../../domain/task_organization.dart';
import 'task_sheet_actions.dart';

/// 只返回可编辑的对话草稿。任务的状态、归属与是否发送均由后续操作决定。
Future<PendingConversationHandoff?> showTaskHandoffDialog(
  BuildContext context, {
  required TaskRow task,
  required List<TaskRow> activeTasks,
  bool Function()? isCurrent,
}) {
  if (task.deletedAt != null || task.status != 'pending') {
    return Future<PendingConversationHandoff?>.value();
  }
  final pending = activeTasks
      .where(
        (row) =>
            row.deletedAt == null &&
            row.status == 'pending' &&
            row.id != task.id,
      )
      .toList();
  final ids = TaskOrganization.descendantIds(pending, task.id);
  final branches = TaskOrganization.buildDisplayForest(
    pending.where((row) => ids.contains(row.id)),
  );
  return AppCenterDialog.showBuilder<PendingConversationHandoff>(
    context,
    barrierDismissible: false,
    builder: (_) => _TaskHandoffDialog(
      task: task,
      branches: branches,
      isCurrent: isCurrent,
    ),
  );
}

class _TaskHandoffDialog extends StatefulWidget {
  const _TaskHandoffDialog({
    required this.task,
    required this.branches,
    this.isCurrent,
  });

  final TaskRow task;
  final List<TaskDisplayNode> branches;
  final bool Function()? isCurrent;

  @override
  State<_TaskHandoffDialog> createState() => _TaskHandoffDialogState();
}

class _TaskHandoffDialogState extends State<_TaskHandoffDialog> {
  late final _goalController = TextEditingController(
    text: widget.task.title.trim(),
  );
  final _notesController = TextEditingController();
  final _excluded = <int>{};
  bool _outdated = false;

  String get _goal => _goalController.text;
  String get _notes => _notesController.text;

  @override
  void dispose() {
    _goalController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  String _title(TaskRow row) =>
      row.title.trim().isEmpty ? '未命名任务' : row.title.trim();

  List<TaskDisplayNode> get _selectedSteps => flattenTaskForest([
    for (final branch in widget.branches)
      if (!_excluded.contains(branch.task.id)) branch,
  ]);

  void _onlyCurrent() => setState(() {
    _excluded.addAll(widget.branches.map((branch) => branch.task.id));
  });

  void _continue() {
    if (ModalRoute.of(context)?.isCurrent != true || _goal.trim().isEmpty) {
      return;
    }
    if (widget.isCurrent?.call() == false) {
      setState(() => _outdated = true);
      return;
    }
    final task = widget.task;
    final steps = _selectedSteps;
    final draft = [
      if (_excluded.isNotEmpty && steps.isNotEmpty)
        '目标是「${_goal.trim()}」。请只接手以下步骤，其他部分由我处理。'
      else
        '请帮我完成「${_goal.trim()}」。',
      if (steps.isNotEmpty && _excluded.isEmpty) '请一并完成这些步骤。',
      if (steps.isEmpty && widget.branches.isNotEmpty) '子任务由我自己处理。',
      for (final step in steps) '${'  ' * step.depth}· ${_title(step.task)}',
      if (_notes.trim().isNotEmpty) _notes.trim(),
      '请把结果交给我确认，保留原待办。',
    ].join('\n');
    Navigator.pop(
      context,
      PendingConversationHandoff(
        draft: draft,
        contextAnchor: TaskSheetActions.buildPartnerAnchor(
          task,
          editedTitle: task.title,
          editedBody: task.content,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final theme = Theme.of(context).textTheme;
    final caption = theme.bodySmall?.copyWith(color: colors.textSecondary);
    final branches = widget.branches;
    final steps = _selectedSteps;
    return AppCenterDialog(
      title: '交给伙伴',
      maxHeightFraction: AppCenterDialog.heightTall,
      actions: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_outdated)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: Text(
                '任务或伙伴已变化，请返回详情重新核对。',
                style: caption?.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          AppDialogActions(
            cancelKey: const ValueKey('task_handoff_cancel'),
            confirmKey: const ValueKey('task_handoff_continue'),
            confirmLabel: '去对话',
            onCancel: () => Navigator.pop(context),
            onConfirm: _outdated || _goal.trim().isEmpty ? null : _continue,
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('带上原任务引用，进入对话后再发送。原待办会保留。', style: caption),
          const SizedBox(height: AppSpacing.lg),
          AppInput(
            key: const ValueKey('task_handoff_goal'),
            label: '要交付的结果',
            hint: '填写交办目标',
            controller: _goalController,
            maxLines: null,
            keyboardType: TextInputType.multiline,
            onChanged: (_) => setState(() {}),
          ),
          if (branches.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.lg),
            Semantics(
              liveRegion: true,
              child: Text(
                steps.isEmpty
                    ? '只交办当前任务，子任务留给自己'
                    : _excluded.isEmpty
                    ? '一并交办全部 ${steps.length} 步'
                    : '只交办 ${steps.length} 步\n${steps.map((step) => _title(step.task)).join('、')}',
                key: const ValueKey('task_handoff_preview'),
                style: theme.titleSmall?.copyWith(color: colors.textPrimary),
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text('勾选一项会带上它的下级，未选的由自己处理。', style: caption),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              children: [
                AppButton(
                  key: const ValueKey('task_handoff_only_current'),
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  label: '只交办这一步',
                  onPressed: steps.isEmpty ? null : _onlyCurrent,
                ),
                AppButton(
                  key: const ValueKey('task_handoff_restore_all'),
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  label: '恢复全部',
                  onPressed: _excluded.isEmpty
                      ? null
                      : () => setState(_excluded.clear),
                ),
              ],
            ),
            for (final branch in branches) _branch(branch),
          ],
          const SizedBox(height: AppSpacing.lg),
          AppInput(
            key: const ValueKey('task_handoff_notes'),
            label: '补充要求',
            hint: '选填',
            controller: _notesController,
            keyboardType: TextInputType.multiline,
            minLines: 2,
            maxLines: null,
          ),
        ],
      ),
    );
  }

  Widget _branch(TaskDisplayNode branch) {
    final id = branch.task.id;
    return AppCheckRow(
      key: ValueKey('task_handoff_step_$id'),
      value: !_excluded.contains(id),
      title: Text(
        _title(branch.task),
        style: Theme.of(context).textTheme.bodyMedium,
      ),
      subtitle: branch.isLeaf
          ? null
          : Text(
              flattenTaskForest(branch.children)
                  .map((node) => _title(node.task))
                  .join('、'),
            ),
      onChanged: (checked) => setState(() {
        if (checked == true) {
          _excluded.remove(id);
        } else {
          _excluded.add(id);
        }
      }),
    );
  }
}
