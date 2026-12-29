part of 'desktop_window.dart';

extension _DesktopWindowCompanion on _PartnerWindowState {
  void _unbindAlert() {
    if (widget.shell?.prepareAlert == _alertHandler) {
      widget.shell?.prepareAlert = null;
    }
  }

  VoidCallback? _prepareAlert(DesktopAlertDestination destination) {
    final live = widget.live;
    final owner = live?.attention;
    if (live == null || owner == null || !owner.enabled) return null;
    final persona = live.persona;
    final reminder = destination == DesktopAlertDestination.reminder;
    final card = reminder ? owner.due : null;
    final slot = card?['id'];
    final task = card?['taskId'];
    if (reminder &&
        (slot is! String || slot.isEmpty || task is! int || task <= 0)) {
      return null;
    }

    void open() {
      final shell = widget.shell;
      if (!_ready ||
          shell == null ||
          shell.quitting ||
          shell.pausedNewWork ||
          !owner.enabled ||
          widget.live?.attention != owner ||
          live.persona != persona) {
        return;
      }
      // Leave the matching card intact, including its snooze action. A later
      // check can replace it even when Windows declines the newer balloon.
      if (task is int &&
          (owner.due?['id'] != slot || owner.due?['taskId'] != task)) {
        _showTask(task);
      } else if (_section != DesktopSection.partner) {
        _navigate(DesktopSection.partner);
      }
    }

    return () {
      if (mounted) _update(() => _pendingAlert = open);
    };
  }

  // Keep the modal and its unsaved fields alive. The route dependency wakes
  // this window after the user closes the editor, without polling or popping it.
  bool get _canOpenAlert =>
      !_busy && !_confirming && ModalRoute.isCurrentOf(context) == true;

  void _deliverAlert() {
    final alert = _pendingAlert;
    if (alert == null || !_canOpenAlert) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pendingAlert != alert || !_canOpenAlert) return;
      _pendingAlert = null;
      alert();
    });
  }

  Future<void> _stop() => _perform(() async {
    if (!await _canLeave(stoppingService: true)) return;
    await widget.live?.office?.tools.close();
    try {
      await _window!.stop();
    } on LocalRpcError {
      _resetSetup();
      rethrow;
    }
    await disconnectDesktopDshHost();
    if (!mounted) return;
    _resetSetup();
    _items.clear();
    _edit(null, '', '', 0);
  });

  Future<void> _remoteForWork() async {
    if (widget.executionRuntime == null && widget.shell != null) {
      await (_toolsReady ??= Future<void>.value());
    }
  }

  Future<bool> _canCloseTools() async {
    if (widget.live != null && _ready) {
      try {
        final state = await _window!.request('companion.busy', const {});
        if (!mounted) return false;
        if (state['busy'] == true) {
          await AppCenterDialog.showWithTitle<void>(
            context,
            title: '伙伴还在工作',
            child: const Text('还有回复或成品正在生成。可以先关窗留在托盘，等这一轮结束后再退出。'),
          );
          return false;
        }
      } catch (_) {
        if (!mounted) return false;
      }
    }
    if (widget.live?.office?.tools.busy != true) return true;
    return await AppConfirmDialog.show(
          context,
          title: '还有执行会话在工作',
          content: '完全退出会断开本机工具，远端的工作可能还会继续。要让伙伴留在后台，关闭窗口到托盘即可。',
          confirmLabel: '断开并退出',
          cancelLabel: '继续工作',
        ) ==
        true;
  }

  void _onLiveChange() {
    if (!mounted) return;
    final revision = widget.live?.personalRevision ?? 0;
    final tasks = _personalPage.currentState;
    if (revision != _seenPersonalRevision &&
        tasks?.hasDraft != true &&
        tasks?.saving != true) {
      _seenPersonalRevision = revision;
      tasks?.reloadPersonal();
    }
    final pending = widget.live?.pending ?? false;
    if ((_wasPending && !pending) ||
        widget.live?.hasPendingTodoPreview == true) {
      final live = widget.live;
      if (live != null && (_quickVisible || _inConversation)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final quick = _quickVisible ? _quickPage.currentContext : null;
          final surface = quick ?? context;
          bool active() =>
              mounted &&
              surface.mounted &&
              (quick == null
                  ? _section == DesktopSection.partner
                  : _quickVisible) &&
              live == widget.live &&
              _ready &&
              !_busy &&
              !_confirming &&
              widget.shell?.pausedNewWork != true;
          if (!active() || ModalRoute.of(surface)?.isCurrent != true) return;
          final show = live.hasPendingTodoPreview
              ? live.showPendingTodoPreview
              : live.showTodoPreview;
          unawaited(
            show(
              surface,
              active,
              (id, confirm, hash) =>
                  _resolvePlan(id, confirm, deadlineHash: hash),
            ),
          );
        });
      }
      _personalPage.currentState?.reloadPersonal();
      if (_loadedNotes &&
          _ready &&
          !_busy &&
          !_dirty &&
          _section == DesktopSection.notes) {
        unawaited(_perform(_list));
      }
    }
    _wasPending = pending;
    _update(() {});
  }

  Future<void> _resolvePlan(
    String id,
    bool confirm, {
    String? deadlineHash,
  }) async {
    final live = widget.live!;
    final done = await live.decide(id, confirm, deadlineHash: deadlineHash);
    if (!done || !mounted || live != widget.live) return;
    _personalPage.currentState?.reloadPersonal();
    if (!_dirty) _loadedNotes = false;
  }

  Future<void> _changePartnerIdentity({required bool switching}) async {
    if (_partnerPage.currentState?.hasDraft == true ||
        _quickPage.currentState?.hasDraft == true ||
        widget.live?.pending == true) {
      await AppCenterDialog.showWithTitle<void>(
        context,
        title: '先完成这次对话',
        child: const Text('请等回复结束，并先处理伙伴对话和快聊里的草稿，避免把内容带给另一位伙伴。'),
      );
    } else {
      _editingIdentity = true;
      try {
        if (_quickVisible) await _hideQuick();
        if (!mounted) return;
        await widget.live?.editIdentity(context, switching: switching);
      } finally {
        _editingIdentity = false;
      }
    }
  }

  void _openReceipt(PartnerContextAnchor anchor) {
    if (_busy || _confirming) return;
    switch (anchor.kind) {
      case PartnerContextAnchorKind.mission:
        _openAssigned(workId: anchor.targetId);
      case PartnerContextAnchorKind.task:
        final taskId = int.tryParse(anchor.targetId);
        if (taskId != null && taskId > 0) {
          _assigned = false;
          _navigate(DesktopSection.work, fromPartnerResult: true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _personal) {
              _personalPage.currentState?.openTask(taskId);
            }
          });
        }
      case PartnerContextAnchorKind.record:
        unawaited(
          _perform(() async {
            if (!await _discard() || !mounted) return;
            try {
              await _loadNote(anchor.targetId);
            } on Object catch (error) {
              if (!mounted) return;
              final missing = error == LocalRpcError.denied;
              final source = _window;
              final persona = widget.live?.persona;
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                SnackBar(
                  content: Text(missing ? '笔记已删除或无权查看。' : '暂时无法读取笔记，请检查电脑连接。'),
                  action: missing
                      ? null
                      : SnackBarAction(
                          label: '重试',
                          onPressed: () {
                            if (mounted &&
                                identical(source, _window) &&
                                widget.live?.persona == persona &&
                                _section == DesktopSection.partner) {
                              _openReceipt(anchor);
                            }
                          },
                        ),
                ),
              );
              if (!missing) rethrow;
              return;
            }
            if (!mounted) return;
            _update(() {
              _library = false;
              _fromPartnerResult = true;
              _reading = true;
              _section = DesktopSection.notes;
            });
            await _list();
          }),
        );
      default:
        return;
    }
  }

  Future<void> _day() async {
    final source = _window;
    if (source == null || !_ready) return;
    final id = await showDesktopDay(context, source);
    if (id != null && mounted) _showTask(id);
  }

  void _showTask(int id) {
    _chooseBoard(false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _personal) _personalPage.currentState?.openTask(id);
    });
  }

  void _reminder(bool open) {
    final attention = widget.live?.attention;
    if (attention == null || attention.snoozing) return;
    final id = attention.due?['taskId'];
    unawaited(attention.dismiss());
    if (open && id is int) _showTask(id);
  }

  Future<void> _snoozeReminder(String reminderId) async {
    final attention = widget.live?.attention;
    if (attention == null) return;
    String message;
    try {
      final when = await attention.snooze(reminderId);
      if (when == null) return;
      message = '${when.toIso8601String().substring(11, 16)} 再提醒你';
    } on LocalRpcError catch (error) {
      message = error == LocalRpcError.conflict
          ? '这次提醒已失效，请打开待办查看。'
          : '未能确认延后，请稍后重试。';
    } catch (_) {
      message = '未能确认延后，请稍后重试。';
    }
    if (!mounted || widget.live?.attention != attention) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _reviewPhone() async {
    final source = _window;
    final live = widget.live;
    if (source == null || live == null || !_ready || _busy || _confirming) {
      return;
    }
    final work = await reviewDesktopPhoneInbox(context, source.request);
    if (!mounted || _window != source) return;
    unawaited(live.syncInbox());
    if (work != null) _openAssigned(workId: work);
  }

  Future<void> _editModel() async {
    final live = widget.live;
    if (live == null || _busy || _confirming) return;
    try {
      await live.editModel(context);
    } catch (_) {
      if (mounted) _update(() => _error = '暂时无法打开模型设置。');
    }
  }

  Future<bool> _sendLive(
    DesktopPartnerDraft draft, {
    bool Function()? active,
    BuildContext? surface,
  }) async {
    bool current() => active?.call() ?? _inConversation;
    final live = widget.live!;
    // A send during startup shares the same open and history read.
    if (_opening case final opening?) await opening;
    if (!mounted || widget.live != live || !current()) return false;
    if (!_ready) {
      if (active != null) throw const DesktopSendNotice('请先在主窗口完成配置，草稿已保留。');
      if (_busy) throw const DesktopSendNotice('正在打开本机资料，请稍后再发。');
      final connection = _window;
      if (connection == null || !_choosing || _upgrade) {
        _returnAfterSetup = true;
        _navigate(DesktopSection.settings);
        throw const DesktopSendNotice('选好资料位置后再发送，草稿仍在这里。');
      }
      await _setupFirstSend(connection);
      if (!mounted || widget.live != live || !current()) return false;
      if (_window != connection || !live.ready || live.notice != null) {
        throw const DesktopSendNotice('对话还没准备好，草稿已保留。');
      }
    }
    if (surface != null && !surface.mounted) return false;
    if (!live.onlyCollects(draft) &&
        !await live.ensureModel(surface ?? context)) {
      throw const DesktopSendNotice('先连接对话模型，草稿仍在这里。');
    }
    if (!mounted || widget.live != live || !current() || !live.ready) {
      return false;
    }
    if (draft.workId case final id?) {
      final window = _window;
      if (window == null) return false;
      final Map<String, String>? selection;
      try {
        selection = await chooseDesktopOriginals(
          surface ?? context,
          id,
          window.request,
        );
      } catch (_) {
        throw const DesktopSendNotice('暂时无法核对这件事的成品，请重开原交办后再试。');
      }
      if (selection == null) throw const DesktopSendNotice('草稿已保留。');
      if (!mounted || window != _window || !live.ready) return false;
      return live.send(draft, originals: selection);
    }
    return live.send(draft);
  }

  Widget _home({BuildContext? floatingContext}) {
    final floating = floatingContext != null;
    void openMain(VoidCallback action) {
      if (floating) {
        unawaited(_leaveQuickFor(action));
      } else {
        action();
      }
    }

    return DesktopPartnerPage(
      key: floating ? _quickPage : _partnerPage,
      floating: floating
          ? (
              pinned: _quickPinned,
              pin: _pinQuick,
              expand: _expandQuick,
              close: _hideQuick,
            )
          : null,
      history: widget.live?.history ?? widget.frontend.history,
      notice: widget.live?.notice,
      onRetry: widget.live?.retry,
      phonePending: widget.live?.phonePending ?? 0,
      onReviewPhone: () => openMain(_reviewPhone),
      reminder: widget.live?.attention?.due?['title'] as String?,
      onReminder: () => _reminder(true),
      onDismissReminder: () => _reminder(false),
      onSnoozeReminder: switch (widget.live?.attention?.due?['snoozeId']) {
        final String id => () => _snoozeReminder(id),
        _ => null,
      },
      snoozing: widget.live?.attention?.snoozing ?? false,
      partnerName: widget.live?.name ?? widget.frontend.name,
      userName: widget.frontend.userName,
      avatar: widget.live?.avatar ?? widget.frontend.avatar,
      seat: widget.frontend.seat,
      status: widget.live == null
          ? widget.frontend.status
          : widget.live!.seatStatus,
      models: widget.live?.models,
      todoEdit: widget.live?.todoEditFor,
      onSend: widget.live == null
          ? switch (widget.frontend.send) {
              null => null,
              final send => (draft) async {
                final accepted = await send(draft);
                if (accepted && mounted) _update(() {});
                return accepted;
              },
            }
          : floating
          ? (draft) => _sendLive(
              draft,
              active: () => _quickVisible && floatingContext.mounted,
              surface: floatingContext,
            )
          : _sendLive,
      onProfile: widget.frontend.onProfile ?? () => openMain(_openPartnerInfo),
      onHistory: widget.live != null && _ready
          ? () => showDesktopHistory(
              floatingContext ?? context,
              persona: widget.live!.persona,
              name: widget.live!.name,
              request: _window!.request,
              onOpenReference: (anchor) => openMain(() => _openReceipt(anchor)),
            )
          : null,
      onToggleReadAloud: widget.frontend.onToggleReadAloud,
      readAloud: widget.frontend.readAloud,
      openCollection: widget.live == null || !_ready
          ? null
          : (context, target, current) async {
              final source = _window;
              final live = widget.live;
              bool active() =>
                  mounted &&
                  current() &&
                  _ready &&
                  identical(source, _window) &&
                  identical(live, widget.live) &&
                  (floating
                      ? _quickVisible
                      : _section == DesktopSection.partner) &&
                  live?.persona == target.request.scope;
              if (source == null || live == null || !active()) {
                return CollectionOpenResult.denied;
              }
              return openDesktopCollectionDetail(
                context,
                target,
                active,
                connection: source,
              );
            },
      onOpenReference: widget.live == null
          ? widget.frontend.onOpenReference
          : (anchor) => openMain(() => _openReceipt(anchor)),
      onUndoBatch: widget.live == null
          ? null
          : (id) async {
              final live = widget.live;
              if (!mounted || live == null) return;
              final message = await live.undoBatch(id);
              if (!mounted || widget.live != live) return;
              _personalPage.currentState?.reloadPersonal();
              if (floating && !floatingContext.mounted) return;
              ScaffoldMessenger.of(floatingContext ?? context)
                  .showSnackBar(SnackBar(content: Text(message)));
            },
      onConfirmCard: widget.live == null
          ? widget.frontend.onConfirmCard
          : (id) => _resolvePlan(id, true),
      onCancelCard: widget.live == null
          ? widget.frontend.onCancelCard
          : (id) => _resolvePlan(id, false),
      onDirectory:
          context.dependOnInheritedWidgetOfExactType<DesktopWindowFrame>() ==
              null
          ? _openDirectory
          : null,
      onSettings: () => openMain(() => _navigate(DesktopSection.settings)),
      onPair: () => openMain(_pairFromHome),
      onAssign: (text) => openMain(() => _openAssigned(draft: text)),
    );
  }
}
