import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../../core/platform/quick_chat_wake_channel.dart';

/// 每次新开快聊仅在首帧和窗口就绪后申请一次焦点。输入连接、键盘和选区由
/// EditableText 管理。恢复前台、输入法收起和布局变化不产生第二次申请。
class QuickChatFocus with WidgetsBindingObserver {
  QuickChatFocus(
    this._context,
    this._focus,
    this._draft, {
    required this.external,
  }) {
    WidgetsBinding.instance.addObserver(this);
    if (!external) unawaited(QuickChatWakeChannel.inAppOpen(true));
    _afterFrame();
  }

  final BuildContext _context;
  FocusNode _focus;
  TextEditingController _draft;
  final bool external;
  bool _waiting = true;
  bool _disposed = false;
  bool _observing = true;
  bool _tracking = false;
  bool _focusReported = false;
  bool _keyboardSeen = false;

  /// 首帧之后配对才可能读完。只有输入框仍在使用时才转移焦点；
  /// 已离开输入框的用户不会被异步回包再次唤起。
  void transfer(FocusNode next, TextEditingController draft) {
    if (_disposed || _focus == next) return;
    final focused = _focus.hasPrimaryFocus;
    if (_tracking) {
      _focus.removeListener(_onFocus);
      _draft.removeListener(_onEdit);
    }
    _focus = next;
    _draft = draft;
    if (_tracking) {
      if (!focused || draft.text.isNotEmpty) {
        _stop();
      } else {
        next.addListener(_onFocus);
        if (_watchingInput) draft.addListener(_onEdit);
      }
    }
    if (!focused || !_foreground) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed ||
          _focus != next ||
          !_foreground ||
          next.context?.mounted != true ||
          !next.canRequestFocus ||
          ModalRoute.isCurrentOf(_context) == false) {
        return;
      }
      next.requestFocus();
    });
  }

  bool _watchingInput = false;
  int? _ticket;

  bool get _foreground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  void _afterFrame() {
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      if (_disposed || !_waiting || !_foreground) return;
      _waiting = false;
      if (_focus.context?.mounted != true ||
          !_focus.canRequestFocus ||
          _focus.hasFocus ||
          ModalRoute.isCurrentOf(_context) == false) {
        _stop();
        return;
      }
      if (external && QuickChatWakeChannel.supported && _draft.text.isEmpty) {
        _tracking = true;
        _focus.addListener(_onFocus);
        GestureBinding.instance.pointerRouter.addGlobalRoute(_pointer);
      } else {
        _stop();
      }
      _focus.requestFocus();
    });
    binding.ensureVisualUpdate();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_waiting && state == AppLifecycleState.resumed) _afterFrame();
    if (_tracking && state != AppLifecycleState.resumed) _stop();
  }

  // 试按必须由本次自动聚焦带出软键盘。手点输入框补开的键盘不计入通过。
  void _pointer(PointerEvent event) {
    if (event is PointerDownEvent) _stop();
  }

  void _onFocus() {
    if (!_focus.hasPrimaryFocus) {
      _stop();
    } else if (!_focusReported) {
      _focusReported = true;
      unawaited(_checkWake());
      didChangeMetrics();
    }
  }

  Future<void> _checkWake() async {
    final ticket = await QuickChatWakeChannel.focused();
    if (!_tracking) return;
    if (ticket == null) {
      _stop();
      return;
    }
    _ticket = ticket;
    if (_keyboardSeen) await _observeInput(ticket);
  }

  // 快聊的 Scaffold 已处理底部内边距，取视图本身的输入法占用高度。
  bool get _keyboardVisible => View.of(_context).viewInsets.bottom > 0;

  @override
  void didChangeMetrics() {
    if (!_tracking || !_focusReported) return;
    if (_keyboardSeen) {
      if (!_keyboardVisible) _stop();
      return;
    }
    if (!_keyboardVisible || !_focus.hasPrimaryFocus) return;
    // 以键盘首次可见为界，排除已有文字。聚焦的回报也可能晚于键盘。
    if (_draft.text.isNotEmpty) {
      _stop();
      return;
    }
    _keyboardSeen = true;
    final ticket = _ticket;
    if (ticket != null) unawaited(_observeInput(ticket));
  }

  Future<void> _observeInput(int ticket) async {
    final needsInput = await QuickChatWakeChannel.keyboard(ticket);
    if (!_tracking) return;
    if (needsInput != true) {
      _stop();
      return;
    }
    _watchingInput = true;
    _draft.addListener(_onEdit);
    // 试按者可能已在等待回报期间打完第一个字，按同样的焦点和组词条件检查。
    _onEdit();
  }

  void _onEdit() {
    if (!_tracking ||
        _draft.text.isEmpty ||
        !_focus.hasPrimaryFocus ||
        !_keyboardVisible ||
        !_draft.value.composing.isCollapsed) {
      return;
    }
    final ticket = _ticket!;
    _stop();
    unawaited(QuickChatWakeChannel.edited(ticket));
  }

  void _stop() {
    if (_observing) {
      WidgetsBinding.instance.removeObserver(this);
      _observing = false;
    }
    if (!_tracking) return;
    _tracking = false;
    _focus.removeListener(_onFocus);
    _draft.removeListener(_onEdit);
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_pointer);
  }

  void dispose() {
    _disposed = true;
    _stop();
    if (!external) unawaited(QuickChatWakeChannel.inAppOpen(false));
  }
}
