import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';

/// 全应用统一的「分组标题」组件。
///
/// 用户裁定（2026-10-29 第 2 轮，图6/7 红箭头）：「谁允许你用纯文字且用
/// 类似微软雅黑这种字做分组级别的标题的？设计令牌是这么允许的？」
///
/// 改造前同屏并存**三套分组标题规格**：
/// - 详情卡头：3×16 色条 + `titleSmall` 14/w600/0.6/onSurface
/// - 侧栏与面板标签：裸 `labelMedium`（12，且声明 mono → 中文 fallback
///   成系统黑体）
/// - 子任务标题：裸 `labelSmall` 12/w600/0.4/secondary，无色条
///
/// 三套东西在用户眼里是三种层级语言。本组件把「分组标题」收敛为**唯一**形态，
/// 用三层设计语言建立层级（而不是靠加粗/加大字号）：
/// 1. **竖色条**（2×12）：视觉锚点，告诉眼睛「这里是一条边界」
/// 2. **疏排**（letterSpacing 1.2）：标签感靠字间距，不靠字号
/// 3. **弱色档**（textTertiary）：分组标题退到内容之后
///
/// 语义：分组标题是**结构**，不是内容；它应该像书眉一样可读但不抢。
class AppSectionLabel extends StatelessWidget {
  final String text;

  /// 上下留白档位：[AppSectionLabelSpacing.section] 用于独立分组（侧栏），
  /// [AppSectionLabelSpacing.compact] 用于面板内连续分组（更多菜单）。
  final AppSectionLabelSpacing spacing;

  const AppSectionLabel(
    this.text, {
    super.key,
    this.spacing = AppSectionLabelSpacing.section,
  });

  @override
  Widget build(BuildContext context) {
    // 分组标题只有一档色：它退到内容之后，不参与状态表达（见类注释第 3 条）。
    final Color fg = context.tokenColors.textTertiary;
    final (top, bottom) = switch (spacing) {
      AppSectionLabelSpacing.section => (AppSpacing.lg, AppSpacing.sm),
      AppSectionLabelSpacing.compact => (AppSpacing.sm, AppSpacing.xs),
    };

    final label = Text(
      text,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(
        fontSize: PartnerTypography.uiSmall,
        fontWeight: FontWeight.w600,
        letterSpacing: 1.2,
        color: fg,
      ),
    );

    return Padding(
      padding: EdgeInsets.only(top: top, bottom: bottom),
      child: Row(
        children: [
          Container(
            width: 2,
            height: 12,
            decoration: BoxDecoration(
              color: fg,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          label,
        ],
      ),
    );
  }
}

enum AppSectionLabelSpacing { section, compact }

