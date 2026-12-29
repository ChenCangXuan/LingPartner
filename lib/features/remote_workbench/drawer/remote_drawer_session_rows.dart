/// 远控工作台会话抽屉的唯一会话行实现（活跃行与常规行合并）、行尾更多按钮与运行态呼吸点。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../remote_editorial_tokens.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../ui/partner/partner_active_session_panel.dart'
    show RadialBreathingDot;
import '../../../widgets/common/min_touch_target.dart';
import '../models/remote_session_summary.dart';
import 'remote_drawer_family_logic.dart';
import 'remote_handoff_arc_overlay.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 行尾唯一「三个点」操作入口：收敛重命名/置顶与「更多」二级菜单，零多余平铺图标。
class RemoteDrawerRowMoreButton extends StatelessWidget {
  const RemoteDrawerRowMoreButton({
    super.key,
    required this.sessionId,
    required this.onTap,
  });

  final String sessionId;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Semantics(
      label: '更多操作',
      button: true,
      child: MinTouchTarget(
        tooltip: '更多操作',
        child: GestureDetector(
          key: ValueKey<String>('remote.drawer.row.more.$sessionId'),
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: AppSpacing.lg,
            height: AppSpacing.lg,
            child: Center(
              child: ExcludeSemantics(
                child: Icon(
                  AppIcons.more,
                  size: AppIconSize.sm,
                  color: tokens.textTertiary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Only the drawer which accepted the directory may qualify its marks as
/// retained. All row shapes (family, child and filtered) share this one scope.
class RemoteDrawerRetainedRead extends InheritedWidget {
  const RemoteDrawerRetainedRead({
    super.key,
    required this.retainingLastRead,
    required super.child,
  });

  final bool retainingLastRead;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<RemoteDrawerRetainedRead>()
          ?.retainingLastRead ??
      false;

  @override
  bool updateShouldNotify(RemoteDrawerRetainedRead oldWidget) =>
      retainingLastRead != oldWidget.retainingLastRead;
}

/// 抽屉会话行：维持原行高（44dp），长按整行打开操作面板。
///
/// - 左侧 16dp 槽道正中放 6dp 状态点（运行态采用外圈径向渐变柔光脉冲），圆心落在距抽屉左缘 16dp；
/// - 标题起跑线落在 32dp，与工作区名称、分组抬头严格压在同一条左侧竖线上；
/// - 整行始终是唯一的 InkWell 热区（轻点切换、长按弹底部操作面板）。
class RemoteDrawerSessionRow extends StatelessWidget {
  const RemoteDrawerSessionRow({
    super.key,
    required this.session,
    required this.selected,
    required this.onTap,
    required this.onOpenActions,
    this.active = false,
    this.workspaceSubtitle = '',
    this.openListenable,
    this.breathe = false,
    this.isChild = false,
    this.isFirstChild = false,
    this.isLastChild = false,
    this.showParentSource = false,
    this.anchorKey,
  });

  final RemoteSessionSummary session;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onOpenActions;

  /// 是否位于「进行中与待处理」分区（保留 key 区分，行高与外观与常规行一致严格单行）。
  final bool active;
  final String workspaceSubtitle;

  /// 抽屉真正打开时才允许呼吸，避免外壳提前挂载导致无限排帧。
  final ValueListenable<bool>? openListenable;

  /// 同屏呼吸名额（最多 3 处），由会话列表按展示顺序分配。
  final bool breathe;

  final bool isChild;
  final bool isFirstChild;
  final bool isLastChild;
  final bool showParentSource;
  final GlobalKey? anchorKey;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteSessionRowMark mark = session.mark;
    const double rowHeight = kRemoteDrawerRowHeightSingleLine;
    final String rowKey = active
        ? 'remote.drawer.active.${session.sessionId}'
        : 'remote.drawer.session.${session.sessionId}';
    // epoch 0 兜底行没有时间：空串时不渲染时间节点，也不留空白占位。
    final String timeText = formatRemoteSessionRowTime(session.updatedAt);
    final String? retainedMark = RemoteDrawerRetainedRead.of(context)
        ? switch (mark) {
            RemoteSessionRowMark.running => '运行中',
            RemoteSessionRowMark.pending => '待处理',
            _ => null,
          }
        : null;
    final bool retained = retainedMark != null;

    // 左侧槽道：16dp Slot 正中放 6dp 状态点，圆心落在距行卡左内缘 8dp 处（总偏移 16dp）；
    // 运行态使用与在运浮卡同源的径向渐变柔光呼吸点（全量运行态均呼吸）。
    final Widget statusDot = retained
        ? _RetainedSessionDot(sessionId: session.sessionId, mark: mark)
        : mark == RemoteSessionRowMark.running
        ? Semantics(
            label: '运行中',
            child: RadialBreathingDot(
              key: ValueKey<String>(
                'remote.drawer.statusDot.${session.sessionId}',
              ),
              color: SemanticColors.successOf(context),
              coreSize: kRemoteDrawerStatusDotDiameter,
              haloSize: kRemoteDrawerLeftChannelSlotWidth,
              activeListenable: openListenable,
            ),
          )
        : _RemoteDrawerStatusDot(sessionId: session.sessionId, mark: mark);

    final Widget statusSlot = SizedBox(
      width: kRemoteDrawerLeftChannelSlotWidth,
      height: kRemoteDrawerLeftChannelSlotWidth,
      child: Center(child: statusDot),
    );

    final SmoothRectangleBorder rowShape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
    );
    final ink = RemoteEditorialTokens(tokens);
    final Widget title = Text(
      session.title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: context.textTheme.bodyMedium?.copyWith(
        fontSize: isChild
            ? PartnerTypography.bodySmall
            : PartnerTypography.bodyMedium,
        color: isChild && !selected && mark == RemoteSessionRowMark.none
            ? tokens.textSecondary
            : tokens.textPrimary,
        fontWeight: selected
            ? FontWeight.w700
            : mark == RemoteSessionRowMark.unread ||
                  mark == RemoteSessionRowMark.pending
            ? FontWeight.w600
            : FontWeight.w400,
      ),
    );
    final Widget rowCard = Semantics(
      selected: selected,
      label: retained
          ? <String>[
              session.title,
              '上次读取：$retainedMark',
              if (timeText.isNotEmpty) timeText,
              if (session.isPinned) '已置顶',
            ].join('，')
          : (session.isPinned ? '已置顶' : null),
      button: true,
      // The visual note and marker are not separate spoken controls. Keep the
      // row's existing two guarded actions on the same focusable semantics.
      excludeSemantics: retained,
      onTap: retained ? onTap : null,
      onLongPress: retained ? onOpenActions : null,
      child: Material(
        color: selected ? ink.selectedWash : SemanticColors.transparent,
        shape: rowShape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey<String>(rowKey),
          customBorder: rowShape,
          onTap: onTap,
          onLongPress: onOpenActions,
          child: SizedBox(
            height: rowHeight,
            child: Padding(
              padding: EdgeInsets.only(
                left: isChild ? AppSpacing.sm : AppSpacing.none,
                right: selected ? AppSpacing.xs : AppSpacing.md,
              ),
              child: Row(
                children: <Widget>[
                  if (!isChild) ...<Widget>[
                    statusSlot,
                    const SizedBox(width: AppSpacing.sm),
                  ],
                  if (session.isPinned) ...<Widget>[
                    ExcludeSemantics(
                      child: Icon(
                        AppIcons.pin,
                        size: AppIconSize.xs,
                        color: tokens.textTertiary,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                  ],
                  Expanded(
                    child: retained
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              title,
                              const SizedBox(height: AppSpacing.half),
                              Text(
                                '上次读取 · $retainedMark',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: context.textTheme.bodySmall?.copyWith(
                                  fontSize: PartnerTypography.caption,
                                  fontWeight: FontWeight.w400,
                                  color: tokens.textSecondary,
                                ),
                              ),
                            ],
                          )
                        : title,
                  ),
                  if (timeText.isNotEmpty) ...<Widget>[
                    const SizedBox(width: AppSpacing.sm),
                    Text(
                      timeText,
                      style: selected
                          ? ink.smallNumber().copyWith(
                              color: tokens.textPrimary,
                            )
                          : ink.smallNumber(),
                    ),
                  ],
                  if (selected) ...[
                    const SizedBox(width: AppSpacing.xs),
                    ExcludeSemantics(
                      child: Icon(
                        AppIcons.check,
                        size: AppIconSize.xxs,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );

    final Widget positionedRow = !isChild
        ? Padding(
            key: anchorKey,
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            child: rowCard,
          )
        : Padding(
            padding: const EdgeInsets.only(
              left: kRemoteDrawerChildIndent,
              right: AppSpacing.sm,
            ),
            child: Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                RemoteSessionBranchGuide(
                  color: tokens.textPrimary.withValues(alpha: 0.16),
                  isFirst: isFirstChild,
                  isLast: isLastChild,
                  child: rowCard,
                ),
                if (mark != RemoteSessionRowMark.none)
                  Positioned(
                    left: AppSpacing.xs - kRemoteDrawerLeftChannelSlotWidth / 2,
                    top: (rowHeight - kRemoteDrawerLeftChannelSlotWidth) / 2,
                    child: IgnorePointer(child: statusSlot),
                  ),
              ],
            ),
          );

    return KeyedSubtree(
      key: ValueKey<String>('remote.drawer.row.footprint.${session.sessionId}'),
      child: positionedRow,
    );
  }
}

/// 父会话子列表尾部的「展开其余 N 个子会话 / 收起」轻量控制行。
///
/// 挂在最后一条可见子会话下方，共用 [RemoteSessionBranchGuide] 竖直导轨，
/// 按钮文案左缘对齐子会话标题，触控高度统一使用 [AppSpacing.dateFieldRowHeight]。
class RemoteDrawerChildFoldToggle extends StatelessWidget {
  const RemoteDrawerChildFoldToggle({
    super.key,
    required this.parentSessionId,
    required this.hiddenCount,
    required this.canCollapse,
    required this.onExpand,
    required this.onCollapse,
    this.keyPrefix = 'remote.drawer.children',
    this.leftIndent = kRemoteDrawerChildIndent,
    this.rightPadding = AppSpacing.sm,
    this.contentLeftPadding = AppSpacing.sm,
  });

  final String parentSessionId;
  final int hiddenCount;
  final bool canCollapse;
  final VoidCallback onExpand;
  final VoidCallback onCollapse;
  final String keyPrefix;
  final double leftIndent;
  final double rightPadding;
  final double contentLeftPadding;

  Widget _buildActionButton(
    BuildContext context,
    PartnerTokenColors tokens, {
    required String keySuffix,
    required String label,
    required VoidCallback onTap,
    required bool fillRow,
  }) {
    final SmoothRectangleBorder shape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
    );
    final Widget button = Semantics(
      label: label,
      button: true,
      child: SizedBox(
        height: AppSpacing.dateFieldRowHeight,
        child: InkWell(
          key: ValueKey<String>('$keyPrefix.$keySuffix.$parentSessionId'),
          customBorder: shape,
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: fillRow ? AppSpacing.none : AppSpacing.xs,
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: ExcludeSemantics(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PartnerTypography.sectionTitleOf(
                    tokens,
                    size: PartnerTypography.caption,
                    color: tokens.textSecondary,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return fillRow ? Expanded(child: button) : button;
  }

  @override
  Widget build(BuildContext context) {
    if (hiddenCount <= 0 && !canCollapse) return const SizedBox.shrink();
    final PartnerTokenColors tokens = context.tokenColors;
    final bool showBoth = hiddenCount > 0 && canCollapse;
    final String expandLabel = '展开其余 $hiddenCount 个子会话';
    return Padding(
      padding: EdgeInsets.only(left: leftIndent, right: rightPadding),
      child: RemoteSessionBranchGuide(
        color: tokens.textPrimary.withValues(alpha: 0.16),
        isFirst: false,
        isLast: true,
        child: Padding(
          padding: EdgeInsets.only(
            left: contentLeftPadding,
            right: AppSpacing.sm,
          ),
          child: Row(
            children: <Widget>[
              if (hiddenCount > 0)
                showBoth
                    ? Flexible(
                        child: _buildActionButton(
                          context,
                          tokens,
                          keySuffix: 'expand',
                          label: expandLabel,
                          onTap: onExpand,
                          fillRow: false,
                        ),
                      )
                    : _buildActionButton(
                        context,
                        tokens,
                        keySuffix: 'expand',
                        label: expandLabel,
                        onTap: onExpand,
                        fillRow: true,
                      ),
              if (showBoth) const SizedBox(width: AppSpacing.md),
              if (canCollapse)
                _buildActionButton(
                  context,
                  tokens,
                  keySuffix: 'collapse',
                  label: '收起',
                  onTap: onCollapse,
                  fillRow: !showBoth,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 已保留的历史状态只画静止空心标记；语义由整行给出。
class _RetainedSessionDot extends StatelessWidget {
  const _RetainedSessionDot({required this.sessionId, required this.mark});

  final String sessionId;
  final RemoteSessionRowMark mark;

  @override
  Widget build(BuildContext context) {
    final bool pending = mark == RemoteSessionRowMark.pending;
    final BorderSide outline = BorderSide(
      color: pending
          ? context.tokenColors.primary
          : SemanticColors.successOf(context),
      width: kRemoteDrawerStatusHollowStroke,
    );
    return Container(
      key: ValueKey<String>('remote.drawer.statusDot.$sessionId'),
      width: kRemoteDrawerStatusDotDiameter,
      height: kRemoteDrawerStatusDotDiameter,
      decoration: ShapeDecoration(
        shape: pending
            ? StarBorder.polygon(sides: 4, side: outline)
            : CircleBorder(side: outline),
      ),
    );
  }
}

/// 左侧槽道状态点：一行的单一状态标记（契约 §8.17.2「状态点」）。
///
/// 绘制层级：底层竖线与虚线由 RemoteSessionBranchGuide / RemoteHandoffArcOverlay 承担，
/// 中层呼吸由 [_BreathingActiveMark] 承担，本组件只画顶层核心点。
///
/// 出错（语义红实心）：RemoteSessionSummary 当前没有 error 字段，不自造数据，
/// 分支留空待数据层补错误信号；交接旧节点（中性空心）由交接叠加层的空心节点表达，
/// 行内不重复绘制。
class _RemoteDrawerStatusDot extends StatelessWidget {
  const _RemoteDrawerStatusDot({required this.sessionId, required this.mark});

  final String sessionId;
  final RemoteSessionRowMark mark;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final ({Color color, bool hollow, String label}) style = switch (mark) {
      RemoteSessionRowMark.pending => (
        color: tokens.primary,
        hollow: false,
        label: '待处理',
      ),
      RemoteSessionRowMark.running => (
        color: SemanticColors.successOf(context),
        hollow: false,
        label: '运行中',
      ),
      RemoteSessionRowMark.unread => (
        color: tokens.textTertiary,
        hollow: false,
        label: '未读',
      ),
      RemoteSessionRowMark.none => (
        color: SemanticColors.transparent,
        hollow: false,
        label: '',
      ),
    };
    final Widget dot = Container(
      key: ValueKey<String>('remote.drawer.statusDot.$sessionId'),
      width: kRemoteDrawerStatusDotDiameter,
      height: kRemoteDrawerStatusDotDiameter,
      decoration: BoxDecoration(
        color: style.hollow ? SemanticColors.transparent : style.color,
        shape: mark == RemoteSessionRowMark.pending
            ? BoxShape.rectangle
            : BoxShape.circle,
        border: style.hollow
            ? Border.all(
                color: style.color,
                width: kRemoteDrawerStatusHollowStroke,
              )
            : null,
      ),
    );
    if (style.label.isEmpty) return ExcludeSemantics(child: dot);
    return Semantics(
      label: style.label,
      child: switch (mark) {
        // 读取状态不能只靠颜色。待处理是菱形；未读为原点加粗标题；运行有外环。
        RemoteSessionRowMark.pending => ClipPath(
          clipper: const ShapeBorderClipper(
            shape: StarBorder.polygon(sides: 4),
          ),
          child: dot,
        ),
        _ => dot,
      },
    );
  }
}

/// 抽屉底部操作菜单通用行。
class RemoteDrawerActionRow extends StatelessWidget {
  const RemoteDrawerActionRow({
    super.key,
    this.rowKey,
    required this.icon,
    required this.label,
    required this.onTap,
    this.trailing,
    this.danger = false,
  });

  final Key? rowKey;
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final IconData? trailing;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color fgColor = danger
        ? context.colorScheme.error
        : tokens.textPrimary;
    final Color iconColor = danger
        ? context.colorScheme.error
        : tokens.textSecondary;
    return MinTouchTarget(
      tooltip: label,
      centerAlign: false,
      child: InkWell(
        key: rowKey,
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.listItemRadius),
        ),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.pageMargin,
            vertical: AppSpacing.md,
          ),
          child: Row(
            children: <Widget>[
              ExcludeSemantics(
                child: Icon(icon, size: AppIconSize.md, color: iconColor),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Text(
                  label,
                  style: context.textTheme.bodyMedium?.copyWith(color: fgColor),
                ),
              ),
              if (trailing != null)
                ExcludeSemantics(
                  child: Icon(
                    trailing,
                    size: AppIconSize.sm,
                    color: tokens.textTertiary,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
