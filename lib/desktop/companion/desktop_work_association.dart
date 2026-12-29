import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/partner_surface.dart';
import '../desktop_dialog_fields.dart';

typedef DesktopWorkCandidate = ({
  String id,
  String title,
  int version,
  int revision,
  String? workspace,
});

/// 关联交办只记录用户当面核对过的两者关系，不导入旧对话、不发消息、
/// 也不授予任何文件权限。返回被明确选定的候选；取消时返回 null。
/// 候选按 [DesktopWorkCandidate.id] 区分，同名交办需借工作区与版次核对。
Future<DesktopWorkCandidate?> chooseWorkAssociation(
  BuildContext context, {
  required String conversation,
  required List<DesktopWorkCandidate> items,
}) {
  final trimmedConversation = conversation.trim();
  final candidates = items
      .where(
        (item) => item.id.trim().isNotEmpty && item.title.trim().isNotEmpty,
      )
      .toList();
  final dialogKey = UniqueKey();
  return AppCenterDialog.showSteps<DesktopWorkCandidate>(
    context,
    builder: (dialog) => _AssociationDialog(
      key: dialogKey,
      dialog: dialog,
      conversation: trimmedConversation,
      items: candidates,
    ),
  );
}

class _AssociationDialog extends StatefulWidget {
  const _AssociationDialog({
    super.key,
    required this.dialog,
    required this.conversation,
    required this.items,
  });

  final BuildContext dialog;
  final String conversation;
  final List<DesktopWorkCandidate> items;

  @override
  State<_AssociationDialog> createState() => _AssociationDialogState();
}

class _AssociationDialogState extends State<_AssociationDialog> {
  final _search = TextEditingController();
  DesktopWorkCandidate? _selected;
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<DesktopWorkCandidate> get _matches {
    final keyword = _query.toLowerCase();
    if (keyword.isEmpty) return widget.items;
    return widget.items.where((item) {
      return item.title.toLowerCase().contains(keyword) ||
          (item.workspace?.toLowerCase().contains(keyword) ?? false) ||
          _edition(item).toLowerCase().contains(keyword);
    }).toList();
  }

  void _filter(String value) {
    final selected = _selected;
    final keyword = value.trim().toLowerCase();
    setState(() {
      _query = keyword;
      if (selected != null && !_matches.contains(selected)) {
        _selected = null;
      }
    });
  }

  void _select(DesktopWorkCandidate item) {
    setState(() => _selected = item);
  }

  void _back() {
    if (_selected != null) {
      setState(() => _selected = null);
      return;
    }
    if (Navigator.of(widget.dialog).canPop()) {
      Navigator.of(widget.dialog).pop();
    }
  }

  void _confirm() {
    final selected = _selected;
    if (selected == null) return;
    if (Navigator.of(widget.dialog).canPop()) {
      Navigator.of(widget.dialog).pop(selected);
    }
  }

  void _cancel() {
    if (Navigator.of(widget.dialog).canPop()) {
      Navigator.of(widget.dialog).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    final step = selected == null ? 0 : 1;
    final matches = _matches;
    return AppCenterDialog(
      key: ValueKey<int>(step),
      title: step == 0 ? '关联交办' : '核对关联',
      subtitle: step == 0
          ? '为「${_label(widget.conversation, fallback: '当前只读会话')}」选择一件交办'
          : '请核对会话、交办与版次后再确认',
      onBack: _selected == null ? null : _back,
      backKey: _selected == null
          ? null
          : const ValueKey<String>('desktop.work.assoc.back'),
      maxHeightFraction: AppCenterDialog.heightTall,
      actions: step == 0
          ? AppDialogActions.dismissOnly(
              label: '取消',
              onDismiss: _cancel,
              cancelKey: const ValueKey<String>('desktop.work.assoc.cancel'),
            )
          : AppDialogActions(
              confirmLabel: '确认关联',
              confirmKey: const ValueKey<String>('desktop.work.assoc.confirm'),
              onConfirm: _confirm,
              cancelKey: const ValueKey<String>('desktop.work.assoc.cancel'),
              onCancel: _cancel,
            ),
      child: step == 0
          ? _picker(matches)
          : _review(selected!, widget.conversation),
    );
  }

  Widget _picker(List<DesktopWorkCandidate> matches) {
    final ink = context.tokenColors;
    final media = MediaQuery.of(context);
    final windowHeight = media.size.height - media.padding.vertical;
    const header = PartnerTheme.sizeTouchTarget + AppSpacing.md + AppSpacing.sm;
    const footer = PartnerTheme.sizeTouchTarget + AppSpacing.xl;
    final height = math.min(
      PartnerTheme.sizeTouchTarget *
          (2.5 + math.min(widget.items.length, 4) * 1.6),
      math.max(
        PartnerTheme.sizeTouchTarget * 4,
        windowHeight * AppCenterDialog.heightTall -
            header -
            AppSpacing.xl * 2 -
            footer -
            AppSpacing.md -
            PartnerTheme.sizeTouchTarget,
      ),
    );
    return SizedBox(
      height: height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          DesktopDialogInput(
            key: const ValueKey<String>('desktop.work.assoc.search'),
            controller: _search,
            autofocus: true,
            hint: '搜索交办名称或工作区',
            prefixIcon: AppIcons.search,
            textInputAction: TextInputAction.search,
            onChanged: _filter,
            suffixIcon: _query.isEmpty
                ? null
                : IconButton(
                    style: IconButton.styleFrom(shape: const CircleBorder()),
                    icon: const Icon(AppIcons.close, size: AppIconSize.md),
                    tooltip: '清空搜索',
                    onPressed: () {
                      _search.clear();
                      _filter('');
                    },
                  ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
            child: Text(
              matches.isEmpty ? '没有可关联的交办' : '找到 ${matches.length} 件交办',
              style: context.textTheme.bodySmall?.copyWith(
                color: ink.textSecondary,
              ),
            ),
          ),
          Expanded(
            child: matches.isEmpty
                ? SingleChildScrollView(
                    primary: false,
                    child: AppEmptyState(
                      compact: true,
                      icon: _query.isEmpty
                          ? AppIcons.layers
                          : AppIcons.searchEmpty,
                      title: _query.isEmpty ? '还没有可关联的交办' : '没有找到相关交办',
                      description: _query.isEmpty
                          ? '请先从电脑交办中建立事项。'
                          : '换个关键词，或从完整列表中选择。',
                    ),
                  )
                : ListView.separated(
                    primary: false,
                    itemCount: matches.length,
                    separatorBuilder: (_, _) => Divider(
                      height: AppSpacing.hairline,
                      color: ink.dividerLine,
                    ),
                    itemBuilder: (context, index) => _CandidateRow(
                      key: ValueKey<String>(
                        'desktop.work.assoc.item.${matches[index].id}',
                      ),
                      item: matches[index],
                      onTap: () => _select(matches[index]),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _review(DesktopWorkCandidate item, String conversation) {
    final ink = context.tokenColors;
    return Column(
      key: const ValueKey<String>('desktop.work.assoc.review'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _ReviewFact(
          label: '会话',
          value: _label(conversation, fallback: '当前只读会话'),
          valueKey: const ValueKey<String>('desktop.work.assoc.conversation'),
          emphasis: true,
        ),
        const SizedBox(height: AppSpacing.md),
        _ReviewFact(
          label: '交办',
          value: _label(item.title, fallback: '未命名交办'),
          valueKey: const ValueKey<String>('desktop.work.assoc.title'),
          emphasis: true,
        ),
        const SizedBox(height: AppSpacing.md),
        _ReviewFact(
          label: '工作区',
          value: _label(item.workspace, fallback: '未记录工作区'),
          valueKey: const ValueKey<String>('desktop.work.assoc.workspace'),
        ),
        const SizedBox(height: AppSpacing.md),
        _ReviewFact(
          label: '版次',
          value: _edition(item),
          valueKey: const ValueKey<String>('desktop.work.assoc.edition'),
        ),
        const SizedBox(height: AppSpacing.lg),
        Container(
          key: const ValueKey<String>('desktop.work.assoc.notice'),
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: ink.surfaceSunken,
            borderRadius: BorderRadius.circular(context.shape.radiusMd),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                AppIcons.lock,
                size: AppIconSize.md,
                color: ink.textSecondary,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  '只在本机记录两者关系，不会导入旧对话、发送消息或授予文件权限。',
                  style: context.textTheme.bodySmall?.copyWith(
                    color: ink.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({super.key, required this.item, required this.onTap});

  final DesktopWorkCandidate item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final subtitle = [
      _edition(item),
      _label(item.workspace, fallback: '未记录工作区'),
    ].join(' · ');
    return PartnerActionRow(
      icon: AppIcons.layers,
      title: item.title.trim(),
      subtitle: subtitle,
      trailing: const Icon(AppIcons.chevronRight),
      onTap: onTap,
    );
  }
}

class _ReviewFact extends StatelessWidget {
  const _ReviewFact({
    required this.label,
    required this.value,
    required this.valueKey,
    this.emphasis = false,
  });

  final String label;
  final String value;
  final Key valueKey;
  final bool emphasis;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: AppSpacing.space16 + AppSpacing.xl,
          child: Text(
            label,
            style: context.textTheme.bodyMedium?.copyWith(
              color: ink.textSecondary,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: SelectableText(
            value,
            key: valueKey,
            style: context.textTheme.bodyMedium?.copyWith(
              color: ink.textPrimary,
              fontWeight: emphasis ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ],
    );
  }
}

String _edition(DesktopWorkCandidate item) => '第 ${item.revision} 版';

String _label(String? value, {required String fallback}) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? fallback : trimmed;
}
