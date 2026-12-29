import 'package:flutter/material.dart';

import 'package:dshpartner/features/task/domain/status_aggregation.dart';
import 'package:dshpartner/core/extensions/context_extension.dart';
import 'package:dshpartner/core/theme/semantic_colors.dart';
import 'package:dshpartner/core/theme/partner_colors.dart';

import 'task_completion_mark.dart';

/// 全 App 唯一状态签名（三态，D8 状态降维），色彩 + 图标 + 线型三重冗余，
/// 绝不只靠颜色（P1 契约）。blocked/waiting 是属性非状态，由 TaskAttrBadge 承载。
///
/// | 状态 | 签名 | 可点行为 |
/// |---|---|---|
/// | 待办 pending | 空心圆环 outline | → 完成 |
/// | 已完成 completed | 实心 success 圆 + 勾 | → 撤销回待办 |
///
/// **没有第三种状态**（2026-11-05 用户裁定）：任务只有完成和待办。
/// 「放弃」不是状态，是删除（软删 `deletedAt`，可撤销）。
/// 原先的 `dropped` 分支与 `DroppedPill` 一并删除——留着它们会让
/// 后来的人以为这个状态还存在、只是暂时没人用。
class TaskStatusBadge extends StatelessWidget {
  /// 三态入参（唯一构造，P2：旧五态构造已删）。
  final TaskProgressStatus progress;

  /// 尺寸档：行首 18（结构树）、卡片 20（任务卡）。
  final double size;

  /// 单击回调；null=不可点。
  final VoidCallback? onTap;

  /// 三态构造（D8）：progress 为唯一状态源。
  const TaskStatusBadge.progress({
    super.key,
    required TaskProgressStatus status,
    this.size = 18,
    this.onTap,
  }) : progress = status;

  /// 该状态是否默认可点（pending↔completed 双向直切）。
  static bool defaultInteractive(TaskProgressStatus s) =>
      s == TaskProgressStatus.pending || s == TaskProgressStatus.completed;

  /// 状态语义色（供行首状态点共用，不重复散落三元表达式）。
  static Color colorOf(BuildContext context, TaskProgressStatus s) {
    final theme = Theme.of(context);
    return switch (s) {
      TaskProgressStatus.completed => SemanticColors.statusSuccessOf(context),
      TaskProgressStatus.pending => theme.colorScheme.outlineVariant,
    };
  }

  /// 状态短标签（二态下**恒为 null**：没有需要额外标注的状态）。
  ///
  /// 保留这个方法是因为迁入的卡片仍在调用它；删掉要改五处调用点，
  /// 而「恒 null」是一个诚实的结果——没有状态需要额外胶囊。
  static String? pillLabelOf(TaskProgressStatus s) => null;

  @override
  Widget build(BuildContext context) {
    final color = colorOf(context, progress);
    final hit = onTap == null ? null : () => onTap!();
    final badge = SizedBox(
      width: size + 12,
      height: size + 12,
      child: Center(child: _glyph(context, color)),
    );
    if (hit == null) return badge;
    return Semantics(
      button: true,
      label: switch (progress) {
        TaskProgressStatus.completed => '标记为待办',
        TaskProgressStatus.pending => '标记完成',
      },
      child: InkWell(
        onTap: hit,
        borderRadius: BorderRadius.circular(context.shape.pill),
        child: badge,
      ),
    );
  }

  Widget _glyph(BuildContext context, Color color) => TaskCompletionMark(
    checked: progress == TaskProgressStatus.completed,
    size: size,
    fill: color,
    outline: context.tokenColors.textSecondary,
    foreground: context.colorScheme.surface,
  );
}

/// 状态签名对标题的视觉后果（删除线/降透明），供卡片与行共用一处口径。
class TaskStatusTextStyle {
  static TextDecoration? decorationOf(TaskProgressStatus s) =>
      s == TaskProgressStatus.completed ? TextDecoration.lineThrough : null;

  static double opacityOf(TaskProgressStatus s) => switch (s) {
    TaskProgressStatus.completed => 0.45,
    TaskProgressStatus.pending => 1.0,
  };

  static Color? colorOf(BuildContext context, TaskProgressStatus s) {
    return switch (s) {
      TaskProgressStatus.completed => PartnerColors.textSecondaryOf(context),
      TaskProgressStatus.pending => null,
    };
  }
}
