/// 确认卡组件（契约 `06` §6.9 / 业务变更第一层；W1）。
///
/// ## 它渲染什么、不渲染什么
///
/// **渲染**：`ConfirmCardSummary` 的四问主视野（是什么 / 什么时候 / 在哪 /
/// 是否改动已有）、可折叠等宽技术详情、engine 步差额提示、确认/取消两个动作，
/// 以及确认后的回执态（`ResolveUi.cardLines`）。
///
/// **不渲染**：任务表单、payload 原文、绝对路径、异常正文。摘要由壳从冻结步骤
/// **确定性生成**（`ConfirmCardBuilder.build`），本组件只呈现那份摘要。
///
/// ## 状态口径
///
/// 本组件是**无状态编排**的呈现件：`card.phase` 由 `PartnerWriteFlow` 推进，
/// 点击只发回调。支持 [embedded] 模式在待处理中心等外层平面卡片内无双框直嵌。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../ui/partner_write_flow.dart';
import '../../ui/partner/partner_todo_preview.dart';
import 'app_button.dart';
import '../../writechain/confirm_card.dart';
import '../../writechain/resolve_ui.dart';
import 'app_overflow_menu.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 稳定自动化键（E2E / patrol 按名寻址；措辞与键一一对应，不得改）。
abstract final class ConfirmCardKeys {
  static const String root = 'confirmCard.root';
  static const String confirm = 'confirmCard.confirm';
  static const String cancel = 'confirmCard.cancel';
  static const String expand = 'confirmCard.expand';
}

/// 对话流与待处理中心共用的业务确认卡。
class ConfirmCardView extends StatefulWidget {
  const ConfirmCardView({
    super.key,
    required this.card,
    this.onConfirm,
    this.onCancel,
    this.embedded = false,
    this.edit,
  });

  final ConfirmCardState card;

  /// 只为本人待确认的新建清单提供。其它提案、提交中和回执态均忽略。
  final PartnerTodoEdit? edit;

  /// pending 态才会启用；为 null 时按钮渲染但禁用（只读投影）。
  final VoidCallback? onConfirm;
  final VoidCallback? onCancel;

  /// 为 true 时不重复绘制外层卡片框（供外层已有 `AppCard` 的待处理中心直嵌，避免框套框）。
  final bool embedded;

  @override
  State<ConfirmCardView> createState() => _ConfirmCardViewState();
}

class _ConfirmCardViewState extends State<ConfirmCardView> {
  bool _expanded = false;

  static String _kindLabel(String targetKind) => switch (targetKind) {
    'task' => '任务',
    'record' => '记录',
    'file' => '文件',
    'engine' => '执行步骤',
    _ => targetKind,
  };

  @override
  Widget build(BuildContext context) {
    final ConfirmCardSummary s = widget.card.summary;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final PartnerTokenColors tokens = context.tokenColors;
    final TextStyle labelStyle = TextStyle(
      fontSize: PartnerTypography.caption,
      color: tokens.textTertiary,
      fontWeight: FontWeight.w500,
    );
    final TextStyle valueStyle = TextStyle(
      fontSize: PartnerTypography.bodySmall,
      color: tokens.textPrimary,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );

    final List<({String k, String v})> rows = <({String k, String v})>[
      (k: '是什么', v: s.title),
      if (s.when != null) (k: '什么时候', v: s.when!),
      if (s.where != null) (k: '在哪', v: s.where!),
      if (s.touchesExisting != null) (k: '是否改动已有', v: s.touchesExisting!),
    ];

    final batch = widget.card.todoBatch;
    final awaiting = widget.card.phase == ConfirmCardPhase.pending;
    final submitting = widget.card.phase == ConfirmCardPhase.confirming;
    final Widget body = batch != null && (awaiting || submitting)
        ? PartnerTodoList(
            key: ValueKey(widget.card.planId),
            batch: batch,
            edit: awaiting ? widget.edit : null,
            expired: submitting,
            previewBuilder: (rows, controls) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '将新增 ${batch.items.length} 项',
                  style: PartnerTypography.cardTitle(tokens),
                ),
                Text(
                  controls.pausing
                    ? '我的待办 · 正在请求暂停…'
                    : !awaiting
                    ? '我的待办 · 正在记下…'
                    : controls.paused || widget.edit == null
                    ? '我的待办 · 请手动确认'
                    : '我的待办 · 尚未记下',
                  style: labelStyle,
                ),
                const SizedBox(height: AppSpacing.sm),
                rows,
                if (awaiting)
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: AppSpacing.xs,
                    children: [
                      AppButton(
                        key: const ValueKey<String>(ConfirmCardKeys.cancel),
                        size: AppButtonSize.small,
                        label: '取消',
                        variant: AppButtonVariant.neutralText,
                        onPressed: controls.guard(widget.onCancel),
                      ),
                      AppButton(
                        key: const ValueKey<String>(ConfirmCardKeys.confirm),
                        size: AppButtonSize.small,
                        label: '现在记下',
                        onPressed: controls.guard(widget.onConfirm),
                      ),
                    ],
                  ),
              ],
            ),
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              // ---- 头部：人文衬线标题 ----
              Text(
                '确认${_kindLabel(s.targetKind)}：${s.title}',
                style: PartnerTypography.cardTitle(
                  tokens,
                  size: PartnerTypography.titleMedium,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),

              // ---- 四问主视野：平面浅底块 + 0.5dp 细边，消除杂乱线框 ----
              DecoratedBox(
                decoration: smoothDecoration(
                  color: tokens.surfaceLowest,
                  radius: context.shape.listItemRadius,
                  borderColor: tokens.dividerSubtle,
                  borderWidth: AppSpacing.dividerWidth,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.s2_5,
                    vertical: AppSpacing.sm,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      for (int i = 0; i < rows.length; i++) ...<Widget>[
                        _row(labelStyle, valueStyle, rows[i].k, rows[i].v),
                        if (i < rows.length - 1)
                          Divider(
                            height: AppSpacing.sm,
                            thickness: AppSpacing.dividerWidth,
                            color: tokens.dividerSubtle,
                          ),
                      ],
                    ],
                  ),
                ),
              ),

              // ---- 差额提示（与 LightweightConfirmSummary 同措辞） ----
              if (s.differenceNotice != null) ...<Widget>[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  s.differenceNotice!,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    color: SemanticColors.warningOf(context),
                  ),
                ),
              ],

              // ---- 技术详情默认折叠：命令与路径用等宽、可选中块 ----
              if (widget.card.bodyText.isNotEmpty) ...<Widget>[
                const SizedBox(height: AppSpacing.xs),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    key: const ValueKey<String>(ConfirmCardKeys.expand),
                    onPressed: () => setState(() => _expanded = !_expanded),
                    child: Text(
                      _expanded ? '收起' : '展开',
                      style: const TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                      ),
                    ),
                  ),
                ),
                if (_expanded) ...<Widget>[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(AppSpacing.sm),
                    decoration: smoothDecoration(
                      color: tokens.fieldFill,
                      radius: context.shape.listItemRadius,
                      borderColor: tokens.dividerLine,
                      borderWidth: AppSpacing.dividerWidth,
                    ),
                    child: SelectableText(
                      widget.card.bodyText,
                      contextMenuBuilder: AppTextSelectionMenu.editable,
                      style: PartnerTypography.monoLabel(tokens.textSecondary)
                          .copyWith(fontSize: PartnerTypography.uiMono),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                ],
              ] else
                const SizedBox(height: AppSpacing.sm),

              _phaseArea(context, scheme, tokens),
            ],
          );

    if (widget.embedded) {
      return KeyedSubtree(
        key: const ValueKey<String>(ConfirmCardKeys.root),
        child: body,
      );
    }

    return Container(
      key: const ValueKey<String>(ConfirmCardKeys.root),
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: smoothDecoration(
        color: tokens.surfaceCard,
        radius: context.shape.card,
        borderColor: tokens.dividerLine,
        borderWidth: PartnerTheme.borderWidthThin,
      ),
      child: body,
    );
  }

  Widget _row(TextStyle label, TextStyle value, String k, String v) => Padding(
    padding: const EdgeInsets.symmetric(vertical: AppSpacing.half),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: AppSpacing.space16 + AppSpacing.xxl,
          child: Text(k, style: label),
        ),
        Expanded(child: Text(v, style: value)),
      ],
    ),
  );

  Widget _phaseArea(
    BuildContext context,
    ColorScheme scheme,
    PartnerTokenColors tokens,
  ) {
    final ConfirmCardState c = widget.card;
    final OutlinedBorder buttonShape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.button),
    );
    switch (c.phase) {
      case ConfirmCardPhase.pending:
        return Row(
          children: <Widget>[
            FilledButton(
              key: const ValueKey<String>(ConfirmCardKeys.confirm),
              style: FilledButton.styleFrom(shape: buttonShape),
              onPressed: widget.onConfirm,
              child: const Text('确认'),
            ),
            const SizedBox(width: AppSpacing.buttonGap),
            OutlinedButton(
              key: const ValueKey<String>(ConfirmCardKeys.cancel),
              style: OutlinedButton.styleFrom(
                shape: buttonShape,
                side: BorderSide(
                  color: tokens.dividerLine,
                  width: PartnerTheme.borderWidthThin,
                ),
              ),
              onPressed: widget.onCancel,
              child: const Text('取消'),
            ),
          ],
        );
      case ConfirmCardPhase.confirming:
        return Row(
          children: <Widget>[
            const SizedBox(
              width: AppIconSize.sm,
              height: AppIconSize.sm,
              child: CircularProgressIndicator(
                strokeWidth: PartnerTheme.borderWidthThick,
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Text(
              '正在执行…',
              style: TextStyle(
                fontSize: PartnerTypography.bodyMedium,
                color: tokens.textSecondary,
              ),
            ),
          ],
        );
      case ConfirmCardPhase.committed:
        return _receiptArea(
          tokens,
          headline: '已创建',
          lines: ResolveUi.cardLines(c.receipt),
          // `tertiary` 由 `partner_theme_data.dart` 映射为 success 语义色。
          tone: scheme.tertiary,
        );
      case ConfirmCardPhase.cancelled:
        return Text(
          '已取消',
          style: TextStyle(
            fontSize: PartnerTypography.bodyMedium,
            color: tokens.textSecondary,
          ),
        );
      case ConfirmCardPhase.failed:
        return _receiptArea(
          tokens,
          headline: '未完成',
          lines: ResolveUi.cardLines(c.receipt, failureCode: c.failureCode),
          tone: scheme.error,
        );
    }
  }

  Widget _receiptArea(
    PartnerTokenColors tokens, {
    required String headline,
    required List<String> lines,
    required Color tone,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Row(
        children: <Widget>[
          Icon(AppIcons.approval, size: AppIconSize.sm, color: tone),
          const SizedBox(width: AppSpacing.xs),
          Text(
            headline,
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              color: tone,
            ),
          ),
        ],
      ),
      for (final String line in lines)
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xs),
          child: Text(
            line,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ),
    ],
  );
}
