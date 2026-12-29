import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_button.dart';
import '../domain/lead_models.dart';
import 'lead_avatar.dart';

String leadFailureMessage(LeadCommandResult result) {
  if (result.status == LeadCommandStatus.stale) {
    return '这位负责人的资料刚被更新，请返回名册重新打开后再改。';
  }
  if (result.status == LeadCommandStatus.conflict) {
    return '这次保存编号已用于另一份内容，请重新提交。';
  }
  return switch (result.reason) {
    'retired' => '已退休的负责人只保留历史，不能再修改。',
    'not-found' => '找不到这位负责人，可能已不在当前名册。',
    'name' => '请填写负责人称呼。',
    'mandate' => '请写清这位负责人长期负责什么。',
    'palette' => '这个颜色不可用，请重新选择。',
    'no-handover' => '没有未结事项，不需要登记待移交。',
    'invalid-transition' => '当前状态不能这样变更，请返回后重试。',
    _ => '没有保存成功，请稍后再试。',
  };
}

List<String> parseLeadList(String raw) {
  final Iterable<String> parts = raw.split(RegExp(r'[,，\n]'));
  final Set<String> seen = <String>{};
  final List<String> values = <String>[];
  for (final String part in parts) {
    final String value = part.trim();
    if (value.isEmpty || !seen.add(value)) continue;
    values.add(value);
    if (values.length == 32) break;
  }
  return values;
}

bool sameLeadList(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (int index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

String? normalizeLeadEngine(String? raw) {
  final String value = (raw ?? '').trim();
  return value.isEmpty ? null : value;
}

bool leadProfileChanged(
  Lead lead, {
  required String name,
  required String mandate,
  required String exclusions,
  required List<String> workspaces,
  required List<String> skills,
  required String? defaultEngine,
}) {
  return lead.name != name.trim() ||
      lead.mandate != mandate.trim() ||
      lead.exclusions != exclusions.trim() ||
      !sameLeadList(lead.workspaceRefs, workspaces) ||
      !sameLeadList(lead.skillRefs, skills) ||
      lead.defaultEngine != normalizeLeadEngine(defaultEngine);
}

class LeadEditorAvatarHeader extends StatelessWidget {
  const LeadEditorAvatarHeader({
    super.key,
    required this.avatarKey,
    required this.paletteExpanded,
    required this.colorLabel,
    required this.canEdit,
    required this.onToggle,
  });

  final String avatarKey;
  final bool paletteExpanded;
  final String colorLabel;
  final bool canEdit;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Semantics(
          button: true,
          expanded: paletteExpanded,
          label: '${paletteExpanded ? '收起颜色选择' : '换色'}，$colorLabel',
          excludeSemantics: true,
          onTap: canEdit ? onToggle : null,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              key: const ValueKey<String>('leads.editor.avatarToggle'),
              customBorder: const CircleBorder(),
              onTap: canEdit ? onToggle : null,
              child: LeadAvatar(
                key: const ValueKey<String>('leads.editor.avatarPreview'),
                paletteKey: avatarKey,
                size: LeadAvatar.profileSize,
              ),
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.lg),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                colorLabel,
                key: const ValueKey<String>('leads.editor.paletteName'),
                style: context.textTheme.bodyLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              AppButton(
                key: const ValueKey<String>('leads.editor.changeColor'),
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                icon: AppIcons.appearance,
                label: paletteExpanded ? '收起' : '换色',
                onPressed: canEdit ? onToggle : null,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class LeadIdentityLostView extends StatelessWidget {
  const LeadIdentityLostView({super.key});

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Center(
      key: const ValueKey<String>('leads.editor.identityLost'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              AppIcons.users,
              size: AppSpacing.xxl,
              color: tokens.textTertiary,
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              '当前身份已变化',
              textAlign: TextAlign.center,
              style: context.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: tokens.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              '为避免把负责人写到别的伙伴或账户，页面内容已清空。请返回名册重新打开。',
              textAlign: TextAlign.center,
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
