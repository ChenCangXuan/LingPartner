import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../worker/work_runtime.dart'
    show WorkDiscussionMember, WorkDiscussionSnapshot;

/// 群聊收件人选择与收件范围预览。
class WorkDiscussionAudienceBar extends StatelessWidget {
  const WorkDiscussionAudienceBar({
    super.key,
    required this.recipient,
    required this.members,
    required this.snapshot,
    required this.isLeadMember,
    required this.labelFor,
    required this.onChanged,
  });

  final String? recipient;
  final List<WorkDiscussionMember> members;
  final WorkDiscussionSnapshot snapshot;
  final bool Function(String id) isLeadMember;
  final String Function(String id) labelFor;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final String scopeText = recipient == null
        ? '发给全群 · ${snapshot.members.length} 人可见'
        : '只发给 ${labelFor(recipient!)}，其他群成员看不到这条';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            key: const ValueKey('work.discussion.audience.bar'),
            children: <Widget>[
              AppButton(
                key: const ValueKey('work.discussion.audience.group'),
                label: '全群',
                variant: AppButtonVariant.ghost,
                size: AppButtonSize.small,
                isSelected: recipient == null,
                onPressed: recipient == null ? null : () => onChanged(null),
              ),
              for (final member in members)
                if (!member.isViewer && isLeadMember(member.id))
                  AppButton(
                    key: ValueKey('work.discussion.audience.${member.id}'),
                    label: labelFor(member.id),
                    variant: AppButtonVariant.ghost,
                    size: AppButtonSize.small,
                    isSelected: recipient == member.id,
                    onPressed: recipient == member.id
                        ? null
                        : () => onChanged(member.id),
                  ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          scopeText,
          key: const ValueKey('work.discussion.audience.preview'),
          style: PartnerTypography.chatBody(tokens).copyWith(
            fontSize: PartnerTypography.bodySmall,
            color: recipient == null
                ? tokens.textSecondary
                : tokens.primaryText,
          ),
        ),
      ],
    );
  }
}
