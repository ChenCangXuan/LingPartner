/// 远控工作台会话抽屉的顶部品牌行，以及工作区与四筛选合并行。
///
/// 底部状态条见同目录 `remote_drawer_footer.dart`。
library;

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_elevation.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../widgets/common/min_touch_target.dart';
import '../models/remote_session_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';

/// 抽屉顶部控件统一视觉高度（36dp，触控区由 MinTouchTarget 补足至 48dp）。
const double kRemoteDrawerControlHeight = PartnerTheme.sizeIconContainerLG;

/// 抽屉四筛选平面分段条高度（32dp）。
const double kRemoteDrawerFilterHeight = PartnerTheme.sizeIconContainerSM;

/// 第二层合并行的左内缘（8dp）。
///
/// 取 8dp 而不是常规页边距 16dp，是为了让 16dp 工作区文件夹图标的中心落在抽屉
/// 左缘 16dp 处——会话行卡在列表内左起 8dp、左侧 16dp 槽道正中放状态点，圆心
/// 同样是 16dp。两处同一条竖线，视线上下对齐（契约 §8.17.2「左侧槽道」）。
const double kRemoteDrawerChromeLeftInset = AppSpacing.sm;

/// 底部状态条右侧连通方式胶囊的固定宽度（56dp）。
///
/// 宽度钉死是契约 §8.17.2「底部状态条」的硬要求：LAN / P2P / TURN / Relay /
/// 未连接 / 重连中 切换时胶囊宽度零变化，左侧电脑名与其余入口不会被挤得跳位。
const double kRemoteDrawerConnectivityCapsuleWidth = 56;

/// 底部状态条中图标型入口的固定占位（40dp，命中区由 MinTouchTarget 补到 48dp）。
const double kRemoteDrawerFooterIconActionWidth = 40;

/// 底部状态条「只留图标」与「图标 + 文字」的切换阈值（内容宽 360dp）。
///
/// 抽屉宽 = 屏宽 × 0.86：360dp 屏只有 309.6dp、412dp 屏 354.3dp，两者都低于
/// 阈值，此时三个入口（后台任务 / 主机管理 / 连接详情）只留图标并用 tooltip 与
/// Semantics 兜住可读性；绝不靠缩字号硬塞文字——缩到 9sp 的标签既读不清，又会
/// 让同一栏出现两种字号。平板等更宽的场景才展开文字。
const double kRemoteDrawerFooterLabelBreakpoint = 360;

/// 抽屉顶部胶囊与图标按钮共用的平面描边装饰。
ShapeDecoration buildRemoteDrawerControlDecoration(
  BuildContext context,
  PartnerTokenColors tokens, {
  BorderRadius? borderRadius,
  bool accent = false,
}) {
  return smoothDecoration(
    color: accent
        ? tokens.primaryTint1
        : AppElevation.floatingControlFill(context, tokens),
    borderRadius:
        borderRadius ?? BorderRadius.circular(context.shape.drawerIconPebble),
    borderColor: accent
        ? tokens.primary.withValues(alpha: 0.30)
        : (context.isDarkMode
              ? tokens.glassOverlayBorder
              : tokens.dividerLine),
    borderWidth: AppSpacing.dividerWidth,
  );
}

/// 第 1 层（保留给单测直接引用的历史品牌行）。
class RemoteDrawerBrandBar extends StatelessWidget {
  const RemoteDrawerBrandBar({
    super.key,
    required this.connected,
    required this.hostName,
    required this.onOpenHosts,
    required this.onNewSession,
    required this.onOpenSearch,
  });

  final bool connected;
  final String? hostName;
  final VoidCallback onOpenHosts;
  final VoidCallback onNewSession;
  final VoidCallback onOpenSearch;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String rawHost = (hostName ?? '').trim();
    final String host = rawHost.isEmpty ? '未选定电脑' : rawHost;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.md,
        AppSpacing.pageMargin,
        AppSpacing.xs,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Semantics(
              label: '$host ${connected ? '已连接' : '未连接'}',
              button: true,
              child: MinTouchTarget(
                tooltip: '切换电脑',
                centerAlign: false,
                child: DecoratedBox(
                  decoration: buildRemoteDrawerControlDecoration(
                    context,
                    tokens,
                  ),
                  child: Material(
                    type: MaterialType.transparency,
                    shape: SmoothRectangleBorder(
                      borderRadius: BorderRadius.circular(
                        context.shape.drawerIconPebble,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey<String>(
                        'remote.drawer.entry.hostPill',
                      ),
                      customBorder: SmoothRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          context.shape.drawerIconPebble,
                        ),
                      ),
                      onTap: onOpenHosts,
                      child: SizedBox(
                        height: kRemoteDrawerControlHeight,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.md,
                          ),
                          child: Row(
                            children: <Widget>[
                              Container(
                                width: AppSpacing.s1_5,
                                height: AppSpacing.s1_5,
                                decoration: BoxDecoration(
                                  color: connected
                                      ? tokens.primary
                                      : tokens.textTertiary,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: AppSpacing.s1_5),
                              Expanded(
                                child: Text(
                                  host,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.textTheme.bodySmall?.copyWith(
                                    color: tokens.textPrimary,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: AppSpacing.xs),
                              ExcludeSemantics(
                                child: Icon(
                                  AppIcons.chevronDown,
                                  size: AppIconSize.xxs,
                                  color: tokens.textTertiary,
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
          ),
          const SizedBox(width: AppSpacing.xs),
          // 左侧轻量搜索钮：只作视觉点区，命中区由 MinTouchTarget 撑到 48dp。
          RemoteDrawerTopIconButton(
            buttonKey: const ValueKey<String>('remote.drawer.entry.search'),
            icon: AppIcons.search,
            iconColor: tokens.textSecondary,
            tooltip: '搜索',
            onTap: onOpenSearch,
          ),
          const SizedBox(width: AppSpacing.xs),
          _RemoteDrawerNewSessionButton(onTap: onNewSession),
        ],
      ),
    );
  }
}

/// 品牌行右侧的强调色主钮「新会话」：图标 + 文案，主色实底，高度与胶囊同为
/// 36dp（与既有主按钮同一档，不做更高的 42dp，避免品牌行被顶高）。
class _RemoteDrawerNewSessionButton extends StatelessWidget {
  const _RemoteDrawerNewSessionButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color foreground = Theme.of(context).colorScheme.onPrimary;
    final SmoothRectangleBorder shape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.drawerIconPebble),
    );
    return Semantics(
      label: '新建电脑会话',
      button: true,
      child: MinTouchTarget(
        tooltip: '新建电脑会话',
        child: Material(
          key: const ValueKey<String>('remote.drawer.entry.newSession'),
          color: context.tokenColors.primary,
          shape: shape,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: shape,
            onTap: onTap,
            child: SizedBox(
              height: kRemoteDrawerControlHeight,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    ExcludeSemantics(
                      child: Icon(
                        AppIcons.add,
                        size: AppIconSize.xs,
                        color: foreground,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Text(
                      '新会话',
                      maxLines: 1,
                      softWrap: false,
                      style: context.textTheme.labelMedium?.copyWith(
                        color: foreground,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 抽屉顶部 36dp 方形图标按钮（触控区由 MinTouchTarget 补足至 48dp）。
class RemoteDrawerTopIconButton extends StatelessWidget {
  const RemoteDrawerTopIconButton({
    super.key,
    this.buttonKey,
    required this.icon,
    required this.iconColor,
    required this.tooltip,
    required this.onTap,
    this.borderRadius,
    this.accent = false,
  });

  final Key? buttonKey;
  final IconData icon;
  final Color iconColor;
  final String tooltip;
  final VoidCallback onTap;
  final BorderRadius? borderRadius;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final BorderRadius radius =
        borderRadius ?? BorderRadius.circular(context.shape.drawerIconPebble);
    final SmoothRectangleBorder shape = SmoothRectangleBorder(
      borderRadius: radius,
    );
    return Semantics(
      label: tooltip,
      button: true,
      child: MinTouchTarget(
        tooltip: tooltip,
        child: DecoratedBox(
          decoration: buildRemoteDrawerControlDecoration(
            context,
            tokens,
            borderRadius: radius,
            accent: accent,
          ),
          child: Material(
            key: buttonKey,
            type: MaterialType.transparency,
            shape: shape,
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              customBorder: shape,
              onTap: onTap,
              child: SizedBox(
                width: kRemoteDrawerControlHeight,
                height: kRemoteDrawerControlHeight,
                child: Center(
                  child: ExcludeSemantics(
                    child: Icon(icon, size: AppIconSize.sm, color: iconColor),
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

/// 第 2 层（合并为一行）：左侧无框轻文字「工作区」入口（16dp 文件夹图标 +
/// 8dp 间距 + 名称 + 展开箭头，点开既有竖向列表），右侧四筛选分段条（各带条数）
/// 与段末「更多筛选」轻量图标钮。
///
/// 契约 §8.17.2「顶部」：原「工作区选择 + 搜索 + 更多筛选」独立行与四筛选分段条
/// 合为一层，省 44dp。工作区与筛选一律不做横向滚动胶囊条。
class RemoteDrawerWorkspaceFilterRow extends StatelessWidget {
  const RemoteDrawerWorkspaceFilterRow({
    super.key,
    required this.currentWorkspace,
    required this.hasExtraFilter,
    required this.counts,
    required this.primaryIndex,
    required this.onOpenWorkspacePicker,
    required this.onOpenExtraFilters,
    required this.onSelectPrimary,
  });

  final RemoteWorkspacePreference currentWorkspace;
  final bool hasExtraFilter;
  final List<({String label, int index, int count})> counts;
  final int primaryIndex;
  final VoidCallback onOpenWorkspacePicker;
  final VoidCallback onOpenExtraFilters;
  final ValueChanged<int> onSelectPrimary;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        kRemoteDrawerChromeLeftInset,
        AppSpacing.xs,
        AppSpacing.pageMargin,
        AppSpacing.xs,
      ),
      child: Row(
        children: <Widget>[
          // 工作区入口与筛选条按 5:6 分宽：窄幅（309.6dp）下工作区名称自动省略，
          // 筛选条仍保住四个等宽段，两侧都不换行、不横滚。
          Flexible(flex: 5, child: _buildWorkspaceEntry(context, tokens)),
          const SizedBox(width: AppSpacing.xs),
          Expanded(flex: 6, child: _buildFilterTrack(context, tokens)),
          const SizedBox(width: AppSpacing.xs),
          RemoteDrawerTopIconButton(
            buttonKey: const ValueKey<String>(
              'remote.drawer.entry.moreFilters',
            ),
            icon: AppIcons.sliders,
            iconColor: hasExtraFilter
                ? tokens.primaryText
                : tokens.textSecondary,
            tooltip: '更多筛选',
            accent: hasExtraFilter,
            onTap: onOpenExtraFilters,
          ),
        ],
      ),
    );
  }

  /// 无框轻文字入口：16dp 图标中心落在抽屉左缘 16dp，与行内状态点圆心同线。
  Widget _buildWorkspaceEntry(
    BuildContext context,
    PartnerTokenColors tokens,
  ) {
    final BorderRadius radius = BorderRadius.circular(
      context.shape.drawerIconPebble,
    );
    return MinTouchTarget(
      tooltip: '选择工作区',
      centerAlign: false,
      child: Material(
        type: MaterialType.transparency,
        shape: SmoothRectangleBorder(borderRadius: radius),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey<String>('remote.drawer.workspace.entry'),
          customBorder: SmoothRectangleBorder(borderRadius: radius),
          onTap: onOpenWorkspacePicker,
          child: SizedBox(
            height: kRemoteDrawerControlHeight,
            child: Padding(
              padding: const EdgeInsets.only(right: AppSpacing.xs),
              child: Row(
                children: <Widget>[
                  ExcludeSemantics(
                    child: Icon(
                      AppIcons.folderTree,
                      size: AppIconSize.sm,
                      color: tokens.textSecondary,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Flexible(
                    child: Text(
                      '${currentWorkspace.displayTitle} ${currentWorkspace.sessionCount}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.textTheme.bodySmall?.copyWith(
                        color: tokens.textSecondary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  ExcludeSemantics(
                    child: Icon(
                      AppIcons.chevronDown,
                      size: AppIconSize.xxs,
                      color: tokens.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFilterTrack(BuildContext context, PartnerTokenColors tokens) {
    final bool isDark = context.isDarkMode;
    final BorderRadius trackRadius = BorderRadius.circular(
      context.shape.listItemRadius,
    );
    final BorderRadius segmentRadius = BorderRadius.circular(
      context.shape.radiusMd,
    );
    return Container(
      height: kRemoteDrawerFilterHeight,
      padding: const EdgeInsets.all(AppSpacing.half),
      decoration: smoothDecoration(
        color: isDark ? tokens.groupTabSurface : tokens.pillFilterBg,
        borderRadius: trackRadius,
        borderColor: isDark ? tokens.dividerSubtle : tokens.dividerLine,
        borderWidth: AppSpacing.dividerWidth,
      ),
      child: Row(
        children: <Widget>[
          for (final ({String label, int index, int count}) f
              in counts) ...<Widget>[
            if (f.index > 0) const SizedBox(width: AppSpacing.half),
            Expanded(
              child: _buildFilterSegment(
                context,
                tokens,
                f,
                segmentRadius: segmentRadius,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFilterSegment(
    BuildContext context,
    PartnerTokenColors tokens,
    ({String label, int index, int count}) f, {
    required BorderRadius segmentRadius,
  }) {
    final bool active = primaryIndex == f.index;
    final Color fg = active ? tokens.textPrimary : tokens.textSecondary;
    final Color countColor = active ? tokens.primaryText : tokens.textTertiary;
    return Semantics(
      label: '${f.label} ${f.count}',
      button: true,
      selected: active,
      inMutuallyExclusiveGroup: true,
      child: MinTouchTarget(
        tooltip: '${f.label}（${f.count}）',
        child: Material(
          key: ValueKey<String>('remote.drawer.filter.${f.index}'),
          color: active ? tokens.surfaceCard : SemanticColors.transparent,
          shape: SmoothRectangleBorder(
            borderRadius: segmentRadius,
            side: active
                ? BorderSide(
                    color: tokens.dividerLine,
                    width: AppSpacing.dividerWidth,
                  )
                : BorderSide.none,
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: SmoothRectangleBorder(borderRadius: segmentRadius),
            onTap: () => onSelectPrimary(f.index),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        f.label,
                        maxLines: 1,
                        softWrap: false,
                        style: context.textTheme.labelSmall?.copyWith(
                          color: fg,
                          fontWeight: active
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.half),
                      Text(
                        '${f.count}',
                        maxLines: 1,
                        softWrap: false,
                        style: PartnerTypography.monoNum(
                          countColor,
                          size: PartnerTypography.tiny,
                          weight: active ? FontWeight.w600 : FontWeight.w400,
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
    );
  }
}

