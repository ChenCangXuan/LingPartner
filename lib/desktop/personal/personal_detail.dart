part of 'desktop_personal_page.dart';

extension _TaskDetail on _PersonalState {
  Widget _details(TaskRow t) {
    final children = _data.children[t.id] ?? const <TaskRow>[];
    final start = t.plannedStart;
    final parent = _data.tasks[t.parentTaskId];
    final done = _done(t);
    final repeat = !Recurrence.isNone(t.recurrence);
    final date = start == null
        ? '未排期'
        : [
            if (start.year != _today.year) '${start.year}年',
            _monthDay(start),
            _weekday(start),
            if (_time(t) != '全天') _time(t),
          ].join(' ');
    final properties = [if (t.priority == 'high') '高优先级', if (repeat) '重复'];
    final menu = [
      if (widget.onReminder != null)
        AppOverflowMenuItem(
          icon: AppIcons.bell,
          label: '提醒',
          onTap: () => widget.onReminder!(t.id),
        ),
      if (widget.onAttachments != null)
        AppOverflowMenuItem(
          icon: AppIcons.paperclip,
          label: '附件',
          onTap: () => widget.onAttachments!(t.id),
        ),
      AppOverflowMenuItem(
        icon: AppIcons.delete,
        label: '删除',
        isDestructive: true,
        dividerBefore:
            widget.onReminder != null || widget.onAttachments != null,
        onTap: () => _delete([t]),
      ),
    ];
    const inset = AppSpacing.space5;
    return Column(
      key: const ValueKey('personal.details'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          child: Row(
            children: [
              _completion(t),
              Expanded(
                child: Text(
                  done ? '已完成' : '待完成',
                  style: _small,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              AppButton(
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                icon: AppIcons.edit,
                label: '编辑',
                onPressed: () => _edit(task: t),
              ),
              AppOverflowMenu(tooltip: '更多待办操作', items: menu),
              _icon('关闭', AppIcons.close, () => _update(() => _detail = null)),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            primary: false,
            key: ValueKey(t.id),
            padding: const EdgeInsets.only(
              left: inset,
              right: inset,
              bottom: inset,
              top: AppSpacing.sm,
            ),
            children: [
              if (parent != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                  child: InkWell(
                    onTap: () => _open(parent),
                    child: Row(
                      children: [
                        Icon(
                          AppIcons.chevronLeft,
                          color: _muted,
                          size: AppIconSize.sm,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Expanded(
                          child: Text(
                            '上级 · ${parent.title}',
                            style: _small,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              SelectableText(
                t.title,
                contextMenuBuilder: AppTextSelectionMenu.editable,
                style: context.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                  height: PartnerLayout.headlineLeading,
                ),
              ),
              if (properties.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.sm),
                  child: Text(
                    properties.join(' · '),
                    style: _small.copyWith(
                      color: t.priority == 'high' ? _colors.error : _muted,
                    ),
                  ),
                ),
              const SizedBox(height: AppSpacing.md),
              _detailField(
                AppIcons.calendar,
                date,
                '改期',
                () => _reschedule([t]),
              ),
              _detailField(
                AppIcons.folder,
                _data.path(t),
                '移动',
                () => _move([t]),
              ),
              if (t.content.trim().isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.lg),
                  child: SelectableText(
                    t.content,
                    contextMenuBuilder: AppTextSelectionMenu.editable,
                    style: context.textTheme.bodyMedium?.copyWith(
                      height: PartnerLayout.rowLeading,
                    ),
                  ),
                ),
              Divider(height: AppSpacing.xxl, color: _rule),
              Row(
                children: [
                  Text(
                    '子任务',
                    style: context.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (children.isNotEmpty) ...[
                    const SizedBox(width: AppSpacing.sm),
                    Text(
                      '${children.where(_done).length}/${children.length}',
                      style: _small,
                    ),
                  ],
                  const Spacer(),
                  _icon('添加子任务', AppIcons.add, () => _edit(parent: t)),
                ],
              ),
              for (final child in children) _detailChild(child),
            ],
          ),
        ),
        Divider(height: AppSpacing.hairline, color: _rule),
        Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Row(
            children: [
              Expanded(
                child: AppButton(
                  variant: AppButtonVariant.secondary,
                  label: '问伙伴',
                  onPressed: () => _share([t], false),
                ),
              ),
              const SizedBox(width: AppSpacing.buttonGap),
              Expanded(
                child: Tooltip(
                  message: '交办前可核对内容，原待办会保留',
                  child: AppButton(
                    label: '交给伙伴',
                    onPressed: () => _share([t], true),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _detailField(
    IconData icon,
    String value,
    String action,
    VoidCallback onTap,
  ) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(context.shape.radiusXs),
    child: ConstrainedBox(
      constraints: const BoxConstraints(
        minHeight: AppSpacing.dateFieldRowHeight,
      ),
      child: Row(
        children: [
          Icon(icon, size: AppIconSize.md, color: _muted),
          const SizedBox(width: AppSpacing.s2_5),
          Expanded(child: Text(value, style: context.textTheme.bodyMedium)),
          const SizedBox(width: AppSpacing.sm),
          Text(action, style: _small),
        ],
      ),
    ),
  );

  Widget _detailChild(TaskRow task) {
    final date = task.plannedStart;
    final done = _done(task);
    final label = date == null
        ? '未排期'
        : [
            _date(date) == _today
                ? '今天'
                : _date(date) == _add(_today, 1)
                ? '明天'
                : _monthDay(date),
            if (_time(task) != '全天') _time(task),
          ].join(' ');
    return Row(
      children: [
        Expanded(
          child: InkWell(
            onTap: () => _open(task),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2_5),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    task.title,
                    style: context.textTheme.bodyMedium?.copyWith(
                      color: done ? _muted : _colors.onSurface,
                      decoration: done ? TextDecoration.lineThrough : null,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(label, style: _small),
                ],
              ),
            ),
          ),
        ),
        _completion(task),
      ],
    );
  }
}
