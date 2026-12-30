part of 'work_discussion_groups.dart';

extension _GroupMessages on _GroupPageState {
  Widget member([RpcValues? person]) {
    final ink = context.tokenColors;
    final self = person == null;
    final label = self ? '我' : '${person['name']}';
    final role = self
        ? ''
        : person['active'] != true
        ? '非在任'
        : person['id'] == data!['owner']
        ? '主办'
        : '负责人';
    final outline = StadiumBorder(
      side: BorderSide(
        color: ink.dividerLine,
        width: PartnerTheme.borderWidthThin,
      ),
    );
    return Semantics(
      button: true,
      child: InkWell(
        customBorder: outline,
        onTap: () => choose(
          self ? label : '$label · $role',
          const {},
          details: true,
          description: self
              ? '发给全群时，所有群成员可见。选择一名收件人后，只有你和对方可以看到这条消息。'
              : '${person['mandate']}',
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          child: Center(
            widthFactor: 1,
            child: DecoratedBox(
              decoration: ShapeDecoration(
                shape: outline,
                color: ink.surfaceRaised,
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  AppSpacing.s1_5,
                  AppSpacing.s1_5,
                  AppSpacing.md,
                  AppSpacing.s1_5,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (self)
                      SizedBox.square(
                        dimension: AppIconSize.xl,
                        child: Icon(
                          AppIcons.user,
                          size: AppIconSize.md,
                          color: ink.textSecondary,
                        ),
                      )
                    else
                      LeadAvatar(
                        key: ValueKey('group.avatar.${person['id']}'),
                        paletteKey: _avatarKey(person),
                        size: AppIconSize.xl,
                      ),
                    const SizedBox(width: AppSpacing.s1_5),
                    Flexible(
                      child: Text.rich(
                        TextSpan(
                          text: label,
                          children: [
                            if (!self)
                              TextSpan(
                                text: '  $role',
                                style: context.textTheme.bodySmall?.copyWith(
                                  color: ink.textSecondary,
                                ),
                              ),
                          ],
                        ),
                        style: context.textTheme.titleSmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget header(RpcValues page) {
    final ink = context.tokenColors;
    final consent =
        _rows(page['topics'])
                .firstWhere((t) => t['id'] == topic.topicId)['consent']
            as RpcValues?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '群成员 · ${people.length + 1} 人',
                style: PartnerTypography.sectionTitleOf(ink),
              ),
            ),
            AppButton.iconButton(
              iconData: AppIcons.refresh,
              semanticLabel: '刷新',
              onPressed: () => load(),
            ),
            AppButton(
              label: '协作',
              variant: AppButtonVariant.secondary,
              size: AppButtonSize.small,
              onPressed: cooperate,
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        Wrap(
          spacing: AppSpacing.s1_5,
          runSpacing: AppSpacing.none,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [member(), for (final p in people) member(p)],
        ),
        const SizedBox(height: AppSpacing.md),
        const _GroupHint('私聊和个人笔记不会发到群里。'),
        const SizedBox(height: AppSpacing.md),
        Divider(height: AppSpacing.dividerWidth, color: ink.dividerLine),
        InkWell(
          onTap: selectTopic,
          borderRadius: BorderRadius.circular(context.shape.radiusMd),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
            child: Row(
              children: [
                Text(
                  '当前话题',
                  style: context.textTheme.labelMedium?.copyWith(
                    color: ink.textSecondary,
                  ),
                ),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Text(
                    topic.title,
                    style: context.textTheme.titleSmall,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Icon(
                  AppIcons.chevronDown,
                  size: AppIconSize.md,
                  color: ink.textSecondary,
                ),
              ],
            ),
          ),
        ),
        if (page['pendingLead'] != null)
          Text('待移交给${name(page['pendingLead'])}，原主办继续负责。'),
        if (page['pendingLead'] case final String pending)
          if (page['stage'] == 'open' &&
              consent?['version'] != page['version'] &&
              people.any((p) => p['id'] == pending && p['active'] == true))
            AppButton(
              label: '重新询问接手',
              variant: AppButtonVariant.secondary,
              onPressed: () => transfer(pending),
            ),
        if (consent != null && consent['version'] == page['version']) ...[
          Text('${name(consent['target'])}愿意接手本事项。'),
          AppButton(
            label: '确认移交',
            onPressed: () => transfer(
              consent['target'] as String,
              consent: consent['operation'] as String,
            ),
          ),
        ],
        if (page['cursor'] case final int more)
          AppButton(
            variant: AppButtonVariant.text,
            label: '查看早前消息',
            onPressed: () => load(cursor: more),
          ),
      ],
    );
  }

  Widget bubble(RpcValues m, RpcValues? question) {
    final ink = context.tokenColors;
    final mine = m['mine'] == true;
    final peer = m['peerId'];
    final replies = (m['replyIds'] as List?)?.map(name).join('、');
    final who = people.where((p) => p['id'] == m['speakerId']).firstOrNull;
    final when = DateTime.tryParse('${m['createdAt']}')?.toLocal();
    final time = when == null
        ? ''
        : MaterialLocalizations.of(context).formatTimeOfDay(
            TimeOfDay.fromDateTime(when),
            alwaysUse24HourFormat: true,
          );
    final detail = peer != null
        ? '仅与${name(peer)}可见'
        : mine && replies != null
        ? '请$replies答复'
        : null;
    final caption = context.textTheme.bodySmall?.copyWith(
      color: ink.textSecondary,
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: mine
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: mine
                ? MainAxisAlignment.end
                : MainAxisAlignment.start,
            children: [
              if (!mine) ...[
                LeadAvatar(paletteKey: _avatarKey(who), size: AppIconSize.xl),
                const SizedBox(width: AppSpacing.sm),
              ],
              Flexible(
                child: Text(
                  '${m['author']}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.textTheme.titleSmall,
                ),
              ),
              if (detail != null) ...[
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: caption,
                  ),
                ),
              ],
              if (time.isNotEmpty) ...[
                const SizedBox(width: AppSpacing.sm),
                Text(time, style: caption),
              ],
            ],
          ),
          const SizedBox(height: AppSpacing.s1_5),
          Padding(
            padding: mine
                ? const EdgeInsets.only(left: AppSpacing.xxl)
                : const EdgeInsets.only(right: AppSpacing.xxl),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: mine ? ink.bubbleUserBg : ink.bubblePartnerBg,
                borderRadius: BorderRadius.circular(context.shape.radiusMd),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.lg,
                  vertical: AppSpacing.md,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (question != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border(
                              left: BorderSide(
                                color: ink.borderStrong,
                                width: PartnerTheme.borderWidthMedium,
                              ),
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.only(left: AppSpacing.sm),
                            child: Text(
                              '回复 · ${question['text']}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: caption,
                            ),
                          ),
                        ),
                      ),
                    SelectableText(
                      '${m['text']}',
                      style: PartnerTypography.chatBody(ink),
                    ),
                    if (m['handedOff'] == true)
                      Text('执行主控已受理协助结果', style: caption),
                    if (m['pending'] == true) Text('等待答复…', style: caption),
                    if (m['error'] != null)
                      Text(
                        '${m['error']}',
                        style: caption?.copyWith(
                          color: context.colorScheme.error,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget body(RpcValues page) {
    final messages = _rows(page['items'])
        .where((m) => m['peerId'] == draft.recipient)
        .toList();
    final questions = {
      for (final m in messages)
        if (m['mine'] == true) m['operationId']: m,
    };
    return AbsorbPointer(
      absorbing: busy,
      child: Column(
        children: [
          Expanded(
            child: PageListEdge(
              child: CustomScrollView(
                controller: scroll,
                key: ValueKey((topic.topicId, draft.recipient)),
                slivers: [
                  SliverToBoxAdapter(child: header(page)),
                  if (messages.isEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.xl,
                        ),
                        child: Text(
                          draft.recipient == null
                              ? '还没有消息，写下第一个问题吧。'
                              : '还没有定向消息。',
                          textAlign: TextAlign.center,
                          style: context.textTheme.bodySmall?.copyWith(
                            color: context.tokenColors.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  SliverList.builder(
                    itemCount: messages.length,
                    itemBuilder: (_, i) {
                      final m = messages[i];
                      return bubble(
                        m,
                        m['mine'] == true ? null : questions[m['operationId']],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
          if (busy) const LinearProgressIndicator(),
          composer(),
        ],
      ),
    );
  }
}
