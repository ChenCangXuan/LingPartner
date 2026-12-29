/// 远控工作台的轻量单层导轨折叠行：工具调用与思考过程共用。
///
/// 依据：docs/spec/08-界面与在场.md §8.17 对话流（工具卡与思考过程收成单行）、
/// §8.17.8 图标按钮的 tooltip 与语义标签要求。
///
/// 视觉形态（平面无框导轨）：
/// - 折叠态为单行紧凑信息流（无厚重底色与外框），含状态微标、名称、浅灰单行摘要、
///   等宽耗时与轻量展开箭头；
/// - 展开态在下方紧贴左侧 1.5dp 细竖向导轨直接平铺内容，不层层套框；
/// - 展开与否由本组件持有（支持 PageStorage 恢复与外部受控模式）。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/min_touch_target.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 详情入口的紧凑视觉宽度（命中区由 [MinTouchTarget] 补足至 48dp）。
const double _kDetailIconVisualWidth = 28;

/// 工具调用与思考过程的轻量单层导轨折叠行。
class RemoteToolFoldCard extends StatefulWidget {
  const RemoteToolFoldCard({
    super.key,
    required this.title,
    this.icon = AppIcons.toolbox,
    this.iconColor,
    this.summary,
    this.statusLabel,
    this.statusColor,
    this.elapsed,
    this.onOpenDetail,
    this.onPreviewFile,
    this.previewTooltip = '预览文件',
    this.detailTooltip = '查看单步详情',
    this.detailSemanticsLabel = '查看单步详情',
    this.child,
    this.initiallyExpanded = false,
    this.storageKey,
    this.expanded,
    this.onExpandedChanged,
    this.quietStyle = false,
  });

  /// 折叠行高度：单行紧凑 30dp。
  static const double foldRowHeight = 30;

  /// 右侧进详情键的最小触控区边长，不小于 48dp。
  static const double detailTapSize = 48;

  /// 折叠行头部的定位键，供测试量高与点击展开。
  static const Key headerRowKey = ValueKey<String>('remote-tool-fold-header');

  /// 名称（工具名或「思考过程」）。
  final String title;

  /// 状态图标。
  final IconData icon;

  /// 状态图标颜色。
  final Color? iconColor;

  /// 单行摘要（参数摘要 / 结果首行），折叠态展示。
  final String? summary;

  /// 状态短句（如「执行中」「执行失败」）。
  final String? statusLabel;

  /// 状态短句颜色。
  final Color? statusColor;

  /// 耗时文本（等宽对齐数字）。
  final String? elapsed;

  /// 进单步详情的回调；为空时不渲染详情键。
  final VoidCallback? onOpenDetail;

  /// 工具涉及文件时的一键「预览」回调；为空时不渲染预览键。
  final VoidCallback? onPreviewFile;

  /// 预览按钮提示文案。
  final String previewTooltip;

  /// 详情按键的提示文案。
  final String detailTooltip;

  /// 详情按键的语义标签。
  final String detailSemanticsLabel;

  /// 展开区内容，由调用方传入，卡片不内嵌业务逻辑。
  final Widget? child;

  /// 初始是否展开。
  final bool initiallyExpanded;

  /// 可选持久化键：列表回收重挂时从 PageStorage 恢复用户手动展开态。
  final Object? storageKey;

  /// 受控展开态（非空时由外部状态托管）。
  final bool? expanded;

  /// 展开态变化回调。
  final ValueChanged<bool>? onExpandedChanged;

  /// 轻柔引文态（用于「思考过程」）：次级字色与静默排版，不加粗等宽。
  final bool quietStyle;

  @override
  State<RemoteToolFoldCard> createState() => _RemoteToolFoldCardState();
}

class _RemoteToolFoldCardState extends State<RemoteToolFoldCard> {
  /// 非受控时的本地展开态（配合 PageStorage 在列表回收后自动恢复）。
  bool _expanded = false;
  bool _restoredFromStorage = false;

  bool get _isExpanded => widget.expanded ?? _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.expanded ?? widget.initiallyExpanded;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_restoredFromStorage || widget.expanded != null) return;
    _restoredFromStorage = true;
    final Object? key = widget.storageKey;
    if (key == null) return;
    final Object? stored =
        PageStorage.maybeOf(context)?.readState(context, identifier: key);
    if (stored is bool) {
      _expanded = stored;
    }
  }

  void _toggle() {
    final bool next = !_isExpanded;
    if (widget.expanded == null) {
      setState(() => _expanded = next);
      final Object? key = widget.storageKey;
      if (key != null) {
        PageStorage.maybeOf(context)
            ?.writeState(context, next, identifier: key);
      }
    }
    widget.onExpandedChanged?.call(next);
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool showDetail = widget.onOpenDetail != null;
    final bool expanded = _isExpanded;
    // 展开后摘要不再展示，避免与展开区的结果正文重复。
    final String? summary =
        (expanded || widget.summary == null || widget.summary!.trim().isEmpty)
        ? null
        : widget.summary;
    final TextStyle titleStyle = widget.quietStyle
        ? TextStyle(
            fontSize: PartnerTypography.caption,
            fontWeight: FontWeight.w500,
            color: tokens.textSecondary,
          )
        : PartnerTypography.monoLabel(tokens.textPrimary).copyWith(
            fontSize: PartnerTypography.bodySmall,
            fontWeight: FontWeight.w600,
          );

    return Material(
      color: SemanticColors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(
            height: RemoteToolFoldCard.foldRowHeight,
            child: Row(
              children: <Widget>[
                Expanded(
                  child: InkWell(
                    onTap: _toggle,
                    customBorder: SmoothRectangleBorder(
                      borderRadius: BorderRadius.circular(
                        context.shape.radiusSm,
                      ),
                    ),
                    child: SizedBox(
                      height: RemoteToolFoldCard.foldRowHeight,
                      child: Row(
                        key: RemoteToolFoldCard.headerRowKey,
                        children: <Widget>[
                          ExcludeSemantics(
                            child: Icon(
                              widget.icon,
                              size: AppIconSize.xs,
                              color: widget.iconColor ?? tokens.textSecondary,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.s1_5),
                          Flexible(
                            flex: 4,
                            child: Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: titleStyle,
                            ),
                          ),
                          if (summary != null) ...<Widget>[
                            const SizedBox(width: AppSpacing.xs),
                            Flexible(
                              flex: 5,
                              child: Text(
                                summary,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: PartnerTypography.caption,
                                  color: tokens.textTertiary,
                                ),
                              ),
                            ),
                          ],
                          if (widget.statusLabel != null &&
                              widget.statusLabel!.isNotEmpty) ...<Widget>[
                            const SizedBox(width: AppSpacing.xs),
                            Text(
                              widget.statusLabel!,
                              style: TextStyle(
                                fontSize: PartnerTypography.label,
                                color:
                                    widget.statusColor ?? tokens.textTertiary,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                          if (widget.elapsed != null) ...<Widget>[
                            const SizedBox(width: AppSpacing.xs),
                            Text(
                              widget.elapsed!,
                              style: PartnerTypography.monoNum(
                                tokens.textTertiary,
                                size: PartnerTypography.label,
                                weight: FontWeight.w400,
                              ),
                            ),
                          ],
                          const SizedBox(width: AppSpacing.xs),
                          ExcludeSemantics(
                            child: Icon(
                              expanded
                                  ? AppIcons.chevronUp
                                  : AppIcons.chevronDown,
                              size: AppIconSize.xxs,
                              color: tokens.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (widget.onPreviewFile != null)
                  MinTouchTarget(
                    minWidth: RemoteToolFoldCard.detailTapSize,
                    minHeight: RemoteToolFoldCard.detailTapSize,
                    tooltip: widget.previewTooltip,
                    child: Semantics(
                      label: widget.previewTooltip,
                      button: true,
                      child: InkWell(
                        onTap: widget.onPreviewFile,
                        customBorder: SmoothRectangleBorder(
                          borderRadius: BorderRadius.circular(
                            context.shape.radiusSm,
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.xs,
                          ),
                          child: Center(
                            child: Text(
                              '预览',
                              style: TextStyle(
                                fontSize: PartnerTypography.label,
                                fontWeight: FontWeight.w600,
                                color: tokens.primaryText,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                if (showDetail)
                  SizedBox(
                    width: _kDetailIconVisualWidth,
                    height: RemoteToolFoldCard.foldRowHeight,
                    child: MinTouchTarget(
                      minWidth: RemoteToolFoldCard.detailTapSize,
                      minHeight: RemoteToolFoldCard.detailTapSize,
                      tooltip: widget.detailTooltip,
                      child: Semantics(
                        label: widget.detailSemanticsLabel,
                        button: true,
                        child: InkWell(
                          onTap: widget.onOpenDetail,
                          customBorder: SmoothRectangleBorder(
                            borderRadius: BorderRadius.circular(
                              context.shape.radiusSm,
                            ),
                          ),
                          child: Center(
                            child: ExcludeSemantics(
                              child: Icon(
                                AppIcons.listTree,
                                size: AppIconSize.xs,
                                color: tokens.textTertiary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (expanded && widget.child != null)
            Padding(
              padding: const EdgeInsets.only(
                left: AppSpacing.s1_5,
                top: AppSpacing.xs,
                bottom: AppSpacing.xs,
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    left: BorderSide(
                      color: tokens.dividerLine,
                      width: AppSpacing.quarter,
                    ),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.only(left: AppSpacing.md),
                  child: widget.child,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
