part of 'work_discussion_page.dart';

class _BlockedNotice extends StatelessWidget {
  const _BlockedNotice({required this.reason});

  final String reason;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.surfaceSunken,
        border: Border(
          top: BorderSide(
            color: tokens.dividerLine,
            width: AppSpacing.dividerWidth,
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Text(
            '现在不能发言：$reason',
            key: const ValueKey('work.discussion.blocked'),
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: tokens.textSecondary),
          ),
        ),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.primaryTint1,
        borderRadius: BorderRadius.circular(context.shape.pill),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.xs,
          vertical: AppSpacing.half,
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: tokens.primaryText),
        ),
      ),
    );
  }
}

Lead? _leadOf(List<Lead> leads, String id) {
  for (final lead in leads) {
    if (lead.id == id) return lead;
  }
  return null;
}

String _nameFor(WorkDiscussionSnapshot snapshot, List<Lead> leads, String id) {
  if (snapshot.ownerId == id) return '我';
  final lead = _leadOf(leads, id);
  if (lead != null) return lead.name;
  return '群成员';
}

String _roleLabel(WorkDiscussionRole role) => switch (role) {
  WorkDiscussionRole.owner => '用户',
  WorkDiscussionRole.lead => '负责人',
  WorkDiscussionRole.helper => '协作',
  WorkDiscussionRole.verifier => '复核',
  WorkDiscussionRole.unknown => '成员',
};

String _senderRoleLabel(String raw) => switch (raw) {
  'owner' => '用户',
  'lead' => '负责人',
  'helper' => '协作',
  'verifier' => '复核',
  _ => '成员',
};

String _eventLabel(String verb) => switch (verb) {
  'invite' => '邀请加入讨论',
  'share' => '分享材料',
  'assign' => '派发正式交付',
  'submitResult' => '提交工作结果',
  'requestCheck' => '请求独立复核',
  'transfer' => '移交执行',
  'discuss' => '群聊',
  'conclude' => '记录结论',
  _ => '协调记录',
};

String _timeText(DateTime raw) {
  final time = raw.toLocal();
  final hour = time.hour.toString().padLeft(2, '0');
  final minute = time.minute.toString().padLeft(2, '0');
  return '${time.month}月${time.day}日 $hour:$minute';
}

String _reasonText(String? reason) => switch (reason) {
  'coordination-unavailable' => '当前连接没有可用的协调服务',
  'discussion-not-proven' => '当前连接没有证明可以在这里发言',
  'discussion-not-member' => '你不在这个群的讨论成员中',
  'lead-unproven' => '这件事还没有在任负责人，群聊暂时不能发言',
  'authorization' => '查看权限已撤回',
  'channel-unproven' => '当前连接还没有证明身份',
  'stale' => '这件事刚刚有更新，请返回详情后重新打开',
  'closed' => '这件事已经结束，群聊只保留历史记录',
  'message-empty' => '先写一条消息再发送',
  'message-too-long' => '这条消息太长了，请精简后再发',
  'send-failed' => '这次没有发出去，请稍后重试',
  _ => '这次没有发出去，请稍后重试',
};
