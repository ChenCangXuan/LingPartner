part of 'desktop_window.dart';

extension _DesktopWindowNavigation on _PartnerWindowState {
  Widget _windowBody(
    BuildContext context,
    bool wide,
    DesktopPaneKind kind,
    bool expanded,
  ) {
    final root = _section.nested ? _returnTo : _section;
    final navigation = DesktopNavigation(
      wide: wide,
      section: root,
      onSelect: _navigate,
    );
    return CallbackShortcuts(
      bindings: {
        ...DesktopKeyScope.bindings(context, {
          DesktopAction.search: _searchDirectory,
          DesktopAction.directory: _openDirectory,
          for (final (index, section) in DesktopSection.roots.indexed)
            DesktopAction.values[index + 1]: () => _navigate(section),
          if (_ready && _section == DesktopSection.notes && !_library) ...{
            if (!_reading) DesktopAction.save: _save,
            DesktopAction.create: () => _select(null, create: true),
          },
        }),
        if (_section == DesktopSection.partner ||
            _fromPartnerResult ||
            _section.nested ||
            _section == DesktopSection.notes)
          const SingleActivator(LogicalKeyboardKey.escape): _handleEscape,
      },
      child: Focus(
        focusNode: _shortcutsFocus,
        autofocus: true,
        child: Scaffold(
          body: Flex(
            direction: wide ? Axis.horizontal : Axis.vertical,
            children: [
              if (wide) navigation else const DesktopBrand(),
              Expanded(
                key: const ValueKey('desktop.shell.pages'),
                child: DesktopPaneHost(
                  active: kind,
                  expanded: expanded,
                  wide: wide,
                  showDirectory: _showDirectory,
                  heading: _contextHeading(),
                  notice: _notice(),
                  child: OfficeDesktopControls(
                    configure: _window == null || !_ready
                        ? null
                        : (context, root) {
                            final connection = _window;
                            if (connection == null || !connection.ready) {
                              throw LocalRpcError.unavailable;
                            }
                            return showDesktopDshSettings(
                              context,
                              connection.request,
                              root,
                            );
                          },
                    child: _pages(),
                  ),
                ),
              ),
              if (!wide) navigation,
            ],
          ),
        ),
      ),
    );
  }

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
            DesktopPaneKind.partner => '会话目录',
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
      if (overlay != null &&
          overlay.mounted &&
          ModalRoute.of(overlay)?.isCurrent == true) {
        Navigator.of(overlay).pop();
      }
    }

    return DesktopDirectory(
      search: search,
      actions: SessionDirectoryActions.maybeOf(context),
      partnerName: widget.live?.name ?? widget.frontend.name,
      avatar: widget.live?.avatar ?? widget.frontend.avatar,
      close: overlay == null ? null : close,
      onPartner: () {
        close();
        _conversationNavigator.currentState?.popUntil((route) => route.isFirst);
        _navigate(DesktopSection.partner);
      },
      onTools: () => _navigate(DesktopSection.execution),
      openPage: (page) async {
        final navigator = _conversationNavigator.currentState;
        if (navigator == null || !_ready) {
          if (mounted) _update(() => _error = '工作区连接已断开，请重新连接。');
          return;
        }
        await navigator.push<void>(MaterialPageRoute(builder: (_) => page));
      },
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
}
