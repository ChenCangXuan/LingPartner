/// 电脑工具箱：定时任务列表、执行历史与编辑弹层。
part of '../remote_toolbox_page.dart';

extension _RemoteToolboxSchedulesTab on _RemoteToolboxPageState {
  Future<void> _loadSchedules() async {
    final _ToolboxSource? source = _currentSource;
    if (source == null) return;
    final int request = ++_scheduleRead;
    bool isCurrent() => _isCurrentSource(source) && request == _scheduleRead;
    _updateState(() {
      _loadingSchedules = true;
      _schedulesError = null;
    });
    try {
      final List<ScheduleTask> list = await source.gateway.scheduleCatalog();
      if (!isCurrent()) return;
      final bool needsName = _schedulesSource != source;
      _updateState(() {
        _schedulesSource = source;
        _schedules = list;
        _loadingSchedules = false;
      });
      if (needsName) unawaited(_resolveHostName(source));
    } on Object {
      if (!isCurrent()) return;
      _updateState(() {
        _loadingSchedules = false;
        _schedulesError = '读取电脑定时任务失败';
      });
    }
  }

  bool _canUseSchedule(_ToolboxSource source, ScheduleTask task) =>
      _isCurrentSource(source) &&
      _schedulesSource == source &&
      _schedules.any((ScheduleTask item) => identical(item, task));

  void _noticeOldSchedule() {
    if (mounted) {
      AppToast.show(
        context,
        message: '操作未执行：电脑连接或任务已变化，请重新打开定时任务',
        type: ToastType.info,
      );
    }
  }

  Future<void> _showScheduleHistory(
    _ToolboxSource source,
    ScheduleTask task,
  ) async {
    if (!_canUseSchedule(source, task)) {
      _noticeOldSchedule();
      return;
    }
    await AppBottomSheet.show<void>(
      context,
      title: '执行历史',
      subtitle: task.title,
      child: _ScheduleHistoryBody(
        load: () => source.gateway.scheduleHistory(task),
        isCurrent: () => _canUseSchedule(source, task),
        sourceRevision: _scheduleConnectionRevision,
      ),
    );
  }

  Future<void> _editScheduleSheet(
    _ToolboxSource source,
    ScheduleTask task,
  ) async {
    if (!_canUseSchedule(source, task)) {
      _noticeOldSchedule();
      return;
    }
    await AppBottomSheet.show<void>(
      context,
      title: '编辑定时任务',
      subtitle: task.kind,
      child: _ScheduleEditorSheetBody(
        task: task,
        onSave: (String? nextTitle, String nextPrompt) {
          Navigator.of(context).pop();
          unawaited(_saveSchedule(source, task, nextTitle, nextPrompt));
        },
      ),
    );
  }

  Future<void> _saveSchedule(
    _ToolboxSource source,
    ScheduleTask task,
    String? nextTitle,
    String nextPrompt,
  ) async {
    if (!_canUseSchedule(source, task)) {
      _noticeOldSchedule();
      return;
    }
    try {
      final ScheduleUpdate res = await source.gateway.updateSchedule(
        task,
        title: nextTitle,
        prompt: nextPrompt,
      );
      if (!mounted || !_isCurrentSource(source)) return;
      if (res.updated) {
        AppToast.show(context, message: '已更新定时任务', type: ToastType.success);
        unawaited(_loadSchedules());
      } else {
        AppToast.show(
          context,
          message: res.message ?? '定时任务未能更新',
          type: ToastType.error,
        );
      }
    } on Object {
      if (mounted && _isCurrentSource(source)) {
        AppToast.show(context, message: '更新定时任务失败', type: ToastType.error);
      }
    }
  }

  Future<void> _confirmScheduleDelete(
    _ToolboxSource source,
    ScheduleTask task,
  ) async {
    if (!_canUseSchedule(source, task)) {
      _noticeOldSchedule();
      return;
    }
    final pending = (source, task);
    if (!_scheduleDeletePending.add(pending)) return;
    try {
      final confirmed = await AppConfirmDialog.show(
        context,
        title: '删除定时任务',
        content: '将删除「${task.title}」及其执行历史记录。',
        confirmLabel: '删除',
        destructive: true,
        irreversible: true,
      );
      if (confirmed == true) await _deleteSchedule(source, task);
    } finally {
      _scheduleDeletePending.remove(pending);
    }
  }

  Future<void> _deleteSchedule(_ToolboxSource source, ScheduleTask task) async {
    if (!_canUseSchedule(source, task)) {
      _noticeOldSchedule();
      return;
    }
    try {
      final bool deleted = await source.gateway.deleteSchedule(task);
      if (!mounted || !_isCurrentSource(source)) return;
      if (!deleted) {
        AppToast.show(context, message: '删除定时任务失败', type: ToastType.error);
        return;
      }
      _updateState(
        () => _schedules = [
          for (final item in _schedules)
            if (!identical(item, task)) item,
        ],
      );
      AppToast.show(context, message: '已删除定时任务', type: ToastType.success);
      unawaited(_loadSchedules());
    } on Object {
      if (mounted && _isCurrentSource(source)) {
        AppToast.show(context, message: '删除定时任务失败', type: ToastType.error);
      }
    }
  }

  String _filterLabel(_ScheduleFilter filter) => switch (filter) {
    _ScheduleFilter.all => '全部排程',
    _ScheduleFilter.running => '仍有计划',
    _ScheduleFilter.finished => '已结束',
  };

  Widget _buildSchedulesTab(PartnerTokenColors tokens, _ToolboxSource source) {
    // 同一连接的刷新不闪空；换机或旧请求则完全不展示原目录。
    final current = _schedulesSource == source
        ? _schedules
        : const <ScheduleTask>[];
    if (_loadingSchedules && current.isEmpty) {
      return const AppLoadingState(message: '正在读取定时任务');
    }
    final query = _scheduleSearchCtrl.text.trim().toLowerCase();
    final visible = current
        .where((task) {
          final running = _isScheduleRunning(task);
          return switch (_scheduleFilter) {
                _ScheduleFilter.all => true,
                _ScheduleFilter.running => running,
                _ScheduleFilter.finished => !running,
              } &&
              (query.isEmpty ||
                  task.title.toLowerCase().contains(query) ||
                  task.prompt.toLowerCase().contains(query) ||
                  _scheduleRuleOf(task).toLowerCase().contains(query));
        })
        .toList(growable: false);
    return Column(
      children: [
        if (current.isNotEmpty) _scheduleToolbar(tokens, visible.length),
        if (_schedulesError != null)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
            ),
            child: Row(
              children: [
                Expanded(child: Text(_schedulesError!)),
                AppButton(
                  label: '重新读取',
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  onPressed: () => unawaited(_loadSchedules()),
                ),
              ],
            ),
          ),
        Expanded(
          child: visible.isEmpty
              ? Center(
                  child: Text(
                    current.isNotEmpty
                        ? '没有符合条件的定时任务'
                        : _schedulesError == null
                        ? '当前电脑没有已配置的定时任务'
                        : '本次尚未读取到排程',
                    style: TextStyle(
                      fontSize: PartnerTypography.bodyMedium,
                      color: tokens.textSecondary,
                    ),
                  ),
                )
              : ListView.builder(
                  key: PageStorageKey<int>(_linkEpoch),
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.pageMargin,
                    0,
                    AppSpacing.pageMargin,
                    AppSpacing.xl,
                  ),
                  itemCount: visible.length,
                  itemBuilder: (context, index) => _buildScheduleRow(
                    tokens,
                    source,
                    visible[index],
                    changeCadence:
                        index > 0 &&
                        visible[index - 1].recurring !=
                            visible[index].recurring,
                  ),
                ),
        ),
      ],
    );
  }

  Widget _scheduleToolbar(PartnerTokenColors tokens, int count) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.pageMargin,
      AppSpacing.xs,
      AppSpacing.pageMargin,
      AppSpacing.xs,
    ),
    child: Row(
      children: [
        Expanded(
          child: _scheduleSearchOpen
              ? RemoteSearchField(
                  key: const ValueKey('remote.toolbox.schedule.search'),
                  controller: _scheduleSearchCtrl,
                  hint: '标题、正文或规则',
                  focusNode: _scheduleSearchFocus,
                  showSearchIcon: false,
                  onChanged: (_) => _updateState(() {}),
                  onSubmitted: (_) => FocusScope.of(context).unfocus(),
                )
              : Wrap(
                  spacing: AppSpacing.sm,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('任务单', style: PartnerTypography.cardTitle(tokens)),
                    Text(
                      '$count 项',
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        color: tokens.textSecondary,
                      ),
                    ),
                  ],
                ),
        ),
        const SizedBox(width: AppSpacing.sm),
        AppOverflowMenu(
          key: const ValueKey('remote.toolbox.schedule.filter'),
          tooltip: '排程状态：${_filterLabel(_scheduleFilter)}',
          items: [
            for (final filter in _ScheduleFilter.values)
              AppOverflowMenuItem(
                label: _filterLabel(filter),
                selected: filter == _scheduleFilter,
                onTap: () => _updateState(() => _scheduleFilter = filter),
              ),
          ],

          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: PartnerTheme.sizeTouchTarget,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _filterLabel(_scheduleFilter),
                  style: TextStyle(color: tokens.textSecondary),
                ),
                const SizedBox(width: AppSpacing.xs),
                const Icon(AppIcons.chevronDown, size: AppIconSize.sm),
              ],
            ),
          ),
        ),
        RemoteIconAction(
          key: const ValueKey('remote.toolbox.schedule.searchToggle'),
          icon: _scheduleSearchOpen ? AppIcons.close : AppIcons.search,
          label: _scheduleSearchOpen ? '退出排程搜索' : '搜索排程',
          onPressed: _toggleScheduleSearch,
        ),
      ],
    ),
  );

  Widget _buildScheduleRow(
    PartnerTokenColors tokens,
    _ToolboxSource source,
    ScheduleTask task, {
    required bool changeCadence,
  }) {
    final running = _isScheduleRunning(task);
    final overdue = task.active && !running && task.scheduledAt != null;
    final statusColor = running ? tokens.statusSuccess : tokens.textSecondary;
    final (time, cadence, rule, unit) = _scheduleReading(task);
    final note = overdue ? '仍标记启用 · $rule' : rule;
    final suffix = '${task.sessionId ?? ''}:${task.id}';
    final caption = TextStyle(
      fontSize: PartnerTypography.caption,
      color: tokens.textSecondary,
    );
    return Padding(
      key: ValueKey('remote.toolbox.schedule.row.$suffix'),
      padding: EdgeInsets.only(
        top: changeCadence ? AppSpacing.xl : AppSpacing.md,
        bottom: AppSpacing.sm,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: PartnerTheme.sizeTouchTarget + AppSpacing.sm,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (time.isNotEmpty)
                  _ScheduleClockLabel(time, unit: unit, caption: caption),
                Text(cadence, style: caption),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Text(
                        task.title,
                        style: PartnerTypography.cardTitle(tokens),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Text(
                      running
                          ? '仍有计划'
                          : overdue
                          ? '已过期'
                          : '已结束',
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        color: statusColor,
                      ),
                    ),
                  ],
                ),
                if (note.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Text(note, style: caption),
                ],
                const SizedBox(height: AppSpacing.sm),
                Text(
                  task.prompt,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    color: tokens.textSecondary,
                  ),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    _ScheduleHistoryLink(
                      key: ValueKey('remote.toolbox.schedule.history.$suffix'),
                      onTap: () =>
                          unawaited(_showScheduleHistory(source, task)),
                    ),
                    AppOverflowMenu(
                      key: ValueKey('remote.toolbox.schedule.menu.$suffix'),
                      tooltip: '管理${task.title}',
                      items: [
                        AppOverflowMenuItem(
                          icon: AppIcons.edit,
                          label: '编辑',
                          onTap: () =>
                              unawaited(_editScheduleSheet(source, task)),
                        ),
                        AppOverflowMenuItem(
                          icon: AppIcons.delete,
                          label: '删除',
                          isDestructive: true,
                          onTap: () =>
                              unawaited(_confirmScheduleDelete(source, task)),
                        ),
                      ],

                      child: const SizedBox.square(
                        dimension: PartnerTheme.sizeTouchTarget,
                        child: Icon(AppIcons.more),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  (String, String, String, String?) _scheduleReading(ScheduleTask task) {
    final rule = _scheduleRuleOf(task);
    final delay = task.afterSeconds ?? 0;
    return switch (task.kind) {
      'daily' => (task.time ?? '', '每天', task.timeZone ?? '', null),
      'weekly' => (
        task.time ?? '',
        _scheduleWeekdays(task),
        task.timeZone ?? '',
        null,
      ),
      'after' => (
        '${delay >= 60 ? delay ~/ 60 : delay}',
        '延时',
        '到期后投递一次',
        delay >= 60 ? '分钟' : '秒',
      ),
      'at' => switch (task.scheduledAt?.toLocal()) {
        final DateTime at => (
          _scheduleClock(at),
          '${at.month}月${at.day}日',
          '指定时刻投递一次',
          null,
        ),
        _ => ('', '单次', rule, null),
      },
      'cron' => ('Cron', '周期', rule, null),
      _ => ('', '周期', rule, null),
    };
  }

  /// 定时任务是否仍在投递：启用且仍有计划的才标「仍有计划」，一次性任务投递完即结束。
  bool _isScheduleRunning(ScheduleTask task) {
    if (!task.active) return false;
    final DateTime? next = task.scheduledAt;
    if (next == null) return task.recurring;
    return next.isAfter(DateTime.now());
  }

  /// 把 kind 与各时间字段拼成一句可读规则，搜索框也按这句匹配。
  String _scheduleRuleOf(ScheduleTask task) {
    switch (task.kind) {
      case 'after':
        final int seconds = task.afterSeconds ?? 0;
        return seconds >= 60 ? '${seconds ~/ 60} 分钟后执行一次' : '$seconds 秒后执行一次';
      case 'every':
        final int seconds = task.everySeconds ?? 0;
        if (seconds >= 3600 && seconds % 3600 == 0) {
          return '每 ${seconds ~/ 3600} 小时一次';
        }
        if (seconds >= 60) return '每 ${seconds ~/ 60} 分钟一次';
        return '每 $seconds 秒一次';
      case 'at':
        final DateTime? at = task.scheduledAt?.toLocal();
        return at == null ? '指定时刻执行一次' : '${_formatScheduleMoment(at)} 执行一次';
      case 'daily':
        return '每天 ${task.time ?? '--:--'}${task.timeZone == null ? '' : '（${task.timeZone}）'}';
      case 'weekly':
        return '${_scheduleWeekdays(task)} ${task.time ?? '--:--'}${task.timeZone == null ? '' : '（${task.timeZone}）'}';
      case 'cron':
        return 'cron ${task.expression ?? '--'}${task.timeZone == null ? '' : '（${task.timeZone}）'}';
      default:
        return task.kind;
    }
  }

  String _scheduleWeekdays(ScheduleTask task) {
    const names = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    return task.weekdays.isEmpty
        ? '每周'
        : '每${task.weekdays.map((d) => names[(d - 1).clamp(0, 6)]).join('、')}';
  }

  String _scheduleClock(DateTime moment) =>
      '${moment.hour.toString().padLeft(2, '0')}:${moment.minute.toString().padLeft(2, '0')}';

  String _formatScheduleMoment(DateTime moment) =>
      '${moment.month} 月 ${moment.day} 日 ${_scheduleClock(moment)}';
}

class _ScheduleHistoryBody extends StatefulWidget {
  const _ScheduleHistoryBody({
    required this.load,
    required this.isCurrent,
    required this.sourceRevision,
  });

  final Future<ScheduleHistory> Function() load;
  final bool Function() isCurrent;
  final ValueNotifier<int> sourceRevision;

  @override
  State<_ScheduleHistoryBody> createState() => _ScheduleHistoryBodyState();
}

class _ScheduleHistoryBodyState extends State<_ScheduleHistoryBody> {
  bool _reading = false;
  ScheduleHistory? _history;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
  }

  Future<void> _read() async {
    if (_reading || !widget.isCurrent()) return;
    setState(() => _reading = true);
    ScheduleHistory? result;
    try {
      result = await widget.load();
    } on Object {
      // 读取失败不等于没有记录。
    }
    if (!mounted) return;
    setState(() {
      _reading = false;
      _history = widget.isCurrent() ? result : null;
    });
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: widget.sourceRevision,
    builder: (context, _, _) {
      if (!widget.isCurrent()) {
        return const Text('电脑连接已变化，请关闭后重新打开执行历史');
      }
      if (_reading) return const AppLoadingState(message: '正在读取执行历史');
      final history = _history;
      if (history == null || history.missing != null) {
        return AppEmptyState(
          size: EmptyStateSize.section,
          icon: AppIcons.history,
          title: history == null ? '读取定时历史失败' : '电脑未返回此定时任务的执行历史',
          primaryActionLabel: '重试读取',
          onPrimaryAction: () => unawaited(_read()),
        );
      }
      final tokens = context.tokenColors;
      final secondary = TextStyle(
        fontSize: PartnerTypography.caption,
        color: tokens.textSecondary,
      );
      String moment(DateTime? time) =>
          time?.toLocal().toString().substring(0, 19) ?? '时间未记录';
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (history.runs.isEmpty)
            const AppEmptyState(
              size: EmptyStateSize.section,
              icon: AppIcons.history,
              title: '暂无历史执行记录',
            ),
          for (final run in history.runs.take(10))
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.md),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('触达：${moment(run.deliveredAt)}'),
                  if (run.scheduledAt != null)
                    Text('计划：${moment(run.scheduledAt)}', style: secondary),
                  if (run.prompt?.trim().isNotEmpty ?? false)
                    Padding(
                      padding: const EdgeInsets.only(top: AppSpacing.xs),
                      child: Text(run.prompt!.trim()),
                    ),
                ],
              ),
            ),
          if (history.runs.isNotEmpty) Text('触达记录不表示任务执行成功。', style: secondary),
          if (history.pruned) Text('电脑已清理更早的历史记录。', style: secondary),
        ],
      );
    },
  );
}

class _ScheduleEditorSheetBody extends StatefulWidget {
  const _ScheduleEditorSheetBody({required this.task, required this.onSave});

  final ScheduleTask task;
  final void Function(String? title, String prompt) onSave;

  @override
  State<_ScheduleEditorSheetBody> createState() =>
      _ScheduleEditorSheetBodyState();
}

class _ScheduleEditorSheetBodyState extends State<_ScheduleEditorSheetBody> {
  late final TextEditingController _titleCtrl = TextEditingController(
    text: widget.task.title,
  );
  late final TextEditingController _promptCtrl = TextEditingController(
    text: widget.task.prompt,
  );

  @override
  void dispose() {
    _titleCtrl.dispose();
    _promptCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppInput(controller: _titleCtrl, label: '标题'),
        const SizedBox(height: AppSpacing.md),
        AppInput(controller: _promptCtrl, label: '执行内容', maxLines: 4),
        const SizedBox(height: AppSpacing.lg),
        RemoteTextSubmit(
          controller: _promptCtrl,
          label: '保存修改',
          onSubmit: (nextPrompt) {
            final nextTitle = _titleCtrl.text.trim();
            widget.onSave(nextTitle.isEmpty ? null : nextTitle, nextPrompt);
          },
        ),
      ],
    );
  }
}
