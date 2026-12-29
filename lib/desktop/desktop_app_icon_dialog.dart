import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../core/config/app_icon_settings.dart';
import '../core/config/appearance_settings.dart';
import '../core/extensions/context_extension.dart';
import '../core/platform/app_icon_channel.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/smooth_corner.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_dialog_actions.dart';
import 'desktop_appearance_controls.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_app_icon.dart';
import 'desktop_preference_widgets.dart';
import 'windows_launch.dart';

typedef DesktopAppIconWrite = Future<DesktopAppIconValue> Function({
  required String operationId,
  required int expectedVersion,
  required AppIconVariant variant,
});

final Expando<_DesktopIconPlatformQueue> _platformQueues =
    Expando<_DesktopIconPlatformQueue>();

/// 从当前窗口的连接读取图标，显示设置摘要并打开预览。
final class DesktopAppearanceButton extends StatefulWidget {
  const DesktopAppearanceButton({
    super.key,
    required this.connection,
    required this.platform,
    required this.enabled,
    this.compact = false,
  });

  final DesktopNotesConnection connection;
  final AppIconPlatform platform;
  final bool enabled;
  final bool compact;

  @override
  State<DesktopAppearanceButton> createState() =>
      _DesktopAppearanceButtonState();
}

class _DesktopAppearanceButtonState extends State<DesktopAppearanceButton> {
  DesktopAppIconValue? _current;
  AppIconVariant? _applied;
  Object? _loadFailure;
  Future<void> _loading = Future<void>.value();
  int _generation = 0;
  DesktopNotesConnection? _opening;

  @override
  void initState() {
    super.initState();
    _beginLoad();
  }

  @override
  void didUpdateWidget(covariant DesktopAppearanceButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.connection, widget.connection)) {
      _beginLoad();
    }
  }

  bool _owns(DesktopNotesConnection connection, int generation) =>
      mounted &&
      identical(widget.connection, connection) &&
      _generation == generation;

  void _beginLoad() {
    final DesktopNotesConnection connection = widget.connection;
    final int generation = ++_generation;
    _current = null;
    _loadFailure = null;
    final Future<DesktopAppIconValue> pending = DesktopAppIconConnection(
      connection.request,
    ).read();
    _loading = _finishLoad(connection, generation, pending);
  }

  Future<void> _finishLoad(
    DesktopNotesConnection connection,
    int generation,
    Future<DesktopAppIconValue> pending,
  ) async {
    final DesktopAppIconValue value;
    try {
      value = await pending;
    } on Object catch (error) {
      if (_owns(connection, generation)) {
        _loadFailure = error;
      }
      return;
    }
    if (!_owns(connection, generation)) return;
    _current = value;
    try {
      await _applyPlatform(connection, generation, value.variant);
    } on _StaleDesktopAppearance {
      return;
    } on MissingPluginException {
      // Hosts without the native channel still expose the saved value.
    } on PlatformException {
      // The next explicit confirmation reports any system-side failure.
    } on UnsupportedError {
      // Widget tests can render the desktop surface off Windows.
    } on Object {
      return;
    }
  }

  Future<void> _applyPlatform(
    DesktopNotesConnection connection,
    int generation,
    AppIconVariant variant,
  ) {
    final platform = widget.platform;
    final queue = _platformQueues[platform] ??= _DesktopIconPlatformQueue();
    return queue.run(() async {
      if (!_owns(connection, generation)) {
        throw const _StaleDesktopAppearance();
      }
      if (_applied == variant) return;
      await platform.apply(variant);
      _applied = variant;
      if (!_owns(connection, generation)) {
        throw const _StaleDesktopAppearance();
      }
    });
  }

  Future<DesktopAppIconValue> _readFor(
    DesktopNotesConnection connection,
    int generation,
  ) async {
    if (!_owns(connection, generation)) {
      throw const _StaleDesktopAppearance();
    }
    final value = await DesktopAppIconConnection(connection.request).read();
    if (!_owns(connection, generation)) {
      throw const _StaleDesktopAppearance();
    }
    return value;
  }

  Future<DesktopAppIconValue> _writeFor(
    DesktopNotesConnection connection,
    int generation, {
    required String operationId,
    required int expectedVersion,
    required AppIconVariant variant,
  }) async {
    if (!_owns(connection, generation)) {
      throw const _StaleDesktopAppearance();
    }
    final saved = await DesktopAppIconConnection(connection.request).set(
      operationId: operationId,
      expectedVersion: expectedVersion,
      variant: variant,
    );
    if (!_owns(connection, generation)) {
      throw const _StaleDesktopAppearance();
    }
    return saved;
  }

  Future<DesktopAppIconValue?> _loadOrRetry(
    DesktopNotesConnection connection,
    int generation,
  ) async {
    var owner = connection;
    var load = generation;
    await _loading;
    if (!mounted) return null;
    while (_owns(owner, load) && _current == null) {
      final bool retry;
      if (_loadFailure != null) {
        final BuildContext dialogContext = context;
        if (!dialogContext.mounted) return null;
        retry = await DesktopAppIconDialog.showUnavailable(dialogContext);
      } else {
        return null;
      }
      if (!_owns(owner, load) || !retry) return null;
      _beginLoad();
      owner = widget.connection;
      load = _generation;
      await _loading;
    }
    if (!_owns(owner, load)) return null;
    return _current;
  }

  Future<void> _open() async {
    final DesktopNotesConnection opening = widget.connection;
    if (identical(_opening, opening)) return;
    _opening = opening;
    var generation = _generation;
    try {
      final current = await _loadOrRetry(opening, generation);
      if (current == null || !_owns(opening, _generation)) return;
      generation = _generation;
      if (_applied != current.variant) {
        try {
          await _applyPlatform(opening, generation, current.variant);
        } on _StaleDesktopAppearance {
          return;
        } on Object {
          // The picker still shows the saved choice.
        }
      }
      if (!_owns(opening, generation)) return;
      if (!mounted) return;
      final selected = await DesktopAppIconDialog.show(
        context,
        current: current,
        read: () => _readFor(opening, generation),
        write:
            ({
              required String operationId,
              required int expectedVersion,
              required AppIconVariant variant,
            }) => _writeFor(
              opening,
              generation,
              operationId: operationId,
              expectedVersion: expectedVersion,
              variant: variant,
            ),
        platform: _BoundDesktopIconPlatform(
          (variant) => _applyPlatform(opening, generation, variant),
        ),
        onRestored: (value) {
          if (_owns(opening, generation)) _current = value;
        },
      );
      if (selected != null && _owns(opening, generation)) {
        setState(() {
          _current = selected;
        });
      }
    } finally {
      if (identical(_opening, opening)) _opening = null;
    }
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<AppearanceSettings>(
        valueListenable: appearanceNotifier,
        builder: (context, appearance, _) {
          final row = PartnerActionRow(
            key: const ValueKey<String>('desktop.appearance.open'),
            title: '外观',
            subtitle: appearance.themeMode.label,
            icon: AppIcons.appearance,
            trailing: widget.compact
                ? null
                : Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.sm,
                    color: context.tokenColors.textTertiary,
                  ),
            onTap: widget.enabled ? () => unawaited(_open()) : null,
          );
          return widget.compact
              ? Tooltip(message: '外观', excludeFromSemantics: true, child: row)
              : row;
        },
      );
}

final class _StaleDesktopAppearance implements Exception {
  const _StaleDesktopAppearance();
}

final class _BoundDesktopIconPlatform implements AppIconPlatform {
  const _BoundDesktopIconPlatform(this._apply);

  final Future<void> Function(AppIconVariant) _apply;

  @override
  Future<void> apply(AppIconVariant variant) => _apply(variant);
}

final class _DesktopIconPlatformQueue {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final previous = _tail;
    final result = previous.then<T>((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}

/// Centered application-icon picker used by the Windows desktop window.
final class DesktopAppIconDialog extends StatefulWidget {
  const DesktopAppIconDialog({
    super.key,
    required this.current,
    required this.read,
    required this.write,
    required this.platform,
    this.onRestored,
  });

  final DesktopAppIconValue current;
  final Future<DesktopAppIconValue> Function() read;
  final DesktopAppIconWrite write;
  final AppIconPlatform platform;
  final ValueChanged<DesktopAppIconValue>? onRestored;

  static const _uuid = Uuid();

  static Future<DesktopAppIconValue?> show(
    BuildContext context, {
    required DesktopAppIconValue current,
    required Future<DesktopAppIconValue> Function() read,
    required DesktopAppIconWrite write,
    required AppIconPlatform platform,
    ValueChanged<DesktopAppIconValue>? onRestored,
  }) => AppCenterDialog.showBuilder<DesktopAppIconValue>(
    context,
    barrierDismissible: false,
    builder: (_) => DesktopAppIconDialog(
      current: current,
      read: read,
      write: write,
      platform: platform,
      onRestored: onRestored,
    ),
  );

  static Future<bool> showUnavailable(BuildContext context) async {
    final retry = await AppCenterDialog.showWithTitle<bool>(
      context,
      title: '应用图标',
      barrierDismissible: false,
      child: const Text('这次没有读到这台电脑的应用图标设置。可以重试，原来的图标不会改变。'),
      actions: AppDialogActions(
        confirmKey: const ValueKey<String>('appearance.icon.retry'),
        cancelKey: const ValueKey<String>('appearance.icon.unavailable.close'),
        confirmLabel: '重试',
        cancelLabel: '关闭',
        onConfirm: () => Navigator.of(context).pop(true),
        onCancel: () => Navigator.of(context).pop(false),
      ),
    );
    return retry ?? false;
  }

  @override
  State<DesktopAppIconDialog> createState() => _DesktopAppIconDialogState();
}

class _DesktopAppIconDialogState extends State<DesktopAppIconDialog> {
  late DesktopAppIconValue _current = widget.current;
  late AppIconVariant _selected = widget.current.variant;
  late AppearanceSettings _beforeAppearance;
  late AppearanceThemeMode _themeMode;
  bool _appearanceSaved = false;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _beforeAppearance = appearanceNotifier.value;
    _themeMode = _beforeAppearance.themeMode;
  }

  void _previewAppearance() {
    appearanceNotifier.value = _beforeAppearance.copyWith(
      themeMode: _themeMode,
    );
  }

  void _restorePreview() {
    // 图标写入失败后仍可再次预览，取消应回到最近一次保存的配色。
    if (_themeMode != _beforeAppearance.themeMode) {
      appearanceNotifier.value = _beforeAppearance;
    }
  }

  void _setThemeMode(AppearanceThemeMode mode) {
    if (_busy || _themeMode == mode) return;
    setState(() {
      _themeMode = mode;
      _error = null;
    });
    _previewAppearance();
  }

  void _dismissStale() {
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    Navigator.of(context).pop();
  }

  Future<void> _confirm() async {
    if (_busy || !mounted) return;
    final before = _current;
    final selected = _selected;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_themeMode != _beforeAppearance.themeMode) {
        try {
          _beforeAppearance = await _beforeAppearance.setThemeMode(_themeMode);
          _appearanceSaved = true;
        } on Object {
          AppearanceSettings restored = _beforeAppearance;
          try {
            restored = await _beforeAppearance.loadCommitted();
          } on Object {
            // Keep the last confirmed appearance when the store is unreadable.
          }
          _beforeAppearance = restored;
          _appearanceSaved = false;
          appearanceNotifier.value = restored;
          if (!mounted) return;
          setState(() {
            _themeMode = restored.themeMode;
            _busy = false;
            _error = '没有保存这次外观设置，仍使用原来的外观。请重新打开后再试。';
          });
          return;
        }
      }
      if (selected == before.variant) {
        if (mounted) Navigator.of(context).pop(before);
        return;
      }
      await widget.platform.apply(selected);
      if (!mounted) return;
      final operationId = DesktopAppIconDialog._uuid.v4();
      final saved = await widget.write(
        operationId: operationId,
        expectedVersion: before.version,
        variant: selected,
      );
      if (!mounted) return;
      Navigator.of(context).pop(saved);
    } on _StaleDesktopAppearance {
      _dismissStale();
      return;
    } on Object {
      if (!mounted) return;
      var restored = before;
      try {
        final latest = await widget.read();
        if (!mounted) return;
        restored = latest;
        widget.onRestored?.call(latest);
        await widget.platform.apply(latest.variant);
        if (!mounted) return;
      } on _StaleDesktopAppearance {
        _dismissStale();
        return;
      } on Object {
        if (!mounted) return;
        try {
          await widget.platform.apply(before.variant);
          if (!mounted) return;
        } on _StaleDesktopAppearance {
          _dismissStale();
          return;
        } on Object {
          // The message below is explicit about the uncertain system state.
        }
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _current = restored;
        _selected = restored.variant;
        final String iconFailure =
            restored.variant == before.variant &&
                restored.version == before.version
            ? '没有保存这次选择，仍使用原来的图标。请重新打开外观后再试。'
            : '没有收到保存确认。已重新读取资料，当前显示的是实际保存的图标。';
        _error = _appearanceSaved ? '深浅色已保存。$iconFailure' : iconFailure;
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<Object?>(
    canPop: !_busy,
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) _restorePreview();
    },
    child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (!_busy) Navigator.of(context).maybePop();
        },
      },
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: AppCenterDialog(
          title: '外观',
          subtitle: '即时预览深浅色，取消后还原。',
          maxHeightFraction: AppCenterDialog.heightTall,
          showClose: !_busy,
          actions: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_error case final error?) ...[
                DesktopPreferenceNotice(error, error: true),
                const SizedBox(height: AppSpacing.md),
              ],
              AppDialogActions(
                confirmKey: const ValueKey<String>('appearance.icon.confirm'),
                cancelKey: const ValueKey<String>('appearance.icon.cancel'),
                confirmLabel: '保存',
                cancelLabel: '取消',
                confirmLoading: _busy,
                cancelEnabled: !_busy,
                onConfirm: _confirm,
                onCancel: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DesktopAppearanceControls(
                busy: _busy,
                selected: _themeMode,
                onChanged: _setThemeMode,
              ),
              DesktopPreferenceGroup(
                title: '应用图标',
                divided: false,
                children: [
                  Row(
                    children: [
                      for (final variant in AppIconVariant.values)
                        Expanded(
                          child: _IconChoice(
                            key: ValueKey<String>(
                              'appearance.icon.${variant.wire}',
                            ),
                            variant: variant,
                            selected: variant == _selected,
                            enabled: !_busy,
                            onTap: () {
                              if (_busy || _selected == variant) return;
                              setState(() {
                                _selected = variant;
                                _error = null;
                              });
                            },
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    '保存后更新这台电脑的窗口和任务栏图标。',
                    style: context.textTheme.bodySmall?.copyWith(
                      color: context.tokenColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _IconChoice extends StatelessWidget {
  const _IconChoice({
    super.key,
    required this.variant,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final AppIconVariant variant;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final shape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.radius2xl),
    );
    return Semantics(
      selected: selected,
      button: true,
      enabled: enabled,
      inMutuallyExclusiveGroup: true,
      child: Material(
        shape: shape,
        color: selected ? colors.primaryTint1 : Colors.transparent,
        child: InkWell(
          customBorder: shape,
          onTap: enabled ? onTap : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.sm,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Image.asset(
                  variant.previewAsset,
                  width: AppIconSize.huge,
                  height: AppIconSize.huge,
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.high,
                  excludeFromSemantics: true,
                ),
                const SizedBox(height: AppSpacing.s1_5),
                Text(
                  variant.label,
                  style: context.textTheme.bodySmall?.copyWith(
                    color: colors.textPrimary,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
                const SizedBox(height: AppSpacing.half),
                SizedBox(
                  height: AppSpacing.space5,
                  child: selected
                      ? ExcludeSemantics(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  AppIcons.checkCircleBold,
                                  size: AppIconSize.xxs,
                                  color: colors.primaryText,
                                ),
                                const SizedBox(width: AppSpacing.half),
                                Text(
                                  '已选',
                                  style: context.textTheme.labelSmall?.copyWith(
                                    color: colors.primaryText,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
