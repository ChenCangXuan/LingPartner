/// 顶栏「切换会话」竖向选择器。
///
/// 用户口径（远控工作台返工）：会话不该在顶栏横向滑动着找，顶栏只显示当前会话，
/// 点一下弹出一个竖向列表去选，选中即切换。本文件就是那张竖向列表，由
/// `remote_workbench_page.dart::_openSessionPicker` 调起，并与抽屉共用同一套
/// 父子家庭组折叠排序模型（`buildRemoteSessionFamilies`）。
///
/// 契约依据：docs/spec/08-界面与在场.md §8.17.3（顶栏常驻两件：菜单键 + 标题药丸）。
/// 选择器顶部保留「新建会话」与「当前会话详情」两个入口，
/// 会话详情因此仍然可达（长按标题药丸在调试构建下仍开七态取证）。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../ui/partner/partner_active_session_panel.dart'
    show RadialBreathingDot;
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_empty_state.dart';
import 'remote_detail_widgets.dart';
import 'remote_sessions_drawer.dart'
    show
        RemoteDrawerChildFoldToggle,
        RemoteFamilyChildSlice,
        RemoteSessionBranchGuide,
        RemoteSessionFamilyGroup,
        buildRemoteSessionFamilies,
        formatRemoteSessionMark,
        formatRemoteSessionRowTime,
        kRemoteDrawerRowHeightSingleLine,
        nextRemoteFamilyChildLimit,
        sliceRemoteFamilyChildren;
import 'models/remote_session_summary.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 打开竖向会话选择器；选中一行即回调 [onSelect] 并关闭。
Future<void> showRemoteSessionPicker(
  BuildContext context, {
  required List<RemoteSessionSummary> sessions,
  required String? activeSessionId,
  required ValueChanged<String> onSelect,
  Set<String> subagentSessionIds = const <String>{},
  VoidCallback? onOpenDetail,
  VoidCallback? onNewSession,
}) async {
  await AppCenterDialog.showWithTitle<void>(
    context,
    title: '切换会话',
    subtitle: '点一下即切换',
    child: RemoteSessionPickerList(
      sessions: sessions,
      activeSessionId: activeSessionId,
      subagentSessionIds: subagentSessionIds,
      onSelect: (String sessionId) {
        Navigator.of(context).pop();
        onSelect(sessionId);
      },
      onOpenDetail: onOpenDetail == null
          ? null
          : () {
              Navigator.of(context).pop();
              onOpenDetail();
            },
      onNewSession: onNewSession == null
          ? null
          : () {
              Navigator.of(context).pop();
              onNewSession();
            },
    ),
  );
}

/// 竖向会话列表：顶部置顶「新建会话 / 当前会话详情」快捷入口，下方按父子家庭组
/// 成组展示、组内按时间倒序（子会话常规最多显示 5 条，支持展开更多与收起），
/// 选中项用主色淡底标记。
///
/// 单独成类是为了让组件测试可以直接挂它，不必走弹窗路由。
class RemoteSessionPickerList extends StatefulWidget {
  const RemoteSessionPickerList({
    super.key,
    required this.sessions,
    required this.activeSessionId,
    required this.onSelect,
    this.subagentSessionIds = const <String>{},
    this.onOpenDetail,
    this.onNewSession,
  });

  final List<RemoteSessionSummary> sessions;
  final String? activeSessionId;
  final ValueChanged<String> onSelect;
  final Set<String> subagentSessionIds;
  final VoidCallback? onOpenDetail;
  final VoidCallback? onNewSession;

  @override
  State<RemoteSessionPickerList> createState() =>
      _RemoteSessionPickerListState();
}

class _RemoteSessionPickerListState extends State<RemoteSessionPickerList> {
  final Map<String, int> _expandedChildLimits = <String, int>{};

  Widget _buildTopActions() {
    final bool hasNew = widget.onNewSession != null;
    final bool hasDetail = widget.onOpenDetail != null;
    if (!hasNew && !hasDetail) return const SizedBox.shrink();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: [
            if (hasNew)
              Expanded(
                flex: 5,
                child: Tooltip(
                  excludeFromSemantics: true,
                  message: '新建会话',
                  child: AppButton(
                    key: const ValueKey<String>('remote.picker.new'),
                    icon: AppIcons.editSquare,
                    label: '新建会话',
                    width: AppButtonWidth.fill,
                    variant: AppButtonVariant.secondary,
                    size: AppButtonSize.small,
                    onPressed: widget.onNewSession,
                  ),
                ),
              ),
            if (hasNew && hasDetail) const SizedBox(width: AppSpacing.xs),
            if (hasDetail)
              Expanded(
                flex: 6,
                child: Tooltip(
                  excludeFromSemantics: true,
                  message: '当前会话详情',
                  child: AppButton(
                    key: const ValueKey<String>('remote.picker.detail'),
                    icon: AppIcons.panelRight,
                    label: '当前会话详情',
                    width: AppButtonWidth.fill,
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: widget.onOpenDetail,
                  ),
                ),
              ),
          ],
        ),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: RemoteDivider(),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final List<RemoteSessionFamilyGroup> families = buildRemoteSessionFamilies(
      widget.sessions,
      subagentSessionIds: widget.subagentSessionIds,
    );
    if (families.isEmpty) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildTopActions(),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
            child: AppEmptyState(
              size: EmptyStateSize.section,
              icon: AppIcons.messages,
              title: '电脑上还没有会话',
              description: '在电脑端开一个会话，这里就会显示出来',
            ),
          ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildTopActions(),
        for (final RemoteSessionFamilyGroup group in families) ...<Widget>[
          _PickerSessionRow(
            summary: group.parent,
            selected: group.parent.sessionId == widget.activeSessionId,
            onTap: () => widget.onSelect(group.parent.sessionId),
          ),
          ..._buildFamilyChildren(group),
        ],
      ],
    );
  }

  List<Widget> _buildFamilyChildren(RemoteSessionFamilyGroup group) {
    if (group.children.isEmpty) return const <Widget>[];
    final String parentId = group.parent.sessionId;
    final RemoteFamilyChildSlice slice = sliceRemoteFamilyChildren(
      group.children,
      storedLimit: _expandedChildLimits[parentId],
      activeSessionId: widget.activeSessionId,
    );
    return <Widget>[
      for (int ci = 0; ci < slice.visible.length; ci += 1)
        _PickerSessionRow(
          summary: slice.visible[ci],
          selected: slice.visible[ci].sessionId == widget.activeSessionId,
          onTap: () => widget.onSelect(slice.visible[ci].sessionId),
          isChild: true,
          isFirstChild: ci == 0,
          isLastChild: !slice.hasToggle && ci == slice.visible.length - 1,
        ),
      if (slice.hasToggle)
        RemoteDrawerChildFoldToggle(
          parentSessionId: parentId,
          hiddenCount: slice.hiddenCount,
          canCollapse: slice.canCollapse,
          keyPrefix: 'remote.picker.children',
          leftIndent: AppSpacing.md,
          rightPadding: AppSpacing.none,
          contentLeftPadding: AppSpacing.sm,
          onExpand: () => setState(() {
            _expandedChildLimits[parentId] = nextRemoteFamilyChildLimit(
              effectiveLimit: slice.effectiveLimit,
              hiddenCount: slice.hiddenCount,
            );
          }),
          onCollapse: () => setState(() {
            _expandedChildLimits.remove(parentId);
          }),
        ),
    ];
  }
}

/// 单行会话项：状态点 + 标题 + 时间 + 单一状态标记（与抽屉行同一口径，无折叠三角）。
class _PickerSessionRow extends StatelessWidget {
  const _PickerSessionRow({
    required this.summary,
    required this.selected,
    required this.onTap,
    this.isChild = false,
    this.isFirstChild = false,
    this.isLastChild = false,
  });

  final RemoteSessionSummary summary;
  final bool selected;
  final VoidCallback onTap;
  final bool isChild;
  final bool isFirstChild;
  final bool isLastChild;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteSessionRowMark mark = summary.mark;
    // epoch 0 兜底行没有时间：空串时不渲染时间节点，也不留空白占位。
    final String timeText = formatRemoteSessionRowTime(summary.updatedAt);
    final Color markColor = switch (mark) {
      RemoteSessionRowMark.pending => tokens.primary,
      RemoteSessionRowMark.running => SemanticColors.successOf(context),
      RemoteSessionRowMark.unread => tokens.textTertiary,
      RemoteSessionRowMark.none => SemanticColors.transparent,
    };

    final Widget dotWidget = mark == RemoteSessionRowMark.running
        ? RadialBreathingDot(
            color: markColor,
            coreSize: AppSpacing.s1_5,
            haloSize: AppSpacing.lg,
          )
        : Container(
            width: AppSpacing.s1_5,
            height: AppSpacing.s1_5,
            decoration: BoxDecoration(
              color: mark == RemoteSessionRowMark.none
                  ? SemanticColors.transparent
                  : markColor,
              shape: BoxShape.circle,
            ),
          );

    final Widget content = RemotePickerSurface(
      key: ValueKey<String>('remote.picker.session.${summary.sessionId}'),
      selected: selected,
      onTap: onTap,
      child: SizedBox(
        height: kRemoteDrawerRowHeightSingleLine,
        child: Row(
          children: <Widget>[
            if (!isChild) ...<Widget>[
              SizedBox(
                width: AppSpacing.lg,
                height: AppSpacing.lg,
                child: Center(child: dotWidget),
              ),
              const SizedBox(width: AppSpacing.sm),
            ],
            if (summary.isPinned) ...<Widget>[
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
              child: Text(
                summary.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.textTheme.bodyMedium?.copyWith(
                  color: isChild && !selected
                      ? tokens.textSecondary
                      : tokens.textPrimary,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ),
            if (timeText.isNotEmpty) ...<Widget>[
              const SizedBox(width: AppSpacing.sm),
              Text(
                timeText,
                style: PartnerTypography.monoNum(
                  tokens.textTertiary,
                  size: PartnerTypography.label,
                  weight: FontWeight.w400,
                ),
              ),
            ],
            if (mark != RemoteSessionRowMark.none) ...<Widget>[
              const SizedBox(width: AppSpacing.xs),
              Text(
                formatRemoteSessionMark(mark),
                style: context.textTheme.labelSmall?.copyWith(
                  color: markColor,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );

    if (!isChild) return content;

    return Padding(
      padding: const EdgeInsets.only(left: AppSpacing.md),
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          RemoteSessionBranchGuide(
            color: tokens.textPrimary.withValues(alpha: 0.16),
            isFirst: isFirstChild,
            isLast: isLastChild,
            child: content,
          ),
          if (mark != RemoteSessionRowMark.none)
            Positioned(
              left: AppSpacing.xs - AppSpacing.lg / 2,
              top: (kRemoteDrawerRowHeightSingleLine - AppSpacing.lg) / 2,
              child: IgnorePointer(
                child: SizedBox(
                  width: AppSpacing.lg,
                  height: AppSpacing.lg,
                  child: Center(child: dotWidget),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
