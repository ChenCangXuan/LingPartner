part of 'desktop_works_page.dart';

extension _DesktopWorksBody on DesktopWorksPageState {
  Widget _detailSurface(BuildContext context, {required bool compact}) {
    final id = _selectedId;
    final links = id == null ? const DesktopWorkLinks() : _links(id);
    final active = _threadId;
    final retained = active ?? _lastThread;
    final visible =
        _detail != null &&
        active != null &&
        links.threads.any((t) => t.id == active);
    final document =
        _detail != null &&
        _detail!['stage'] == 'done' &&
        links.readResult != null &&
        links.resultNames.isNotEmpty &&
        links.versions.isNotEmpty;
    return ColoredBox(
      key: const ValueKey<String>('desktop.work.detail'),
      color: context.tokenColors.surfaceBase,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: visible,
            child: ExcludeFocus(
              excluding: visible,
              child: !document
                  ? _detailBody(context, compact: compact)
                  : !widget.active || visible
                  ? const SizedBox.shrink()
                  : _WorkReader(
                      key: ValueKey((
                        id,
                        _detail!['version'],
                        Object.hashAll(links.resultNames),
                      )),
                      owner: this,
                      links: links,
                      detail: _detail!,
                      compact: compact,
                    ),
            ),
          ),
          if (_detail != null &&
              retained != null &&
              links.threads.any((t) => t.id == retained))
            Offstage(
              offstage: !visible,
              child: ExcludeFocus(
                excluding: !visible,
                child: TickerMode(
                  enabled: visible,
                  child: Builder(
                    builder: (context) {
                      final pane = WorkThreadPane(
                        key: ValueKey(id),
                        workTitle: _workLabel(_detail!),
                        threads: links.threads,
                        selectedId: retained,
                        onSelect: _showThread,
                        onBack: () => _showThread(null),
                      );
                      return links.threads.every(
                            (thread) => thread.revision != null,
                          )
                          ? PartnerReadingPane(child: pane)
                          : pane;
                    },
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _detailBody(BuildContext context, {required bool compact}) {
    final tokens = context.tokenColors;
    final type = Theme.of(context).textTheme;
    final detail = _creating ? null : _detail;
    final frozen = detail?['stopped'] == true;
    final stage = detail?['stage'];
    final phase = detail?['phase'];
    final title = detail?['title'] as String?;
    final closed = stage == 'done' || stage == 'cancelled';
    final links = detail == null
        ? const DesktopWorkLinks()
        : _links(detail['workId'] as String);
    final lead = links.leadName ?? _lead;
    final updated = _workDate(detail?['updatedAt']);
    final due = _workDate(detail?['dueAt']);
    final pending =
        ((detail?['questions'] as int?) ?? 0) +
        ((detail?['pendingOperations'] as int?) ?? 0);
    final waitingThreads = links.threads.where((t) => t.needsDecision).toList();
    final needsDecision =
        pending > 0 ||
        detail?['group'] == 'decisions' ||
        waitingThreads.isNotEmpty ||
        links.onDecide != null;
    final dirty = _drafts.containsKey(_selectedId);
    final hasResult = stage == 'done' && links.onOpenResults != null;
    final prioritizeContact =
        !closed &&
        !needsDecision &&
        !dirty &&
        phase != 'paused' &&
        links.onRun == null &&
        links.threads.isEmpty;
    final ask = widget.onAskAboutWork == null || detail == null
        ? widget.onAsk
        : (String title) =>
              widget.onAskAboutWork!(detail['workId'] as String, title);
    final ownerId =
        links.leadId ?? (_lead == null ? null : detail?['owner'] as String?);
    final contact =
        lead != null &&
            ownerId != null &&
            widget.onDiscuss != null &&
            title != null &&
            detail != null
        ? () => widget.onDiscuss!(detail['workId'] as String, title, ownerId)
        : null;
    final discuss =
        links.onDiscuss ??
        (widget.onDiscuss != null && detail != null && title != null
            ? () => widget.onDiscuss!(detail['workId'] as String, title, null)
            : null);
    final supporting = <Widget>[
      if (detail != null) ...[
        if (!hasResult) _materials(context, detail, links),
        if (closed) ...[
          const SizedBox(height: AppSpacing.lg),
          Divider(height: AppSpacing.hairline, color: tokens.dividerSubtle),
          PartnerDisclosure(
            key: ValueKey(('agreement', _selectedId, detail['rev'])),
            title: '交办约定',
            icon: AppIcons.fileDoc,
            child: SelectableText(
              detail['text'] as String? ?? '',
              contextMenuBuilder: AppTextSelectionMenu.editable,
              style: type.bodyLarge,
            ),
          ),
          if (dirty) ...[
            _message(context, '有未保存的修改'),
            SelectableText(
              _draft.text,
              contextMenuBuilder: AppTextSelectionMenu.editable,
            ),
          ],
          if (links.threads.isNotEmpty)
            PartnerDisclosure(
              key: ValueKey(('threads', _selectedId)),
              title: '执行会话',
              detail: '${links.threads.length} 场',
              icon: AppIcons.message,
              child: WorkThreadList(
                threads: links.threads,
                onOpen: _showThread,
              ),
            ),
          if (stage == 'done') ...[
            const SizedBox(height: AppSpacing.lg),
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                key: const ValueKey<String>('desktop.work.reopen'),
                variant: AppButtonVariant.neutralText,
                label: '重新打开',
                onPressed: _busy ? null : () => _workAction('reopen'),
              ),
            ),
          ],
        ] else if (links.threads.isNotEmpty || links.onNewThread != null) ...[
          PartnerSection(
            title: links.threads.isEmpty
                ? '执行会话'
                : '执行会话　${links.threads.length}',
            trailing: links.onNewThread == null
                ? null
                : AppButton(
                    label: '新建会话',
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: dirty || _busy
                        ? null
                        : () async {
                            final work = _selectedId;
                            final id = await links.onNewThread!();
                            if (mounted &&
                                work == _selectedId &&
                                id != null &&
                                work != null) {
                              _expanded.add(work);
                              _showThread(id);
                            }
                          },
                  ),
            child: links.threads.isEmpty
                ? Text(
                    '选择执行工具，围绕这件事单独开一场会话。',
                    style: type.bodyMedium?.copyWith(
                      color: tokens.textSecondary,
                    ),
                  )
                : WorkThreadList(threads: links.threads, onOpen: _showThread),
          ),
        ],
      ],
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final aside =
            supporting.isNotEmpty && box.maxWidth >= DesktopDetailMetrics.split;
        return DesktopDetailFrame(
          header: DesktopDetailHeader(
            title: _creating
                ? '想要什么结果？'
                : title == null
                ? '交办详情'
                : _workLabel(detail!),
            leading: compact
                ? IconButton(
                    key: const ValueKey('desktop.work.listBack'),
                    tooltip: '返回列表',
                    icon: const Icon(
                      AppIcons.chevronLeft,
                      size: AppIconSize.lg,
                    ),
                    onPressed: _busy ? null : _backToList,
                  )
                : null,
            actions: [
              if (_creating && _parkedDrafts.isNotEmpty)
                AppButton(
                  key: const ValueKey('desktop.work.drafts'),
                  variant: AppButtonVariant.neutralText,
                  label: '其他草稿 · ${_parkedDrafts.length}',
                  onPressed: _busy
                      ? null
                      : () async {
                          final result =
                              await AppCenterDialog.showWithTitle<String>(
                                context,
                                title: '切换草稿',
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    for (final draft in _parkedDrafts.reversed)
                                      PartnerActionRow(
                                        title: draft,
                                        onTap: () =>
                                            Navigator.of(context).pop(draft),
                                      ),
                                  ],
                                ),
                              );
                          if (mounted && result != null) startDraft(result);
                        },
                ),
              if (detail != null &&
                  stage == 'open' &&
                  !_busy &&
                  (phase == 'active' || phase == 'waiting' || !frozen))
                AppOverflowMenu(
                  tooltip: '更多交办操作',
                  items: [
                    if (phase == 'active' || phase == 'waiting')
                      AppOverflowMenuItem(
                        label: '暂停',
                        onTap: () => _workAction('pause'),
                      ),
                    if (!frozen) ...[
                      AppOverflowMenuItem(
                        label: '标记完成',
                        onTap: () => _workAction('complete'),
                      ),
                      AppOverflowMenuItem(
                        label: '取消工作',
                        isDestructive: true,
                        onTap: () => _confirmCancel(context),
                      ),
                    ],
                  ],
                ),
            ],
          ),
          trailing: compact
              ? null
              : IconButton(
                  key: const ValueKey('desktop.work.close'),
                  tooltip: '关闭交办',
                  onPressed: _busy ? null : _closeDetail,
                  icon: const Icon(AppIcons.close, size: AppIconSize.lg),
                ),
          inspector: aside
              ? ListView(
                  primary: false,
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.xl,
                    vertical: AppSpacing.sm,
                  ),
                  children: supporting,
                )
              : null,
          child: SingleChildScrollView(
            key: PageStorageKey(
              'desktop.work.body.${_creating ? 'new' : _selectedId}',
            ),
            padding: EdgeInsets.all(DesktopDetailMetrics.inset(box.maxWidth)),
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: PartnerLayout.readable,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_creating) ...[
                      const SizedBox(height: AppSpacing.sm),
                      Text(
                        '创建后保存在这台电脑上。执行工具只在你主动选择时使用。',
                        style: type.bodyMedium?.copyWith(
                          color: tokens.textSecondary,
                        ),
                      ),
                    ],
                    if (_offline)
                      _message(context, '连接中断，当前内容可能已经过时。', error: true),
                    if (_error != null) _message(context, _error!, error: true),
                    if (_notice != null) _message(context, _notice!),
                    if (_detailLoading && detail == null && !_creating)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
                        child: LinearProgressIndicator(),
                      ),
                    if (detail == null &&
                        !_creating &&
                        !_detailLoading &&
                        _selectedId != null)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: AppButton(
                          label: '重新读取',
                          icon: AppIcons.refresh,
                          onPressed: () => _loadDetail(_selectedId!),
                        ),
                      ),
                    if (detail != null) ...[
                      const SizedBox(height: AppSpacing.sm),
                      Wrap(
                        spacing: AppSpacing.lg,
                        runSpacing: AppSpacing.sm,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            _progress(detail),
                            style: type.bodyMedium?.copyWith(
                              color: stage == 'done'
                                  ? tokens.statusSuccess
                                  : pending > 0
                                  ? tokens.primaryText
                                  : tokens.textSecondary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (links.onChangeLead != null)
                            AppButton(
                              label: lead == null ? '选择主办' : '主办　$lead',
                              icon: AppIcons.user,
                              size: AppButtonSize.small,
                              variant: AppButtonVariant.neutral,
                              onPressed: links.onChangeLead,
                            )
                          else if (lead != null)
                            Text(
                              '主办　$lead',
                              style: type.bodyMedium?.copyWith(
                                color: tokens.textSecondary,
                              ),
                            ),
                          if (links.workspace case final String workspace)
                            Text(
                              workspace,
                              style: type.bodyMedium?.copyWith(
                                color: tokens.textSecondary,
                              ),
                            ),
                          if (links.onPractices != null)
                            AppButton(
                              label: '长期约定',
                              size: AppButtonSize.small,
                              variant: AppButtonVariant.neutralText,
                              onPressed: links.onPractices,
                            ),
                          if (!closed && due != null)
                            Text(
                              '$due 到期',
                              style: type.bodyMedium?.copyWith(
                                color: tokens.textSecondary,
                              ),
                            ),
                          if (updated != null)
                            Text(
                              '$updated 更新',
                              style: type.bodySmall?.copyWith(
                                color: tokens.textSecondary,
                              ),
                            ),
                        ],
                      ),
                      if (needsDecision)
                        _decisionPrompt(context, links, waitingThreads),
                      if (links.runError case final String issue)
                        _message(context, issue, error: true),
                    ],
                    if (_creating || (detail != null && !closed)) ...[
                      const SizedBox(height: AppSpacing.xl),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _creating ? '交办目标' : '交办约定',
                              style: type.titleMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (dirty)
                            Text(
                              '有未保存的修改',
                              style: type.bodySmall?.copyWith(
                                color: tokens.primaryText,
                              ),
                            ),
                          if (detail != null) ...[
                            const SizedBox(width: AppSpacing.sm),
                            Text(
                              '第 ${detail['rev']} 版',
                              style: type.bodySmall?.copyWith(
                                color: tokens.textSecondary,
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: AppSpacing.md),
                      TextField(
                        key: const ValueKey('desktop.work.draft'),
                        contextMenuBuilder: AppTextSelectionMenu.editable,
                        controller: _draft,
                        focusNode: _draftFocus,
                        readOnly:
                            _busy || frozen || (!_creating && stage != 'open'),
                        onChanged: _draftChanged,
                        maxLines: _creating ? 12 : 5,
                        minLines: _creating ? 5 : 2,
                        maxLengthEnforcement: MaxLengthEnforcement.none,
                        maxLength: _creating ? 8000 : null,
                        decoration: InputDecoration(
                          fillColor: tokens.surfaceCard,
                          filled: true,
                          hintText: '写下结果、时间和需要注意的地方',
                          counterText:
                              _creating && _draft.text.characters.length > 8000
                              ? null
                              : '',
                        ),
                      ),
                      if (_creating || dirty || phase == 'paused') ...[
                        const SizedBox(height: AppSpacing.md),
                        Wrap(
                          spacing: AppSpacing.buttonGap,
                          runSpacing: AppSpacing.buttonGap,
                          children: <Widget>[
                            if (_creating)
                              AppButton(
                                key: const ValueKey<String>(
                                  'desktop.work.createSubmit',
                                ),
                                label: '创建交办',
                                onPressed: _busy ? null : _createWork,
                              )
                            else ...<Widget>[
                              if (stage == 'open' &&
                                  !frozen &&
                                  _drafts.containsKey(_selectedId))
                                AppButton(
                                  key: const ValueKey<String>(
                                    'desktop.work.save',
                                  ),
                                  label: '保存修改',
                                  onPressed:
                                      _busy ||
                                          detail == null ||
                                          !_drafts.containsKey(_selectedId)
                                      ? null
                                      : () => _saveDetail(),
                                ),
                              if (detail != null &&
                                  stage == 'open') ...<Widget>[
                                if (phase == 'paused')
                                  AppButton(
                                    key: const ValueKey<String>(
                                      'desktop.work.resume',
                                    ),
                                    label: '继续办理',
                                    onPressed: _busy
                                        ? null
                                        : () => _workAction('resume'),
                                  ),
                              ],
                            ],
                          ],
                        ),
                      ],
                    ],
                    if (detail != null) ...[
                      if (hasResult) _delivery(context, detail, links),
                      if (links.onRun != null ||
                          ask != null ||
                          discuss != null ||
                          contact != null ||
                          widget.allowPhoneQuestions) ...[
                        const SizedBox(height: AppSpacing.lg),
                        Wrap(
                          spacing: AppSpacing.buttonGap,
                          runSpacing: AppSpacing.buttonGap,
                          children: [
                            if (links.onRun != null)
                              AppButton(
                                label: '生成文稿或表格',
                                variant: !needsDecision && !dirty
                                    ? AppButtonVariant.primary
                                    : AppButtonVariant.neutralText,
                                icon: AppIcons.folder,
                                onPressed: dirty || _busy ? null : links.onRun,
                              ),
                            if (contact != null)
                              AppButton(
                                key: const ValueKey('desktop.work.askLead'),
                                label: '问$lead',
                                variant: prioritizeContact
                                    ? AppButtonVariant.primary
                                    : AppButtonVariant.neutralText,
                                icon: AppIcons.message,
                                onPressed: contact,
                              ),
                            if (ask != null)
                              AppButton(
                                variant: contact == null && prioritizeContact
                                    ? AppButtonVariant.primary
                                    : AppButtonVariant.neutralText,
                                key: const ValueKey('desktop.work.ask'),
                                label: '问伙伴',
                                icon: AppIcons.navConversation,
                                onPressed: () =>
                                    ask('交办的事「$title」 · ${_progress(detail)}'),
                              ),
                            if (discuss != null)
                              AppButton(
                                label: '讨论',
                                icon: AppIcons.messages,
                                onPressed: discuss,
                                variant: AppButtonVariant.neutralText,
                              ),
                            if (widget.allowPhoneQuestions)
                              AppButton(
                                icon: AppIcons.smartphone,
                                label: _replyFor == _selectedId
                                    ? '收起手机问答'
                                    : '手机问答',
                                variant: AppButtonVariant.neutralText,
                                onPressed: () {
                                  _replyFor = _replyFor == _selectedId
                                      ? null
                                      : _selectedId;
                                  _redraw();
                                },
                              ),
                          ],
                        ),
                      ],
                      if (widget.allowPhoneQuestions &&
                          _replyFor == detail['workId'])
                        DesktopReplyPanel(
                          request: widget.request,
                          workId: detail['workId'] as String,
                          version: detail['version'] as int,
                          revision: _revision,
                          onContinue: stage == 'open' && !frozen && !_busy
                              ? _draftFocus.requestFocus
                              : null,
                        ),
                    ],
                    if (!aside) ...supporting,
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _decisionPrompt(
    BuildContext context,
    DesktopWorkLinks links,
    List<WorkThread> waiting,
  ) {
    final tokens = context.tokenColors;
    final thread = waiting.length == 1 ? waiting.single : null;
    final choose = links.onDecide == null && waiting.length > 1;
    final missing = links.onDecide == null && waiting.isEmpty;
    final title = thread?.decisionTitle;
    return Container(
      margin: const EdgeInsets.only(top: AppSpacing.lg),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: missing ? tokens.surfaceSunken : tokens.primaryTint1,
        borderRadius: BorderRadius.circular(context.shape.button),
      ),
      child: Row(
        children: [
          Icon(
            missing ? AppIcons.info : AppIcons.help,
            size: AppIconSize.lg,
            color: missing ? tokens.textSecondary : tokens.primaryText,
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Text(
              missing
                  ? '暂时无法读取待确认的内容'
                  : choose
                  ? '${waiting.length} 场会话需要你决定'
                  : title != null && title.isNotEmpty
                  ? title
                  : thread?.title ?? '查看需要确认的内容',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: missing ? tokens.textSecondary : tokens.primaryText,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          AppButton(
            label: missing
                ? '重新读取'
                : choose
                ? '选择会话'
                : '去处理',
            size: AppButtonSize.small,
            variant: missing
                ? AppButtonVariant.neutral
                : AppButtonVariant.primary,
            onPressed: _busy
                ? null
                : links.onDecide ??
                      () async {
                        if (missing) return _loadList(silent: true);
                        if (thread != null) {
                          _showThread(thread.id);
                          return;
                        }
                        final work = _selectedId;
                        final selected =
                            await AppCenterDialog.showWithTitle<String>(
                              context,
                              title: '选择要处理的会话',
                              child: WorkThreadList(
                                threads: waiting,
                                onOpen: (id) => Navigator.of(context).pop(id),
                              ),
                            );
                        if (mounted &&
                            work != null &&
                            work == _selectedId &&
                            selected != null &&
                            _links(work).threads.any(
                              (t) => t.id == selected && t.needsDecision,
                            )) {
                          _showThread(selected);
                        }
                      },
          ),
        ],
      ),
    );
  }

  Widget _message(BuildContext context, String text, {bool error = false}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
        child: Semantics(
          liveRegion: true,
          child: Text(
            text,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: error
                  ? context.tokenColors.statusError
                  : context.tokenColors.textSecondary,
            ),
          ),
        ),
      );

  Future<void> _confirmCancel(BuildContext context) async {
    final id = _selectedId;
    final yes = await AppConfirmDialog.show(
      context,
      title: '取消这件工作？',
      content: '取消后这件工作将移到历史。若只是暂时搁置，可以选择暂停。',
      confirmLabel: '取消工作',
      cancelLabel: '保留工作',
      destructive: true,
      irreversible: true,
    );
    if (yes == true && mounted && _selectedId == id) {
      await _workAction('cancel');
    }
  }
}
