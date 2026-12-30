/// 对话页顶栏：
/// - 完整对话页：左「远控工作台」圆石钮（含角标）· 中席位徽标 · 右双槽圆石胶囊「喇叭 + 更多（查往来首项）」；
/// - 快聊浮窗：左「全屏进入完整对话」圆石钮 · 中席位徽标 · 右「自动朗读喇叭」圆石钮。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import 'package:dshpartner/widgets/common/partner_directory.dart';

import '../../features/remote_workbench/session_directory_actions.dart';
import '../../widgets/common/partner_surface.dart';
import '../../core/partner/partner_copy.dart';
import '../../widgets/common/companion_portrait.dart';
import '../../app/settings/pages/partner_link_page.dart';
import '../../app/runtime/app_runtime_container.dart';
import '../../features/remote_workbench/partner_office.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/tts/tts_read_aloud_controller.dart';
import '../../core/tts/tts_settings_store.dart';
import '../../devtest/automation_keys.dart';
import '../../features/remote_workbench/remote_connection_page.dart';
import '../../features/remote_workbench/remote_network_details_sheet.dart';
import '../../features/remote_workbench/remote_toolbox_page.dart';
import '../../remote/host_link.dart';
import '../../remote/remote_diagnostics.dart';
import '../../remote/remote_session_port.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_top_bar.dart';
import '../../widgets/common/app_top_bar_action_surface.dart';
import 'partner_active_session_controller.dart' show ActiveSessionStatus;
import 'partner_active_session_panel.dart' show ActiveSessionBadge;
import 'partner_chat_view_models.dart';
import 'partner_seat_badge.dart';
import 'top_bar_dual_action_capsule.dart';
import 'tts_quick_settings_sheet.dart';
import 'tts_read_aloud_button.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 对话页顶栏（完整页与快聊浮层共用同一套几何，两端均严格采用圆石设计规范）。
class PartnerChatTopBar extends StatefulWidget {
  const PartnerChatTopBar({
    super.key,
    required this.mode,
    required this.moreMenuItems,
    required this.phaseStatus,
    required this.seatVm,
    this.seatMeasureKey,
    required this.currentDraft,
    required this.onOpenSessions,
    this.showHistory = true,
    this.onReturnToPartner,
    required this.onTapRemote,
    this.badgeStatus,
    required this.onSeatTap,
    required this.onSeatLongPress,
    this.onSeatDoubleTap,
    this.onExpandToFull,
    this.onDismissOverlay,
    this.onMoreBranchTap,
    this.onToggleReadAloud,
    this.readAloudActive,
    this.onOpenReadAloudSettings,
  });

  final PartnerChatPresentationMode mode;
  final List<AppOverflowMenuItem> moreMenuItems;
  final ValueListenable<String?> phaseStatus;
  final PartnerSeatVm seatVm;
  final GlobalKey? seatMeasureKey;
  final String Function() currentDraft;
  final VoidCallback onOpenSessions;
  final bool showHistory;
  final VoidCallback? onReturnToPartner;

  /// 轻点左侧远控圆石钮：回传按钮屏幕矩形。
  final ValueChanged<Rect> onTapRemote;

  /// 在途事项角标：null 表示无角标。
  final ActiveSessionStatus? badgeStatus;
  final VoidCallback onSeatTap;
  final VoidCallback onSeatLongPress;
  final VoidCallback? onSeatDoubleTap;
  final ValueChanged<String>? onExpandToFull;
  final VoidCallback? onDismissOverlay;
  final ValueChanged<AppOverflowMenuItem>? onMoreBranchTap;

  /// 轻点自动朗读喇叭。null 时走全局自动播放总开关切换。
  final VoidCallback? onToggleReadAloud;

  /// 外部给定的自动朗读开启态；null 时直接订阅 [TtsReadAloudController.settings]。
  final bool? readAloudActive;

  /// 长按喇叭：打开快捷设置。null 时直接弹 [showTtsQuickSettingsSheet]。
  final VoidCallback? onOpenReadAloudSettings;

  @override
  State<PartnerChatTopBar> createState() => _PartnerChatTopBarState();
}

class _PartnerChatTopBarState extends State<PartnerChatTopBar> {
  final GlobalKey _remoteButtonKey = GlobalKey();

  Future<void> _defaultToggleAutoReadAloud() async {
    final TtsReadAloudController tts = TtsReadAloudController.shared;
    await tts.initialize();
    await tts.setEnabled(!tts.settings.value.enabled);
  }

  Rect _remoteButtonRect() {
    final RenderBox box =
        _remoteButtonKey.currentContext!.findRenderObject()! as RenderBox;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  Widget _buildLeftRemoteButton(BuildContext context) {
    final tokens = context.tokenColors;
    final BorderRadius radius = BorderRadius.circular(
      context.shape.topBarPebble,
    );
    final Color iconColor = AppElevation.floatingControlForeground(
      context,
      tokens,
    );
    return Semantics(
      key: AutomationKeys.partnerTopBarRemoteButton,
      button: true,
      label: '电脑工作台',
      child: Tooltip(
        message: '电脑工作台',
        child: SizedBox(
          key: _remoteButtonKey,
          width: AppTopBarGeometry.buttonDiameter,
          height: AppTopBarGeometry.buttonDiameter,
          child: AppTopBarActionSurface(
            tintOnPress: false,
            clipContent: false,
            child: Material(
              color: Colors.transparent,
              shape: SmoothRectangleBorder(borderRadius: radius),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                customBorder: SmoothRectangleBorder(borderRadius: radius),
                onTap: () => widget.onTapRemote(_remoteButtonRect()),
                onLongPress: () => _showRemoteCapsuleMenu(_remoteButtonRect()),
                child: Center(
                  child: SizedBox(
                    width: AppIconSize.md,
                    height: AppIconSize.md,
                    child: Stack(
                      alignment: Alignment.center,
                      clipBehavior: Clip.none,
                      children: <Widget>[
                        Icon(
                          AppIcons.remoteWorkbench,
                          size: AppIconSize.md,
                          color: iconColor,
                        ),
                        if (widget.badgeStatus != null)
                          Positioned(
                            top: -AppSpacing.half,
                            right: -AppSpacing.half,
                            child: ActiveSessionBadge(
                              status: widget.badgeStatus!,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFullPageRightCapsule(BuildContext context, bool autoPlayOn) {
    final tokens = context.tokenColors;
    return TopBarDualActionCapsule(
      liftSurface: true,
      leftIcon: autoPlayOn ? AppIcons.readAloudActive : AppIcons.readAloud,
      leftIconColor: autoPlayOn ? tokens.primary : null,
      leftLabel: autoPlayOn ? '关闭自动朗读' : '开启自动朗读',
      leftButtonKey: const ValueKey<String>('partner.topbar.readAloud'),
      onTapRemote: (_) =>
          (widget.onToggleReadAloud ??
                  () => unawaited(_defaultToggleAutoReadAloud()))
              .call(),
      onLongPressRemote: (_) =>
          (widget.onOpenReadAloudSettings ??
                  () => showTtsQuickSettingsSheet(context))
              .call(),
      // 查往来固定作为「更多」首项，左侧不再放三条横线按钮。
      moreMenuItems: <AppOverflowMenuItem>[
        if (widget.showHistory)
          AppOverflowMenuItem(
            icon: AppIcons.history,
            label: '查往来',
            onTap: widget.onOpenSessions,
          ),
        ...widget.moreMenuItems,
      ],
      onBranchTap: widget.onMoreBranchTap,
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool isQuick =
        widget.mode == PartnerChatPresentationMode.quickOverlay;
    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.topCenter,
      children: <Widget>[
        const SizedBox(width: double.infinity),
        // 左槽：完整页放「远控工作台」圆石钮；快聊对称放「全屏进入完整对话」圆石钮。
        Positioned(
          left: AppTopBarGeometry.horizontalPadding,
          top: 0,
          child: isQuick
              ? AppTopBarButton(
                  key: const ValueKey<String>('quick_chat_expand'),
                  icon: AppIcons.maximize,
                  tooltip: '进入完整对话',
                  liftSurface: true,
                  onPressed: () =>
                      widget.onExpandToFull?.call(widget.currentDraft()),
                )
              : DirectoryScope.maybeOf(context) == null
              ? _buildLeftRemoteButton(context)
              : PartnerDirectoryButton(
                  directory: (close) => PartnerDirectory(
                    title: '会话',
                    onClose: close,
                    items: const [],
                    searchableContent: (query) => PartnerOfficeDirectory(
                      pageContext: context,
                      close: close,
                      hub: true,
                      query: query,
                      actions: SessionDirectoryActions.maybeOf(context),
                      onPair: () => openPartnerLinkPage(context),
                    ),
                    more: AppOverflowMenu(
                      tooltip: '会话更多',
                      items: [
                        for (final item in _directoryMenu(context))
                          AppOverflowMenuItem(
                            icon: item.icon,
                            label: item.label,
                            onTap: () {
                              close();
                              item.onTap();
                            },
                          ),
                      ],
                    ),
                    footer: Material(
                      color: context.tokenColors.surfaceCard,
                      borderRadius: BorderRadius.circular(context.shape.button),
                      child: PartnerActionRow(
                        title: PartnerCopy.name,
                        subtitle: '我的伙伴',
                        leading: CompanionPortrait(
                          size: AppSpacing.xl,
                          path: widget.seatVm.loadedPack?.avatarPath,
                          viewport:
                              widget.seatVm.loadedPack?.manifest.seatViewport,
                        ),
                        onTap: () {
                          close();
                          widget.onReturnToPartner?.call();
                        },
                      ),
                    ),
                  ),
                ),
        ),
        // 右槽：完整页为唯一的双槽圆石胶囊「喇叭 + 更多」；快聊为对称的「喇叭」圆石钮。
        Positioned(
          right: AppTopBarGeometry.horizontalPadding,
          top: 0,
          child: isQuick
              ? TtsReadAloudButton(
                  buttonKey: const ValueKey<String>('quick_chat_read_aloud'),
                  liftSurface: true,
                  active: widget.readAloudActive,
                  onTap: widget.onToggleReadAloud,
                  onLongPress: widget.onOpenReadAloudSettings,
                )
              : (widget.readAloudActive != null
                    ? _buildFullPageRightCapsule(
                        context,
                        widget.readAloudActive!,
                      )
                    : ValueListenableBuilder<TtsSettings>(
                        valueListenable: TtsReadAloudController.shared.settings,
                        builder: (BuildContext ctx, TtsSettings settings, _) =>
                            _buildFullPageRightCapsule(ctx, settings.enabled),
                      )),
        ),
        // 中列：席位 + 名牌气泡（严格居中）。
        SizeChangedLayoutNotifier(
          key: widget.seatMeasureKey,
          child: PartnerSeatBadge(
            vm: widget.seatVm,
            phaseStatus: widget.phaseStatus,
            rightChromeWidth: isQuick
                ? TtsReadAloudButton.size
                : TopBarDualActionCapsule.totalWidth,
            onTap: widget.onSeatTap,
            onDoubleTap: widget.onSeatDoubleTap,
            onLongPress: widget.onSeatLongPress,
          ),
        ),
      ],
    );
  }

  List<AppOverflowMenuItem> _directoryMenu(BuildContext context) => [
    AppOverflowMenuItem(
      icon: AppIcons.add,
      label: '新建交办',
      onTap: () => openComputerWork(context, create: true),
    ),
    AppOverflowMenuItem(
      icon: AppIcons.layers,
      label: '交办的事',
      onTap: () => openComputerWork(context),
    ),
    if (widget.showHistory)
      AppOverflowMenuItem(
        icon: AppIcons.history,
        label: '查往来',
        onTap: widget.onOpenSessions,
      ),
    AppOverflowMenuItem(
      icon: AppIcons.remoteHost,
      label: '电脑与配对',
      onTap: () => openPartnerLinkPage(context),
    ),
    AppOverflowMenuItem(
      icon: AppIcons.toolbox,
      label: '管理工具',
      onTap:
          SessionDirectoryActions.maybeOf(context)?.manageTools ??
          () =>
              openPhoneOfficeTools(context, () => openPartnerLinkPage(context)),
    ),
  ];

  void _showRemoteCapsuleMenu(Rect anchor) {
    if (!mounted) return;
    void open(Widget page) {
      if (!mounted) return;
      unawaited(
        Navigator.of(context)
            .push(MaterialPageRoute<void>(builder: (_) => page)),
      );
    }

    unawaited(
      AppOverflowMenu.openAt(context, anchor, [
        AppOverflowMenuItem(
          icon: AppIcons.remoteWorkbench,
          label: '切换 / 管理电脑',
          onTap: () => open(const RemoteConnectionPage()),
        ),
        AppOverflowMenuItem(
          icon: AppIcons.toolbox,
          label: '电脑工具箱',
          onTap: () => open(const RemoteToolboxPage()),
        ),
        AppOverflowMenuItem(
          icon: AppIcons.activity,
          label: '当前连接详情',
          onTap: () {
            if (mounted) _showRemoteLinkDetails();
          },
        ),
      ]),
    );
  }

  void _showRemoteLinkDetails() {
    final RemoteSessionPort? port =
        AppRuntimeContainer.instance.remoteSessionPort;
    final link = port == null ? null : RemoteNetworkDetailsLink.fromPort(port);
    final phase = link?.phase;
    unawaited(
      showRemoteNetworkDetailsSheet(
        context,
        hostLabel: port?.activeHostLabel ?? '',
        linkState: phase == HostLinkState.connected && link?.live != true
            ? HostLinkState.connecting
            : phase ?? HostLinkState.idle,
        rawPath: link?.currentPath ?? '',
        records: port?.diagnostics.records ?? const <RemoteLogRecord>[],
      ),
    );
  }
}
