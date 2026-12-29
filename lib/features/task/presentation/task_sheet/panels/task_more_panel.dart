import 'package:flutter/material.dart';

import '../../../../../business/tasks/schedule_art_preferences.dart';
import '../../../../../core/domain/task/recurrence.dart';
import '../../../../../devtest/legacy_task_keys.dart';
import '../../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../../widgets/common/app_sheet_content.dart';
import '../../../../../widgets/common/app_section_label.dart';
import '../../../../../widgets/common/schedule_art.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 旧数据的非高优先级统一按常规显示。
Future<void> showTaskPriorityPanel(
  BuildContext context, {
  required String currentPriority,
  required ValueChanged<String> onSelected,
}) {
  return AppBottomSheet.show<void>(
    context,
    title: '优先级',
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (v, label) in const [('high', '高优先级'), ('medium', '常规')])
          AppSheetRow(
            icon: AppIcons.flag,
            title: Text(label),
            key: ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}pri-$v'),
            selected: (currentPriority == 'high') == (v == 'high'),
            onTap: () {
              Navigator.pop(context);
              onSelected(v);
            },
          ),
      ],
    ),
  );
}

/// 「更多」二级菜单面板。
Future<void> showTaskMorePanel(
  BuildContext context, {
  required bool isNew,
  required String currentPriority,
  required String? draftRecurrence,
  required bool canUndo,
  required bool canRedo,
  required VoidCallback onCreateChild,
  required VoidCallback onOpenParentPicker,
  required VoidCallback onCopyTask,
  required VoidCallback onToToday,
  required VoidCallback onUndo,
  required VoidCallback onRedo,
  required VoidCallback onOpenPriority,
  required ValueChanged<String> onSetQuickPriority,
  required VoidCallback onOpenMessages,
  required VoidCallback onAskPartner,
  required VoidCallback onShareTask,
  required VoidCallback onDropTask,
  required VoidCallback onDeleteTask,
  required VoidCallback onOpenDraftRecurrence,
  ScheduleArt? currentArt,
  VoidCallback? onOpenScheduleArt,
}) {
  return AppBottomSheet.show<void>(
    context,
    title: '更多',
    subtitle: isNew ? '新任务草稿' : null,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!isNew) ...[
          const AppSectionLabel('组织', spacing: AppSectionLabelSpacing.compact),
          AppSheetRow(
            icon: AppIcons.listPlus,
            title: const Text('创建子任务'),
            key: const ValueKey(
              '${LegacyTaskKeys.taskSheetMorePrefix}add_child',
            ),
            onTap: () {
              Navigator.pop(context);
              onCreateChild();
            },
          ),
          AppSheetRow(
            icon: AppIcons.gitBranch,
            title: const Text('关联主任务'),
            key: const ValueKey(
              '${LegacyTaskKeys.taskSheetMorePrefix}set_parent',
            ),
            onTap: () {
              Navigator.pop(context);
              onOpenParentPicker();
            },
          ),
          const AppSectionLabel('操作', spacing: AppSectionLabelSpacing.compact),
          AppSheetRow(
            icon: AppIcons.copy,
            title: const Text('复制'),
            key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}copy'),
            onTap: () {
              Navigator.pop(context);
              onCopyTask();
            },
          ),
          AppSheetRow(
            icon: AppIcons.sun,
            title: const Text('加入今日'),
            key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}today'),
            onTap: () {
              Navigator.pop(context);
              onToToday();
            },
          ),
          if (canUndo)
            AppSheetRow(
              icon: AppIcons.undo,
              title: const Text('撤销上一步'),
              key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}undo'),
              onTap: () {
                Navigator.pop(context);
                onUndo();
              },
            ),
          if (canRedo)
            AppSheetRow(
              icon: AppIcons.redo,
              title: const Text('重做'),
              key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}redo'),
              onTap: () {
                Navigator.pop(context);
                onRedo();
              },
            ),
          const AppSectionLabel('属性', spacing: AppSectionLabelSpacing.compact),
          AppSheetRow(
            icon: AppIcons.flag,
            title: const Text('优先级'),
            value: currentPriority == 'high' ? '高' : '常规',
            key: const ValueKey(
              '${LegacyTaskKeys.taskSheetMorePrefix}priority',
            ),
            onTap: () {
              Navigator.pop(context);
              onOpenPriority();
            },
          ),
          if (onOpenScheduleArt != null)
            AppSheetRow(
              icon: AppIcons.image,
              title: const Text('日程题画'),
              value: currentArt == null ? '无' : scheduleArtLabel(currentArt),
              key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}art'),
              onTap: () {
                Navigator.pop(context);
                onOpenScheduleArt();
              },
            ),
          if (currentPriority != 'high')
            AppSheetRow(
              icon: AppIcons.chevronsUp,
              title: const Text('设为高优先级'),
              key: const ValueKey(
                '${LegacyTaskKeys.taskSheetMorePrefix}priority-high',
              ),
              onTap: () {
                Navigator.pop(context);
                onSetQuickPriority('high');
              },
            ),
          if (currentPriority == 'high')
            AppSheetRow(
              icon: AppIcons.chevronUp,
              title: const Text('取消高优先级'),
              key: const ValueKey(
                '${LegacyTaskKeys.taskSheetMorePrefix}priority-medium',
              ),
              onTap: () {
                Navigator.pop(context);
                onSetQuickPriority('medium');
              },
            ),
          const AppSectionLabel('全局', spacing: AppSectionLabelSpacing.compact),
          AppSheetRow(
            icon: AppIcons.bell,
            title: const Text('最近消息'),
            key: const ValueKey(
              '${LegacyTaskKeys.taskSheetMorePrefix}messages',
            ),
            onTap: () {
              Navigator.pop(context);
              onOpenMessages();
            },
          ),
          AppSheetRow(
            icon: AppIcons.aiSpark,
            title: const Text('就此事问伙伴'),
            subtitle: const Text('带着这条任务直接问伙伴'),
            key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}moli'),
            onTap: () {
              Navigator.pop(context);
              onAskPartner();
            },
          ),
          AppSheetRow(
            icon: AppIcons.share,
            title: const Text('分享'),
            subtitle: const Text('导出为 Markdown 并分享'),
            key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}share'),
            onTap: () {
              Navigator.pop(context);
              onShareTask();
            },
          ),
          const AppSectionLabel(
            '危险操作',
            spacing: AppSectionLabelSpacing.compact,
          ),
          AppSheetRow(
            icon: AppIcons.ban,
            title: const Text('放弃并删除'),
            key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}drop'),
            onTap: () {
              Navigator.pop(context);
              onDropTask();
            },
          ),
          AppSheetRow(
            icon: AppIcons.delete,
            title: const Text('删除任务'),
            key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}delete'),
            onTap: () {
              Navigator.pop(context);
              onDeleteTask();
            },
          ),
        ] else ...[
          const AppSectionLabel(
            '新建选项',
            spacing: AppSectionLabelSpacing.compact,
          ),
          AppSheetRow(
            icon: AppIcons.repeat,
            title: const Text('循环规则'),
            subtitle: const Text('创建后自动写入循环规则'),
            value: draftRecurrence == null
                ? '未设置'
                : (Recurrence.tryParse(draftRecurrence)?.displayLabel ?? '自定义'),
            key: const ValueKey('${LegacyTaskKeys.taskSheetMorePrefix}repeat'),
            onTap: () {
              Navigator.pop(context);
              onOpenDraftRecurrence();
            },
          ),
        ],
      ],
    ),
  );
}
