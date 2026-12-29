/// 顶栏自动朗读喇叭圆石按钮（伙伴完整页胶囊、快聊浮窗、远控工作台共用语义）。
///
/// 严格两态：
/// - 关闭态：常规喇叭线框（[AppIcons.readAloud]），常规前景色，提示「开启自动朗读」；
/// - 开启态：常规喇叭实心（[AppIcons.readAloudActive]），主色高亮，提示「关闭自动朗读」。
/// 无播放动态效果；轻点切换自动播放开关（关闭时自动停播），长按打开快捷设置。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/tts/tts_read_aloud_controller.dart';
import '../../core/tts/tts_settings_store.dart';
import '../../widgets/common/app_top_bar_action_surface.dart';
import '../../widgets/common/min_touch_target.dart';
import 'tts_quick_settings_sheet.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 顶栏自动朗读喇叭按钮：44×44 圆石，与全站 [AppTopBarButton] 几何与材质同源。
class TtsReadAloudButton extends StatelessWidget {
  const TtsReadAloudButton({
    super.key,
    this.buttonKey,
    this.active,
    this.onTap,
    this.onLongPress,
    this.tooltip,
    this.liftSurface = false,
  });

  /// 按钮直径：与 [AppTopBarGeometry.buttonDiameter]（44dp）严格对齐，左右对称。
  static const double size = AppTopBarGeometry.buttonDiameter;

  /// 自动化 key。
  final Key? buttonKey;

  /// 外部给定的开启状态。null 时自动订阅 [TtsReadAloudController.settings]。
  final bool? active;

  /// 轻点回调。null 时直接切换全局自动播放总开关。
  final VoidCallback? onTap;

  /// 长按回调。null 时打开 [showTtsQuickSettingsSheet]。
  final VoidCallback? onLongPress;

  /// 自定义 tooltip。null 时按开启态在「开启自动朗读」「关闭自动朗读」间切换。
  final String? tooltip;

  /// 快聊可显式改用共用轻悬浮面；原朗读手势和两态不变。
  final bool liftSurface;

  Future<void> _handleTap() async {
    final TtsReadAloudController tts = TtsReadAloudController.shared;
    await tts.initialize();
    await tts.setEnabled(!tts.settings.value.enabled);
  }

  @override
  Widget build(BuildContext context) {
    final bool? override = active;
    if (override != null) return _buildButton(context, override);
    return ValueListenableBuilder<TtsSettings>(
      valueListenable: TtsReadAloudController.shared.settings,
      builder: (BuildContext context, TtsSettings settings, _) =>
          _buildButton(context, settings.enabled),
    );
  }

  Widget _buildButton(BuildContext context, bool enabled) {
    final tokens = context.tokenColors;
    final BorderRadius radius = BorderRadius.circular(
      context.shape.topBarPebble,
    );
    final Color iconColor = enabled
        ? tokens.primary
        : AppElevation.floatingControlForeground(context, tokens);
    final String label = tooltip ?? (enabled ? '关闭自动朗读' : '开启自动朗读');
    final activeInk = enabled && liftSurface
        ? AppTopBarActionSurface.activeReadAloudInk(context)
        : null;

    final Widget action = Material(
      color: Colors.transparent,
      shape: SmoothRectangleBorder(borderRadius: radius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        customBorder: SmoothRectangleBorder(borderRadius: radius),
        hoverColor: activeInk?.hover,
        focusColor: activeInk?.focus,
        highlightColor: activeInk?.highlight,
        splashColor: activeInk?.splash,
        onTap: onTap ?? () => unawaited(_handleTap()),
        onLongPress: onLongPress ?? () => showTtsQuickSettingsSheet(context),
        child: Center(
          child: Icon(
            enabled ? AppIcons.readAloudActive : AppIcons.readAloud,
            size: AppIconSize.md,
            color: iconColor,
          ),
        ),
      ),
    );

    return Semantics(
      key: buttonKey,
      button: true,
      toggled: enabled,
      label: label,
      child: MinTouchTarget(
        tooltip: label,
        child: SizedBox(
          width: size,
          height: size,
          child: liftSurface
              ? AppTopBarActionSurface(
                  tintOnPress: false,
                  clipContent: false,
                  child: action,
                )
              : Container(
                  width: size,
                  height: size,
                  decoration: smoothDecoration(
                    color: AppElevation.floatingControlFill(context, tokens),
                    borderRadius: radius,
                  ),
                  foregroundDecoration: smoothDecoration(
                    borderRadius: radius,
                    side: BorderSide(
                      color: context.isDarkMode
                          ? tokens.glassOverlayBorder
                          : tokens.dividerLine,
                      width: AppSpacing.dividerWidth,
                    ),
                  ),
                  child: action,
                ),
        ),
      ),
    );
  }
}
