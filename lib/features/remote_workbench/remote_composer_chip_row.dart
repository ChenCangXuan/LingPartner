/// 远控输入区上方那一排胶囊（契约 08 §8.17.4「输入区上方零遮挡」）。
library;

import 'package:flutter/material.dart';

import '../../core/theme/app_spacing.dart';
import '../../widgets/common/micro_chip.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 输入胶囊上方的一排：预设 / 模型 / 待办，右端排队时补一枚轻签。
///
/// 为什么单独成文件：这一排的宽度预算比看上去复杂——预设胶囊是会话的锁定
/// 入口、不参与收缩；模型与待办必须能被压缩（省略号由 [MicroChip] 内部给，
/// 模型内容更长、同一份额下先吃省略号）；右端排队轻签固定贴右。写成独立
/// 组件后 `Row` 的 flex 结构只有一处，输入栏不再掺布局细节。
///
/// 右对齐靠外层 [Expanded] 吃掉全部余量实现，**不用 `Spacer`**：`Spacer` 与
/// 两枚 [Flexible] 同为 flex 1，会把余量按份均分，模型胶囊即使放得下也会被
/// 截掉一半。
class RemoteComposerChipRow extends StatelessWidget {
  const RemoteComposerChipRow({
    super.key,
    this.presetStrip,
    this.modelPill,
    this.todoPill,
    this.queuedLabel,
  });

  /// 预设胶囊（锁定入口，不参与收缩）。为 null 时不挂。
  final Widget? presetStrip;

  /// 模型胶囊（可收缩）。
  final Widget? modelPill;

  /// 待办胶囊（可收缩）。只在会话确实有待办时传入。
  final Widget? todoPill;

  /// 排队轻签文案；为 null 表示当前没有排队、不挂这一枚。
  final String? queuedLabel;

  @override
  Widget build(BuildContext context) {
    final Widget? presetStrip = this.presetStrip;
    final Widget? modelPill = this.modelPill;
    final Widget? todoPill = this.todoPill;
    final String? queuedLabel = this.queuedLabel;
    return Row(
      children: <Widget>[
        Expanded(
          child: Row(
            children: <Widget>[
              ?presetStrip,
              if (presetStrip != null && modelPill != null)
                const SizedBox(width: AppSpacing.sm),
              if (modelPill != null)
                Flexible(fit: FlexFit.loose, child: modelPill),
              if (todoPill != null) ...<Widget>[
                const SizedBox(width: AppSpacing.sm),
                Flexible(fit: FlexFit.loose, child: todoPill),
              ],
            ],
          ),
        ),
        if (queuedLabel != null) ...<Widget>[
          const SizedBox(width: AppSpacing.sm),
          MicroChip(
            label: queuedLabel,
            icon: AppIcons.listPlus,
            readOnly: true,
            semanticLabel: queuedLabel,
          ),
        ],
      ],
    );
  }
}
