part of 'desktop_window.dart';

extension _DesktopWindowPages on _PartnerWindowState {
  DesktopPaneKind get _paneKind {
    if (_relocating || _needsRecovery || (_needsStorage && !_ready)) {
      return DesktopPaneKind.single;
    }
    return switch (_section) {
      DesktopSection.partner => DesktopPaneKind.partner,
      DesktopSection.calendar => DesktopPaneKind.calendar,
      DesktopSection.settings when _ready => DesktopPaneKind.settings,
      DesktopSection.work =>
        _assigned ? DesktopPaneKind.assignments : DesktopPaneKind.tasks,
      DesktopSection.notes =>
        _library ? DesktopPaneKind.files : DesktopPaneKind.notes,
      DesktopSection.leads => DesktopPaneKind.people,
      _ => DesktopPaneKind.single,
    };
  }

  bool _canSplit(DesktopPaneKind kind) {
    final size = MediaQuery.sizeOf(context);
    return kind.fits(context, size.width - PartnerLayout.rail);
  }

  void _reportDirectory() {
    final shell = widget.shell;
    if (shell == null) return;
    final kind = _paneKind;
    final split = _canSplit(kind);
    shell.directoryName.value = !split && !kind.compactPicker
        ? null
        : switch (kind) {
            DesktopPaneKind.partner => '伙伴目录',
            DesktopPaneKind.calendar => '日历目录',
            DesktopPaneKind.settings => '设置目录',
            DesktopPaneKind.tasks => '待办清单',
            DesktopPaneKind.assignments => '交办列表',
            DesktopPaneKind.files => '文件列表',
            DesktopPaneKind.notes => '笔记列表',
            DesktopPaneKind.people => '负责人名册',
            DesktopPaneKind.single => null,
          };
    shell.directoryExpanded.value =
        _directoryOverlay || (split && !_collapsed.contains(kind));
  }

  void _showDirectory() {
    final kind = _paneKind;
    if (_collapsed.contains(kind)) {
      _update(() => _collapsed.remove(kind));
    }
  }

  Widget? _contextHeading() {
    if (_needsStorage && !_ready) return null;
    if (_section.nested) {
      return DesktopWindowTopBar(
        showLeads: _section == DesktopSection.leads,
        showLeadsEntry: false,
        showWorkspaces: _section == DesktopSection.workspaces,
        showExecution: _section == DesktopSection.execution,
        connected: false,
        busy: _busy,
        backLabel: '返回${_subpageParent.label}',
        onBack: _closeSubpage,
        onOpenLeads: () => _showLeads(null),
        onStop: _stop,
      );
    }
    if (_section == DesktopSection.work) return _boardHeader();
    if (_section == DesktopSection.notes && _ready) return _recordHeader();
    return null;
  }

  Widget? _notice() {
    if (!_fromPartnerResult &&
        ((!_needsStorage && !(_error != null && !_ready)) ||
            (!_busy && _error == null))) {
      return null;
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_fromPartnerResult)
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              key: const ValueKey('desktop.result.back'),
              label: '返回对话',
              iconData: AppIcons.chevronLeft,
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              onPressed: _busy ? null : () => _navigate(DesktopSection.partner),
            ),
          ),
        if (_busy && !_confirming) const LinearProgressIndicator(),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(AppSpacing.sm),
            child: Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
      ],
    );
  }

  Widget _sidebar() => DesktopNoteSidebar(
    items: _items,
    selectedId: _id,
    busy: _busy,
    hasMore: _cursor != null,
    hasError: _error != null,
    onRefresh: () => _perform(_list),
    onNew: () => _select(null, create: true),
    onSelect: (id) => _select(id),
    onMore: () => _perform(() => _list(more: true)),
  );

  Widget _editor(bool narrow) {
    if (_id == null) {
      return DesktopNewNote(
        busy: _busy,
        onCreate: () => _select(null, create: true),
      );
    }
    final editable = !_busy && _pending == null;
    void changed(String _) {
      if (!_dirty) _update(() => _dirty = true);
    }

    return DesktopDetailFrame(
      header: DesktopNoteEditorHeader(
        narrow: narrow,
        busy: _busy,
        pending: _pending != null,
        dirty: _dirty,
        version: _version,
        cover: _cover,
        onBack: () => _select(null),
        onChooseCover: _chooseNoteCover,
        onOpenReading: _openReading,
        hasDraftFiles: _draftFiles.isNotEmpty,
        onInsert: _insertNoteFiles,
        onExport: _exportNote,
        onSave: _save,
      ),
      child: DesktopDocumentSurface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _title,
              focusNode: _focus,
              readOnly: !editable,
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                fontSize: PartnerTypography.h2,
                fontWeight: FontWeight.w600,
              ),
              onChanged: changed,
              maxLength: 256,
              decoration: const InputDecoration(
                hintText: '标题',
                counterText: '',
                filled: false,
                contentPadding: EdgeInsets.zero,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            Expanded(
              child: TextField(
                controller: _body,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  fontSize: PartnerTypography.bodyLarge,
                  height:
                      PartnerTypography.uiLongLineHeight /
                      PartnerTypography.uiLong,
                ),
                readOnly: !editable,
                maxLength: 8000,
                onChanged: changed,
                expands: true,
                maxLines: null,
                textAlignVertical: TextAlignVertical.top,
                decoration: const InputDecoration(
                  hintText: '写下正文',
                  filled: false,
                  contentPadding: EdgeInsets.zero,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  disabledBorder: InputBorder.none,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _bindShell() {
    final DesktopShellController? shell = widget.shell;
    if (shell == null) return;
    shell.onOpenWork = _openWorkFromShell;
    shell.onDirectory = _openDirectory;
    shell.onSearch = _searchDirectory;
    shell.onDevices = _openDevices;
    shell.canQuit = _checkTrayQuit;
    shell.onQuitRequested = _gracefulQuit;
    shell.onPauseChanged = _syncShellPause;
    // A tray action is explicit. Ordinary launches stay in the conversation.
    unawaited(_connect());
  }

  void _unbindShell() {
    final DesktopShellController? shell = widget.shell;
    if (shell == null) return;
    if (shell.onOpenWork == _openWorkFromShell) shell.onOpenWork = null;
    if (shell.onDirectory == _openDirectory) shell.onDirectory = null;
    if (shell.onSearch == _searchDirectory) shell.onSearch = null;
    if (shell.onDevices == _openDevices) shell.onDevices = null;
    if (shell.canQuit == _checkTrayQuit) shell.canQuit = null;
    if (shell.onQuitRequested == _gracefulQuit) shell.onQuitRequested = null;
    if (shell.onPauseChanged == _syncShellPause) shell.onPauseChanged = null;
  }

  void _openWorkFromShell() => _openAssigned();

  void _afterShellConnected() {
    if (!_ready) return;
    final shell = widget.shell;
    if (shell != null) unawaited(_syncShellPause(shell.pausedNewWork));
    _deliverWorkRoute();
    if (_pairRequested) {
      _pairRequested = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _section == DesktopSection.settings) {
          unawaited(_openPartnerLink());
        }
      });
    }
  }

  Widget _switcher({
    required String first,
    required String second,
    required bool showSecond,
    required ValueChanged<bool> select,
  }) => AppSegmentedControl.single(
    placement: SegmentedPlacement.sharedToolRow,
    selectedValue: showSecond ? second : first,
    segments: [
      SegmentItem(value: first, label: first),
      SegmentItem(value: second, label: second),
    ],
    onValueChanged: (v) => select(v == second),
  );

  Widget _boardHeader() => _switcher(
    first: '我的待办',
    second: '交办的事',
    showSecond: _assigned,
    select: _chooseBoard,
  );

  Widget _recordHeader() => _switcher(
    first: '笔记',
    second: '资料库',
    showSecond: _library,
    select: (show) => _update(() {
      _library = show;
      _visitedLibrary = _visitedLibrary || show;
    }),
  );

  void _discuss(String id, String title, String? peerId) {
    final connection = _window;
    if (connection == null || !connection.ready) return;
    final nav = Navigator.of(context);
    final inbox = DesktopDiscussionClient(id, connection.request);
    unawaited(inbox.refresh());
    unawaited(inbox.loadMaterials());
    nav
        .push<void>(
          MaterialPageRoute(
            builder: (page) => Scaffold(
              body: SafeArea(
                child: ListenableBuilder(
                  listenable: inbox,
                  builder: (context, _) => Column(
                    children: [
                      if (inbox.pending) const LinearProgressIndicator(),
                      if (inbox.notice case final message?)
                        AppButton(
                          label: message,
                          onPressed: inbox.refresh,
                          variant: AppButtonVariant.neutralText,
                        ),
                      if (inbox.hasEarlier)
                        AppButton(
                          label: '查看更早消息',
                          onPressed: inbox.earlier,
                          variant: AppButtonVariant.neutralText,
                        ),
                      Expanded(
                        child: DesktopDiscussion(
                          messages: inbox.messages,
                          materials: inbox.materials,
                          onSend: inbox.ready ? inbox.send : null,

                          workId: id,
                          title: title,
                          connection: connection,
                          store: _discussionStore,
                          initialPeerId: peerId,
                          onBack: () => Navigator.of(page).pop(),
                          onAsk: (about) {
                            Navigator.of(page).pop();
                            _askAbout(about, workId: id);
                          },
                          onLeads: () => Navigator.of(page).push<void>(
                            MaterialPageRoute(
                              builder: (inner) => Scaffold(
                                body: Column(
                                  children: [
                                    DesktopWindowTopBar(
                                      showLeads: true,
                                      showLeadsEntry: false,
                                      connected: false,
                                      busy: false,
                                      backLabel: '返回讨论',
                                      onBack: () => Navigator.of(inner).pop(),
                                      onOpenLeads: () => _showLeads(null),
                                      onStop: _stop,
                                    ),
                                    Expanded(
                                      child: DesktopLeadsPage(
                                        request: connection.request,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        )
        .whenComplete(inbox.dispose);
  }

  Future<void> _openPartnerInfo() async {
    final profile = widget.frontend;
    final label = widget.live?.name ?? profile.name?.trim();
    final portrait = widget.live?.avatar ?? profile.avatar;
    final next = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '伙伴信息',
      formWidth: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PartnerActionRow(
            title: label == null || label.isEmpty ? '灵伙伴' : label,
            subtitle:
                widget.live?.status ??
                profile.status ??
                (profile.send == null ? '还没有接通对话服务' : null),
            icon: AppIcons.partnerHome,
            trailing: widget.live != null && _ready
                ? AppButton(
                    variant: AppButtonVariant.neutralText,
                    label: '切换伙伴',
                    onPressed: () => Navigator.of(context).pop('switch'),
                  )
                : null,
            leading: portrait == null
                ? null
                : ClipOval(
                    child: SizedBox.square(
                      dimension: AppSpacing.section,
                      child: portrait,
                    ),
                  ),
          ),
          if (widget.live != null && _ready)
            PartnerActionRow(
              icon: AppIcons.editSquare,
              title: '称呼、头像与相处偏好',
              subtitle: '修改称呼和相处方式',
              onTap: () => Navigator.of(context).pop('identity'),
            ),
          if (widget.live != null && _ready)
            PartnerActionRow(
              icon: AppIcons.partnerHome,
              title: '相处记忆',
              subtitle: '查看原话与已记住的偏好',
              onTap: () => Navigator.of(context).pop('memory'),
            ),
          const SizedBox(height: AppSpacing.md),
          PartnerActionRow(
            icon: AppIcons.layers,
            title: '交办的事',
            onTap: () => Navigator.of(context).pop('work'),
          ),
          PartnerActionRow(
            icon: AppIcons.smartphone,
            title: '配对手机',
            onTap: () => Navigator.of(context).pop('pair'),
          ),
          PartnerActionRow(
            icon: AppIcons.navSettings,
            title: '设备与设置',
            onTap: () => Navigator.of(context).pop('settings'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    switch (next) {
      case 'memory':
        if (widget.live != null && _ready) {
          await showDesktopMemory(
            context,
            _window!,
            widget.live!.persona,
            widget.live!.name,
          );
        }
      case 'switch':
      case 'identity':
        await _changePartnerIdentity(switching: next == 'switch');
      case 'work':
        _openAssigned();
      case 'pair':
        _pairFromHome();
      case 'settings':
        _navigate(DesktopSection.settings);
    }
  }

  void _openDirectory() {
    if (_relocating || _needsRecovery || !mounted) return;
    if (_directoryOverlay) {
      Navigator.of(context).maybePop();
      return;
    }
    if (ModalRoute.of(context)?.isCurrent == false) return;
    final kind = _paneKind;
    if (_canSplit(kind)) {
      _update(() {
        if (!_collapsed.remove(kind)) _collapsed.add(kind);
      });
      return;
    }
    if (kind == DesktopPaneKind.settings) {
      _settingsPage.currentState?.openDirectory();
      return;
    }
    if (kind == DesktopPaneKind.tasks || kind == DesktopPaneKind.calendar) {
      _personalPage.currentState?.toggleDirectory();
      return;
    }
    if (kind != DesktopPaneKind.partner) return;
    _directoryOverlay = true;
    _reportDirectory();
    final anchored =
        MediaQuery.sizeOf(context).width >= PartnerLayout.compact &&
        MediaQuery.sizeOf(context).height >= 420;
    AppCenterDialog.showBuilder<void>(
      context,
      builder: (inner) => Align(
        alignment: Alignment.centerLeft,
        child: Padding(
          padding: EdgeInsets.only(
            left: anchored ? PartnerLayout.rail : AppSpacing.none,
          ),
          child: SizedBox(
            width: PartnerLayout.directory,
            child: _directoryView(overlay: inner),
          ),
        ),
      ),
    ).whenComplete(() {
      _directoryOverlay = false;
      if (mounted) _reportDirectory();
    });
  }

  void _openDevices() {
    if (_relocating ||
        _needsRecovery ||
        !mounted ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    _pairFromHome();
  }

  void _searchDirectory() {
    if (_relocating ||
        _needsRecovery ||
        !mounted ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    AppCenterDialog.showBuilder<void>(
      context,
      builder: (inner) => _directoryView(overlay: inner, search: true),
    );
  }

  Widget _directoryView({BuildContext? overlay, bool search = false}) {
    void close() {
      if (overlay != null) Navigator.of(overlay).pop();
    }

    return DesktopDirectory(
      search: search,
      connection: _ready ? _window : null,
      onDay: widget.live == null || !_ready
          ? null
          : () {
              close();
              _day();
            },
      onLeads: (id) {
        close();
        _showLeads(id);
      },
      onWork: (id) {
        close();
        _openAssigned(workId: id);
      },
      onWorkspaces: () {
        close();
        _navigate(DesktopSection.workspaces);
      },
    );
  }

  Widget _pages() {
    final home = _section == DesktopSection.partner;
    final onWork = _ready && _showWork;
    final personalReady = widget.live == null || widget.live?.personal != null;
    // A partner draft, an unfinished handoff and a calendar selection belong
    // to separate panes, including when a deep link opens another one.
    return IndexedStack(
      sizing: StackFit.expand,
      index: home
          ? 0
          : _personal && personalReady
          ? 1
          : onWork
          ? 2
          : 3,
      children: [
        TickerMode(
          enabled: home,
          child: DesktopPanes(
            kind: DesktopPaneKind.partner,
            directory: _canSplit(DesktopPaneKind.partner)
                ? _directoryView()
                : null,
            child: _home(),
          ),
        ),
        if (_visitedPersonal && personalReady)
          TickerMode(
            enabled: _personal,
            child: DesktopPersonalPage(
              key: _personalPage,
              onReturnToChat: _fromPartnerResult && _personal
                  ? () => _navigate(DesktopSection.partner)
                  : null,
              windowControlsDirectory:
                  context
                      .dependOnInheritedWidgetOfExactType<
                        DesktopWindowFrame
                      >() !=
                  null,
              calendar: _section == DesktopSection.calendar,
              store:
                  widget.live?.personal ??
                  widget.frontend.personal ??
                  _localTasks,
              onAttachments: widget.frontend.onAttachments,
              onReminder: widget.frontend.onReminder,
              onAsk: _askAbout,
              onDelegate: (text) => _openAssigned(draft: text),
            ),
          )
        else
          const SizedBox.shrink(),
        if (_visitedWork && _ready)
          DesktopWorksPage(
            key: _workPage,
            request: widget.live?.office?.board ?? _window!.request,
            linksFor: widget.live?.office == null
                ? widget.frontend.linksFor
                : (id) => widget.live?.office?.links(
                    context,
                    id,
                    openLocal: _openWorkConversation,
                  ),
            onDiscuss: _discuss,
            onAskAboutWork: widget.live == null
                ? null
                : (id, title) => _askAbout(title, workId: id),
            watch: onWork,
            active: onWork,
            allowPhoneQuestions: widget.live != null,
            onAsk: _askAbout,
            onPair: _openPartnerLink,
            onWorkspaces: () => _navigate(DesktopSection.workspaces),
            onLeads: () => _showLeads(null),
          )
        else
          const SizedBox.shrink(),
        if (home || (_personal && personalReady) || onWork)
          const SizedBox.shrink()
        else if (_needsRecovery || _relocating)
          const SizedBox.shrink()
        else if (!_ready)
          DesktopPanes(child: _setupPage())
        else
          _secondaryPage(_window!),
      ],
    );
  }

  Widget _secondaryPage(DesktopNotesConnection connection) =>
      switch (_section) {
        DesktopSection.settings => DesktopSettings(
          onPhoneSchedules: () => Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (_) => DesktopPhoneFlows(
                call: (p) => connection.request('office.request', p),
              ),
            ),
          ),
          key: _settingsPage,
          onSamples: AppEdition.personal
              ? (action) =>
                    connection.request('samples.change', {'action': action})
              : null,
          onModel: widget.live == null ? null : _editModel,
          onStorage: _window is DesktopStorageControl
              ? _showDataLocation
              : null,
          configured: widget.live?.hasModel ?? false,
          manageProviders: widget.live?.models != null,
          attention: widget.live?.attention,
          onTodoSettings: widget.live?.ready == true
              ? () => unawaited(widget.live!.editTodoSettings(context))
              : null,
          appearance: DesktopAppearanceButton(
            connection: connection,
            platform: widget.appIconPlatform,
            enabled: !_busy,
            compact: MediaQuery.sizeOf(context).width < 500,
          ),
          onPair: _openPartnerLink,
          onStop: _stop,
          onExecution: () => _navigate(DesktopSection.execution),
          onDiagnostic: _canShowDevelopmentDiagnostic
              ? _showDevelopmentDiagnostic
              : null,
        ),
        DesktopSection.leads => DesktopLeadsPage(
          request: connection.request,
          initialLeadId: _leadId,
        ),
        DesktopSection.workspaces => DesktopPanes(
          child: DesktopWorkspacesPage(
            connection: connection,
            pickFolder: _selectFolder,
            onLeads: () => _showLeads(null),
            onChanges: () => _openChangedFiles(connection),
            onAssociateSession: widget.live?.office == null
                ? null
                : () => _navigate(DesktopSection.execution),
          ),
        ),
        DesktopSection.execution => DesktopPanes(
          child: DesktopExecutionWorkspace(
            sessions: _localSessions,
            request: widget.live?.office?.request,
            ready: _toolsReady,
            onBack: _closeSubpage,
          ),
        ),
        DesktopSection.notes => IndexedStack(
          index: _library ? 1 : 0,
          sizing: StackFit.expand,
          children: [
            LayoutBuilder(
              builder: (context, box) {
                final split = DesktopPaneKind.notes.fits(context, box.maxWidth);
                return DesktopPanes(
                  kind: DesktopPaneKind.notes,
                  directory: split ? _sidebar() : null,
                  child: !split && _id == null
                      ? _sidebar()
                      : _reading
                      ? _reader()
                      : _editor(!split),
                );
              },
            ),
            if (_visitedLibrary)
              DesktopLibrary(
                connection: connection,
                onAdd: (context) => _addToLibrary(context, connection),
              )
            else
              const SizedBox.shrink(),
          ],
        ),
        DesktopSection.work ||
        DesktopSection.partner ||
        DesktopSection.calendar => const SizedBox.shrink(),
      };

  Future<String?> _selectFolder() =>
      widget.pickWorkspaceFolder?.call() ?? DesktopFileBrowser.folder(context);

  Widget _setupPage() => _choosing || _upgrade
      ? DesktopDirectorySetup(
          onPick: () => _perform(() async {
            final folder = await _selectFolder();
            if (!mounted || folder == null) return;
            _directory.text = folder;
            await _previewLocation();
          }),
          error: _needsRecovery ? _error : null,
          directory: _directory,
          busy: _busy,
          upgrade: _upgrade,
          preview: _preview,
          upgradePreview: _upgradePreview,
          onChanged: () => _update(() {
            _preview = null;
            _upgradePreview = null;
          }),
          onPreview: () => _perform(_previewLocation),
          onConfirm: () => _connect(create: true),
          onDefer: _upgrade ? _stop : null,
        )
      : _busy
      ? const SizedBox.shrink()
      : DesktopWindowSetup(
          error: _needsRecovery ? _error : null,
          busy: _busy,
          diagnosing: _diagnosing,
          showDiagnostic: _canShowDevelopmentDiagnostic,
          onOpen: _connect,
          onDiagnostic: _showDevelopmentDiagnostic,
        );

  Future<void> _syncShellPause(bool paused) async {
    if (_window case final DesktopPauseConnection pause) {
      await pause.pauseNewWork(paused);
    }
  }

  Future<void> _gracefulQuit() async {
    final DesktopNotesConnection? connection = _window;
    if (connection == null) {
      await stopWindowsBackground();
      return;
    }
    await widget.live?.office?.tools.close();
    await connection.stop();
    if (widget.live != null) await disconnectDesktopDshHost();
  }
}
