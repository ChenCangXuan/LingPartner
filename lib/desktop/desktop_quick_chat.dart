part of 'desktop_window.dart';

/// 只管理第二个窗口。对话、输入、草稿与发送均由桌面伙伴页处理。
extension _QuickChatWindow on _PartnerWindowState {
  static const _channel = MethodChannel('dshpartner/desktop_shell');

  Future<void> _openQuickChat() async {
    if (!mounted || _quickOpening || _confirming || _editingIdentity) return;
    if (_keys.captureGlobal case final capture?) {
      capture(_keys.code(DesktopAction.quick));
      return;
    }
    _quickOpening = true;
    try {
      final dispatcher = PlatformDispatcher.instance;
      final opened = await _channel.invokeMapMethod<String, Object?>(
        'showQuickChat',
        dispatcher.engineId,
      );
      if (!mounted || _editingIdentity) {
        await DesktopKeys.finishQuickChat();
        return;
      }
      final id = opened?['view'];
      final view = id is int ? widget.shell?.viewById(id) : null;
      if (view == null || view == dispatcher.implicitView) {
        throw PlatformException(code: 'no_view');
      }
      _update(() {
        _quickView = view;
        _quickVisible = true;
        _quickPinned = opened?['pinned'] == true;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final page = _quickPage.currentState;
        if (mounted &&
            _quickVisible &&
            page != null &&
            ModalRoute.isCurrentOf(page.context) == true) {
          page.focusInput();
        }
      });
    } on PlatformException {
      await DesktopKeys.finishQuickChat();
      if (mounted) _update(() => _error = '快聊窗口无法打开，请重新启动灵伙伴。');
    } on MissingPluginException {
      if (mounted) _update(() => _error = '当前窗口不支持全局快聊。');
    } finally {
      _quickOpening = false;
    }
  }

  void _quickHidden() {
    if (mounted && _quickVisible) _update(() => _quickVisible = false);
  }

  Future<void> _hideQuick() async {
    _quickHidden();
    await DesktopKeys.finishQuickChat();
  }

  Future<void> _pinQuick() async {
    final pinned = await _channel.invokeMethod<bool>('pinQuickChat');
    if (mounted && pinned != null) _update(() => _quickPinned = pinned);
  }

  Future<void> _leaveQuickFor(VoidCallback action) async {
    _quickHidden();
    await _channel.invokeMethod<void>('expandQuickChat');
    if (mounted) action();
  }

  Future<void> _expandQuick() async {
    final main = _partnerPage.currentState;
    final quick = _quickPage.currentState;
    final moved = main != null && quick != null && quick.transferTo(main);
    await _leaveQuickFor(() {
      _navigate(DesktopSection.partner);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _partnerPage.currentState?.focusInput();
        if (!moved) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('快聊草稿仍保留在浮窗中。')));
        }
      });
    });
  }

  Widget? _quickSurface() {
    final view = _quickView;
    if (view == null) return null;
    return View(
      view: view,
      child: buildDesktopMaterialApp(
        appearance: appearanceNotifier.value,
        floating: true,
        home: Builder(
          builder: (surface) => TickerMode(
            enabled: _quickVisible,
            child: Offstage(
              offstage: !_quickVisible,
              child: ExcludeFocus(
                excluding: !_quickVisible,
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.escape):
                        _hideQuick,
                  },
                  child: Scaffold(
                    key: const ValueKey('desktop.quickChat'),
                    backgroundColor: surface.tokenColors.surfaceBase,
                    body: _home(floatingContext: surface),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
