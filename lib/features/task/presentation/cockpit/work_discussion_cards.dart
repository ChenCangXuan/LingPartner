part of 'work_discussion_page.dart';

class _MessageCard extends StatelessWidget {
  const _MessageCard({
    super.key,
    required this.message,
    required this.snapshot,
    required this.leads,
    required this.onOpenDialogue,
  });

  final CoordinationMessage message;
  final WorkDiscussionSnapshot snapshot;
  final List<Lead> leads;
  final ValueChanged<String> onOpenDialogue;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final senderName = _nameFor(snapshot, leads, message.sender);
    final role = _senderRoleLabel(message.senderRole);
    final own = message.sender == snapshot.ownerId;
    return Padding(
      padding: EdgeInsets.only(
        left: own ? AppSpacing.xl : 0,
        right: own ? 0 : AppSpacing.xl,
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: own ? tokens.primaryTint1 : tokens.surfaceSunken,
          borderRadius: BorderRadius.circular(context.shape.card),
        ),
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              LeadAvatar(
                paletteKey: _leadOf(leads, message.sender)?.avatarKey,
                size: LeadAvatar.signatureSize,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: AppSpacing.xs,
                      runSpacing: AppSpacing.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          senderName,
                          style: PartnerTypography.cardTitle(
                            tokens,
                            size: PartnerTypography.bodyMedium,
                          ),
                        ),
                        Text(
                          role,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: tokens.textSecondary),
                        ),
                        if (message.kind == CoordinationMessageKind.conclusion)
                          _Badge(label: '结论'),
                        if (message.audience == CoordinationAudience.direct)
                          _Badge(
                            label:
                                '只发给 ${_nameFor(snapshot, leads, message.recipient ?? '')}',
                          ),
                        Text(
                          _timeText(message.createdAt),
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: tokens.textSecondary),
                        ),
                      ],
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      message.body,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    if (message.materialRefs.isNotEmpty) ...<Widget>[
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        '共享材料：${message.materialRefs.join('、')}',
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: tokens.textSecondary),
                      ),
                    ],
                    if (_leadOf(leads, message.sender) != null &&
                        message.sender != snapshot.ownerId) ...<Widget>[
                      const SizedBox(height: AppSpacing.xs),
                      AppButton(
                        key: ValueKey(
                          'work.discussion.open-dialogue.${message.id}',
                        ),
                        label: '私聊 $senderName',
                        variant: AppButtonVariant.ghost,
                        size: AppButtonSize.small,
                        onPressed: () => onOpenDialogue(message.sender),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EventCard extends StatelessWidget {
  const _EventCard({
    required this.event,
    required this.snapshot,
    required this.leads,
  });

  final CoordinationEvent event;
  final WorkDiscussionSnapshot snapshot;
  final List<Lead> leads;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final recipient = event.recipient == 'group'
        ? '群成员'
        : _nameFor(snapshot, leads, event.recipient);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Text(
              '${_eventLabel(event.verb)} · ${_nameFor(snapshot, leads, event.sender)} → $recipient',
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: tokens.textPrimary),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text(
            _timeText(event.createdAt),
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: tokens.textSecondary),
          ),
        ],
      ),
    );
  }
}
