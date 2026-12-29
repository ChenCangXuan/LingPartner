import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import 'app_button.dart';
import 'app_tap_target.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../core/theme/partner_theme.dart';

/// 批量操作按钮数据模型。
class BatchActionItem {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool isDestructive;
  final bool isEnabled;

  const BatchActionItem({
    required this.icon,
    required this.label,
    required this.onTap,
    this.isDestructive = false,
    this.isEnabled = true,
  });
}

/// 底部固定批量操作栏。
///
/// 只显示操作按钮列表；选中数量由页面顶栏标题承担，避免同屏重复。
/// 按钮与常态（非长按状态）AppBar 按钮 **完全一致**：
/// - 同组件：[IconButton]，与 [AppBarFilterButton] / [AppOverflowMenu] 同款
/// - 同尺寸：iconSize = [AppIconSize.lg]，hit target = [PartnerTheme.sizeIconContainerSM] (32×32)
/// - 同 padding：EdgeInsets.zero
/// - 同 spacing：[AppSpacing.buttonGap] (8px) 按钮间，[AppSpacing.sm] (8px) 右边缘防贴边
/// 破坏性操作（[BatchActionItem.isDestructive] = true）前置一条竖向细分隔线，
/// 图标与其余动作同色：红色只留给确认弹窗的最终执行按钮。
/// 动作整体靠右（与顶栏右槽动作位同侧），破坏性项落在最右。
/// **位置约束**：本组件必须放在 body Column 底部，**不要**放进
/// Scaffold.bottomNavigationBar 槽，否则会覆盖底部导航栏。
/// 多选态底栏整体收起后，系统导航栏高度由 AppShell 的底栏槽让出，本栏不自己补安全区。
class BatchActionBar extends StatelessWidget {
  /// 当前选中的项目数量（本栏不再渲染，计数由页面顶栏标题呈现）。
  final int selectedCount;

  /// 操作按钮列表。
  final List<BatchActionItem> actions;

  /// 窄屏大字下允许换行，所有动作依然可见且能直接点。
  final bool wrapActions;

  /// 清单的等宽操作栏，图标和文字上下排列。
  final bool stackLabels;

  const BatchActionBar({
    super.key,
    required this.selectedCount,
    required this.actions,
    this.wrapActions = false,
    this.stackLabels = false,
  });

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    if (stackLabels) {
      return Material(
        color: tokens.surfaceCard,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: tokens.dividerLine,
                width: AppSpacing.dividerWidth,
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            child: Row(
              children: [
                for (final action in actions) ...[
                  if (action.isDestructive && action != actions.first)
                    SizedBox(
                      height: AppSpacing.xl,
                      child: VerticalDivider(
                        width: AppSpacing.hairline,
                        thickness: AppSpacing.dividerWidth,
                        color: tokens.dividerLine,
                      ),
                    ),
                  Expanded(child: _stackedAction(context, action)),
                ],
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      height: wrapActions ? null : AppTopBarGeometry.barHeight,
      decoration: BoxDecoration(
        // 面底 + 顶边 dividerLine（§3.7）：层级靠描边，不靠底色差。
        color: tokens.surfaceCard,
        border: Border(
          top: BorderSide(
            color: tokens.dividerLine,
            width: PartnerTheme.borderWidthThin,
          ),
        ),
      ),
      child: Padding(
        // 与 AppBar 同款：左右 8px 防贴边（容器提供边距，按钮内部 zero padding）
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        child: Align(
          alignment: Alignment.centerRight,
          child: wrapActions
              ? LayoutBuilder(
                  builder: (context, constraints) {
                    final scaledLabel =
                        MediaQuery.textScalerOf(context)
                            .scale(PartnerTheme.buttonFontSizeSM) *
                        3;
                    final actionWidth =
                        scaledLabel + AppIconSize.lg + AppSpacing.lg;
                    final compact =
                        constraints.maxWidth <
                        actions.length * actionWidth + AppSpacing.buttonGap * 3;
                    final cellWidth =
                        (constraints.maxWidth - AppSpacing.buttonGap) / 2;
                    Widget cell(BatchActionItem action) {
                      final button = _buildActionButton(context, action);
                      final item =
                          action.isDestructive && actions.first != action
                          ? Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: PartnerTheme.borderWidthThin,
                                  height: AppIconSize.lg,
                                  color: tokens.dividerLine,
                                ),
                                const SizedBox(width: AppSpacing.buttonGap),
                                Flexible(child: button),
                              ],
                            )
                          : button;
                      if (!compact) return item;
                      return SizedBox(
                        width: cellWidth,
                        child: Center(child: item),
                      );
                    }

                    return Wrap(
                      alignment: WrapAlignment.end,
                      spacing: AppSpacing.buttonGap,
                      children: [for (final action in actions) cell(action)],
                    );
                  },
                )
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  // 反向滚动：动作超宽时先露出右端（破坏性项在最右），不溢出。
                  reverse: true,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < actions.length; i++) ...[
                        if (i > 0) const SizedBox(width: AppSpacing.buttonGap),
                        if (i > 0 && actions[i].isDestructive) ...[
                          Container(
                            width: PartnerTheme.borderWidthThin,
                            height: AppIconSize.lg,
                            color: tokens.dividerLine,
                          ),
                          const SizedBox(width: AppSpacing.buttonGap),
                        ],
                        _buildActionButton(context, actions[i]),
                      ],
                    ],
                  ),
                ),
        ),
      ),
    );
  }

  /// 图标 + 文字标签的按钮：
  /// - iconSize = AppIconSize.lg (24px)
  /// - 文字标签常驻可见（不再只靠长按出 tooltip）
  /// - 图标与文字一律用中性文字色（红色只留给确认弹窗的最终执行按钮）
  ///
  /// 为什么必须带文字：四个动作里「完成 / 移到… / 分享 / 删除」的图标两两
  /// 相近（对勾与垃圾桶、日历与分享箭头），单看图标要猜；多选态下用户已经
  /// 选了一批任务，误触代价高，不能把动作名藏在长按里（契约 §8.12d.2）。
  Widget _stackedAction(BuildContext context, BatchActionItem action) {
    final ink = context.tokenColors;
    final primary = action == actions.first && !action.isDestructive;
    final color = !action.isEnabled
        ? ink.disabledWarmFg
        : primary ? ink.primaryText : ink.textPrimary;
    return AppTapTarget(
      key: ValueKey('batch_${action.label}'),
      onTap: action.isEnabled ? action.onTap : null,
      borderRadius: BorderRadius.circular(context.shape.radiusMd),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2_5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(action.icon, color: color, size: AppIconSize.lg),
            const SizedBox(height: AppSpacing.xs),
            Text(
              action.label,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: color,
                fontSize: PartnerTypography.caption,
                fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActionButton(BuildContext context, BatchActionItem action) {
    return AppButton(
      key: ValueKey('batch_${action.label}'),
      variant: AppButtonVariant.neutralText,
      size: AppButtonSize.small,
      icon: action.icon,
      label: action.label,
      onPressed: action.isEnabled ? action.onTap : null, // 禁用态
    );
  }
}
