import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/theme/app_icons.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../widgets/common/app_button.dart';
import 'desktop_shortcuts.dart';
import 'desktop_preference_widgets.dart';

class DesktopShortcutPage extends StatefulWidget {
  const DesktopShortcutPage({super.key, required this.keys});
  final DesktopKeys keys;
  @override
  State<DesktopShortcutPage> createState() => _DesktopShortcutPageState();
}

class _DesktopShortcutPageState extends State<DesktopShortcutPage> {
  final _capture = FocusNode(debugLabel: 'desktop.shortcut.capture');
  DesktopAction? _editing;
  String? _message;
  DesktopKeys get keys => widget.keys;

  void _edit(DesktopAction? action) {
    setState(() {
      _editing = action;
      _message = null;
    });
    keys.captureGlobal = action == null
        ? null
        : (value) => unawaited(_apply(action, value));
    if (action != null) _capture.requestFocus();
  }

  Future<void> _apply(DesktopAction? action, int code) async {
    final message = await (action == null
        ? keys.reset()
        : keys.change(action, code));
    if (!mounted) return;
    if (message == null) {
      _edit(null);
    } else {
      setState(() => _message = message);
    }
  }

  KeyEventResult _handle(FocusNode node, KeyEvent event) {
    final action = _editing;
    if (action == null) return KeyEventResult.ignored;
    if (event is! KeyDownEvent || keys.busy) return KeyEventResult.handled;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _edit(null);
    } else if (!const [
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.controlRight,
      LogicalKeyboardKey.altLeft,
      LogicalKeyboardKey.altRight,
      LogicalKeyboardKey.shiftLeft,
      LogicalKeyboardKey.shiftRight,
      LogicalKeyboardKey.metaLeft,
      LogicalKeyboardKey.metaRight,
    ].contains(key)) {
      final kb = HardwareKeyboard.instance;
      final code = DesktopKeys.encode(
        key,
        ctrl: kb.isControlPressed,
        alt: kb.isAltPressed,
        shift: kb.isShiftPressed,
      );
      if (code == null || kb.isMetaPressed) {
        setState(() => _message = '请按 Ctrl 或 Alt 加字母、数字、方向键、空格、Enter 或 F1–F11');
      } else {
        unawaited(_apply(action, code));
      }
    }
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    keys.captureGlobal = null;
    _capture.dispose();
    super.dispose();
  }

  Widget _row(DesktopAction action) {
    final code = keys.code(action);
    final active = _editing == action;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: AppSpacing.xs,
      ),
      child: Row(
        children: [
          Expanded(child: Text(action.title)),
          AppButton(
            variant: active
                ? AppButtonVariant.secondary
                : AppButtonVariant.neutral,
            size: AppButtonSize.small,
            key: ValueKey('desktop.keyboard.${action.name}'),
            onPressed: keys.busy ? null : () => _edit(active ? null : action),
            label: active ? '请按组合键…' : DesktopKeys.describe(code),
          ),
          IconButton(
            tooltip: active ? '取消修改' : '关闭快捷键',
            icon: const Icon(AppIcons.close, size: AppIconSize.md),
            onPressed: keys.busy || !active && code == 0
                ? null
                : () => active ? _edit(null) : _apply(action, 0),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: keys,
    builder: (context, _) => Focus(
      focusNode: _capture,
      onKeyEvent: _handle,
      onFocusChange: (hasFocus) {
        if (!hasFocus && _editing != null && mounted) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_capture.hasFocus && _editing != null) _edit(null);
          });
        }
      },
      child: DesktopPreferencePage(
        title: '快捷键',
        leading: IconButton(
          icon: const Icon(AppIcons.chevronLeft),
          tooltip: '返回设置',
          onPressed: () => Navigator.of(context).pop(),
        ),
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _editing == null
                      ? '点击组合键后按下新按键，点右侧叉号关闭。'
                      : '按下新组合键，或按 Esc 取消。',
                ),
              ),
              AppButton(
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: keys.busy ? null : () => _apply(null, 0),
                label: '恢复默认',
              ),
            ],
          ),
          if ((_message ?? keys.warning) case final String message)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              child: Text(
                message,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          DesktopPreferenceGroup(
            title: '全局 · 后台可用',
            children: [_row(DesktopAction.quick)],
          ),
          DesktopPreferenceGroup(
            title: '应用内导航',
            children: [
              for (final action in DesktopAction.values.skip(1).take(7))
                _row(action),
            ],
          ),
          DesktopPreferenceGroup(
            title: '在对应页面使用',
            children: [
              for (final action in DesktopAction.values.skip(8)) _row(action),
            ],
          ),
        ],
      ),
    ),
  );
}
