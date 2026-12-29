import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../remote/partner_link/partner_link_runtime.dart';
import '../../../core/providers/repository_providers.dart';
import '../../../core/theme/app_icons.dart';
import '../../../data/database/task_database.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/partner_surface.dart';
import 'organization/checklist_drawer.dart' show ChecklistSelection;
import 'organization/checklist_providers.dart' show activeChecklistProvider;

/// 在事项目录里就地管理清单。排序与删除复用现有仓库写口，
/// 删除前的确认文案与旧清单面板一致，任务保留并回到收集箱。
Future<void> showTaskListDirectoryMenu(
  BuildContext context,
  WidgetRef ref,
  TaskList list,
  List<TaskList> siblings,
) async {
  final index = siblings.indexWhere((item) => item.id == list.id);
  final choice = await showModalBottomSheet<String>(
    context: context,
    useRootNavigator: true,
    builder: (sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          PartnerActionRow(
            key: const ValueKey('directory.list.menu.rename'),
            title: '重命名',
            icon: AppIcons.edit,
            onTap: () => Navigator.of(sheet).pop('rename'),
          ),
          if (index > 0)
            PartnerActionRow(
              key: const ValueKey<String>('directory.list.menu.up'),
              title: '上移',
              icon: AppIcons.arrowUp,
              onTap: index <= 0 ? null : () => Navigator.of(sheet).pop('up'),
            ),
          if (index >= 0 && index < siblings.length - 1)
            PartnerActionRow(
              key: const ValueKey<String>('directory.list.menu.down'),
              title: '下移',
              icon: AppIcons.arrowDown,
              onTap: index < 0 || index >= siblings.length - 1
                  ? null
                  : () => Navigator.of(sheet).pop('down'),
            ),
          PartnerActionRow(
            key: const ValueKey<String>('directory.list.menu.delete'),
            title: '删除清单',
            icon: AppIcons.delete,
            onTap: () => Navigator.of(sheet).pop('delete'),
          ),
        ],
      ),
    ),
  );
  if (!context.mounted || choice == null) return;
  final repository = ref.read(taskListsRepositoryProvider);
  if (choice == 'rename') {
    await createTaskListFromDirectory(context, ref, existing: list);
    return;
  }
  if (choice == 'delete') {
    final ok = await AppConfirmDialog.show(
      context,
      title: '删除「${list.name}」？',
      content:
          '删除「${list.name}」会一并删除它的分组，但任务会保留。'
          '未完成的任务可以在「收集箱」查看。',
      confirmLabel: '删除',
      destructive: true,
      irreversible: true,
    );
    if (ok != true || !context.mounted) return;
    if (!await repository.deleteList(list.id)) return;
    if (ref.read(activeChecklistProvider) == ChecklistSelection.list(list.id)) {
      ref
          .read(activeChecklistProvider.notifier)
          .select(ChecklistSelection.defaultKey);
    }
    return;
  }
  final ids = <int>[for (final item in siblings) item.id];
  final at = choice == 'up' ? index - 1 : index + 1;
  if (index < 0 || at < 0 || at >= ids.length) return;
  final moved = ids.removeAt(index);
  ids.insert(at, moved);
  await repository.reorderLists(ids);
}

Future<void> createTaskListFromDirectory(
  BuildContext context,
  WidgetRef ref, {
  TaskList? existing,
}) async {
  final repo = ref.read(taskListsRepositoryProvider);
  final result = await AppCenterDialog.showBuilder<String>(
    context,
    useRootNavigator: true,
    builder: (_) => AppCenterDialog(
      title: existing == null ? '新建清单' : '重命名清单',
      formWidth: true,
      child: _NameForm(existing?.name),
    ),
  );
  if (result == null || result == existing?.name || !context.mounted) return;
  final success = existing == null
      ? await repo.createList(result) != null
      : await repo.renameList(existing.id, result);
  if (context.mounted && !success) {
    AppToast.show(context, message: '清单没有保存，请检查名称是否重复。');
  }
}

class _NameForm extends StatefulWidget {
  const _NameForm(this.initial);
  final String? initial;
  @override
  State<_NameForm> createState() => _NameFormState();
}

class _NameFormState extends State<_NameForm> {
  late final controller = TextEditingController(text: widget.initial);
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void submit() {
    final name = controller.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      AppInput(
        key: const ValueKey('directory.list.name'),
        controller: controller,
        autofocus: true,
        hint: '清单名称',
        onSubmitted: (_) => submit(),
        onChanged: (_) => setState(() {}),
      ),
      const SizedBox(height: AppSpacing.lg),
      AppButton(
        label: widget.initial == null ? '创建' : '保存',
        width: AppButtonWidth.fill,
        onPressed: controller.text.trim().isEmpty ? null : submit,
      ),
    ],
  );
}

Future<String?> currentTaskWorkspaceSession() async {
  try {
    final account = await PartnerLinkRuntime.accountProvider();
    if (account == null) return null;
    final credential = await PartnerLinkRuntime.service.current(
      account: account.account,
      origin: account.origin,
    );
    return credential?.sessionId;
  } on Object {
    return null;
  }
}
