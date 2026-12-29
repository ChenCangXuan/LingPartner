/// 远控工作台会话抽屉的常驻工作区文件夹列表视图：
/// 取消按天分桶，复刻电脑端常驻工作区文件夹 + 两级左缩进（外侧接续虚线槽 / 内侧父子实线槽）。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../remote_editorial_tokens.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_pill.dart';
import '../../../widgets/common/min_touch_target.dart';
import '../models/remote_session_models.dart';
import '../models/remote_session_summary.dart';
import 'remote_drawer_family_logic.dart';
import 'remote_drawer_session_rows.dart';
import 'remote_drawer_workspace_drag.dart';
import 'remote_handoff_arc_overlay.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 工作区文件夹标题行：左起 8dp + 16dp 文件夹图标（轴心 16dp）+ 8dp 间距（文字起点 32dp）。
class RemoteDrawerWorkspaceFolderHeader extends StatelessWidget {
  const RemoteDrawerWorkspaceFolderHeader({
    super.key,
    required this.workspaceId,
    required this.label,
    required this.count,
    required this.collapsed,
    required this.hasActive,
    required this.onTap,
  });

  final String workspaceId;
  final String label;
  final int count;
  final bool collapsed;
  final bool hasActive;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return MinTouchTarget(
      key: ValueKey<String>('remote.drawer.workspace.folder.$workspaceId'),
      tooltip: collapsed ? '展开工作区 $label' : '收起工作区 $label',
      // 行本身要接 480ms 长按拖拽：长按提示交给语义，不让 Tooltip 抢手势。
      tooltipTriggerMode: TooltipTriggerMode.manual,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: RemoteEditorialTokens(tokens).hairline,
                width: AppSpacing.dividerWidth,
              ),
            ),
          ),
          // 与下方会话行严格等高（契约 §8.17.2「行高」）：两类行共用同一行高令牌，
          // 展开（箭头朝下）与折叠（箭头朝右）只换图标，行高零变化。
          height: kRemoteDrawerRowHeightSingleLine,
          child: Padding(
            // 左右内边距保持原值（左 8dp / 右 12dp），只把纵向内边距交给行高令牌统一。
            padding: const EdgeInsets.only(
              left: AppSpacing.sm,
              right: AppSpacing.md,
            ),
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: kRemoteDrawerLeftChannelSlotWidth,
                  height: kRemoteDrawerLeftChannelSlotWidth,
                  child: Center(
                    child: ExcludeSemantics(
                      child: Icon(
                        AppIcons.folderTree,
                        size: AppIconSize.sm,
                        color: hasActive
                            ? tokens.primary
                            : tokens.textSecondary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: RemoteEditorialTokens(tokens).section(compact: true),
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Text(
                  '$count',
                  style: RemoteEditorialTokens(tokens).smallNumber(),
                ),
                const SizedBox(width: AppSpacing.xs),
                ExcludeSemantics(
                  child: Icon(
                    collapsed ? AppIcons.chevronRight : AppIcons.chevronDown,
                    size: AppIconSize.xxs,
                    color: tokens.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 常驻工作区文件夹列表体：含接续虚线叠层、父子二级缩进与默认前 5 条折叠。
class RemoteDrawerWorkspaceTreeView extends StatelessWidget {
  const RemoteDrawerWorkspaceTreeView({
    super.key,
    required this.buckets,
    required this.collapsedGroups,
    required this.expandedWorkspaces,
    required this.activeSessionId,
    required this.handoffChain,
    required this.handoffRowKeys,
    required this.listStackKey,
    required this.listScrollController,
    required this.breathingIds,
    required this.openListenable,
    required this.visibleFamiliesOf,
    required this.foldedFamiliesOf,
    required this.buildFamilyChildren,
    required this.buildFoldToggle,
    required this.anchorKeyFor,
    required this.onToggleGroup,
    required this.onSelectSession,
    required this.onOpenRowActions,
    this.overview = false,
    this.workspaceDrag,
  });

  /// 工作区总览态（长按拖拽进行中）：会话行全部不渲染，只剩工作区头。
  ///
  /// 为真时保留交接弧线的锚点实例、暂停量测（不 `removeWhere`、不挂 overlay），
  /// 退出时锚点还在，弧线不会重建闪帧。
  final bool overview;

  /// 视图侧拖拽接线（长按回调、头部 GlobalKey、当前会话）；为空表示不可拖。
  final RemoteDrawerWorkspaceDragBinding? workspaceDrag;

  final List<RemoteDrawerWorkspaceBucket> buckets;
  final Set<String> collapsedGroups;
  final Set<String> expandedWorkspaces;
  final String? activeSessionId;
  final List<String> handoffChain;
  final Map<String, GlobalKey> handoffRowKeys;
  final GlobalKey listStackKey;
  final ScrollController listScrollController;
  final Set<String> breathingIds;
  final ValueListenable<bool>? openListenable;
  final List<RemoteSessionFamilyGroup> Function(
    String key,
    List<RemoteSessionFamilyGroup> groups,
  )
  visibleFamiliesOf;
  final List<RemoteSessionFamilyGroup> Function(
    List<RemoteSessionFamilyGroup> groups,
  )
  foldedFamiliesOf;
  final List<Widget> Function(
    RemoteSessionFamilyGroup group, {
    required bool active,
    required Set<String> breathingIds,
  })
  buildFamilyChildren;
  final Widget Function(
    PartnerTokenColors tokens, {
    required String label,
    required int remaining,
    required bool expanded,
  })
  buildFoldToggle;
  final GlobalKey? Function(String sessionId, Set<String> chainSet)
  anchorKeyFor;
  final ValueChanged<String> onToggleGroup;
  final ValueChanged<RemoteSessionSummary> onSelectSession;
  final ValueChanged<RemoteSessionSummary> onOpenRowActions;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteDrawerWorkspaceDragBinding? drag = workspaceDrag;
    final Set<String> handoffChainSet = handoffChain.toSet();
    if (!overview) {
      handoffRowKeys.removeWhere(
        (String id, GlobalKey _) => !handoffChainSet.contains(id),
      );
    }
    final List<RemoteDrawerWorkspaceBucket?> slots = overview
        ? remoteDrawerWorkspaceSlots(
            buckets: buckets,
            draggableIds: drag?.draggableIds ?? const <String>{},
            draggedId: drag?.session?.draggedId,
            insertIndex: drag?.session?.insertIndex ?? 0,
          )
        : List<RemoteDrawerWorkspaceBucket?>.of(buckets);
    final Widget listView = ListView.builder(
      controller: listScrollController,
      // 总览态里列表不再响应手指：纵向识别器否则会跟拖拽抢同一次手势。
      physics: overview ? const NeverScrollableScrollPhysics() : null,
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      itemCount: slots.length,
      itemBuilder: (BuildContext context, int index) {
        final RemoteDrawerWorkspaceBucket? ws = slots[index];
        if (ws == null) {
          // 落点空槽：与工作区头同高，让出位置。
          return const SizedBox(height: kRemoteDrawerRowHeightSingleLine);
        }
        final String wsKey = 'ws:${ws.workspaceId}';
        final bool collapsed = collapsedGroups.contains(wsKey);
        final List<RemoteSessionFamilyGroup> foldedGroups =
            ws.families.isNotEmpty
            ? foldedFamiliesOf(ws.families)
            : const <RemoteSessionFamilyGroup>[];
        final int foldedRows = foldedGroups.fold<int>(
          0,
          (int sum, RemoteSessionFamilyGroup g) => sum + 1 + g.children.length,
        );
        final bool wsExpanded = expandedWorkspaces.contains(wsKey);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            KeyedSubtree(
              key: drag?.headerKeys[ws.workspaceId],
              child: RemoteDrawerWorkspaceDragHandle(
                enabled:
                    drag != null &&
                    drag.draggableIds.contains(ws.rawWorkspaceId),
                onStart: (Offset down, Offset now) =>
                    drag?.onStart(ws.rawWorkspaceId, down, now),
                onUpdate: (Offset global) => drag?.onUpdate(global),
                onEnd: () => drag?.onEnd(),
                onCancel: () => drag?.onCancel(),
                child: RemoteDrawerWorkspaceFolderHeader(
                  workspaceId: ws.workspaceId,
                  label: ws.label,
                  count: ws.totalCount,
                  collapsed: collapsed,
                  hasActive: ws.hasActive,
                  onTap: () => onToggleGroup(wsKey),
                ),
              ),
            ),
            if (!collapsed) ...<Widget>[
              if (ws.families.isNotEmpty) ...<Widget>[
                for (final RemoteSessionFamilyGroup group in visibleFamiliesOf(
                  wsKey,
                  ws.families,
                )) ...<Widget>[
                  RemoteDrawerSessionRow(
                    active: group.isActive,
                    session: group.parent,
                    selected: group.parent.sessionId == activeSessionId,
                    breathe: breathingIds.contains(group.parent.sessionId),
                    openListenable: openListenable,
                    anchorKey: anchorKeyFor(
                      group.parent.sessionId,
                      handoffChainSet,
                    ),
                    onTap: () => onSelectSession(group.parent),
                    onOpenActions: () => onOpenRowActions(group.parent),
                  ),
                  ...buildFamilyChildren(
                    group,
                    active: group.isActive,
                    breathingIds: breathingIds,
                  ),
                ],
                if (foldedGroups.isNotEmpty)
                  buildFoldToggle(
                    tokens,
                    label: wsKey,
                    remaining: foldedRows,
                    expanded: wsExpanded,
                  ),
              ] else ...<Widget>[
                for (final RemoteSessionSummary s in ws.flatRows)
                  RemoteDrawerSessionRow(
                    active: s.running || s.pendingRequests > 0,
                    session: s,
                    selected: s.sessionId == activeSessionId,
                    breathe: breathingIds.contains(s.sessionId),
                    openListenable: openListenable,
                    onTap: () => onSelectSession(s),
                    onOpenActions: () => onOpenRowActions(s),
                  ),
              ],
            ],
          ],
        );
      },
    );
    final RemoteDrawerWorkspaceDragSession? session = drag?.session;
    if (overview) {
      // 浮层另起一层压在交接弧线层之上：留在 ListView 里会被 Clip.hardEdge 裁掉。
      RemoteDrawerWorkspaceBucket? dragged;
      for (final RemoteDrawerWorkspaceBucket b in buckets) {
        if (b.rawWorkspaceId == session?.draggedId) dragged = b;
      }
      return Stack(
        key: listStackKey,
        clipBehavior: Clip.hardEdge,
        children: <Widget>[
          listView,
          if (session != null && dragged != null)
            RemoteDrawerWorkspaceDragOverlay(session: session, bucket: dragged),
        ],
      );
    }
    if (handoffChain.length < 2) return listView;
    final Color handoffColor = Color.alphaBlend(
      tokens.textPrimary.withValues(alpha: 0.22),
      tokens.drawerSurface,
    );
    return Stack(
      key: listStackKey,
      clipBehavior: Clip.hardEdge,
      children: <Widget>[
        listView,
        Positioned.fill(
          child: IgnorePointer(
            child: RemoteHandoffArcOverlay(
              key: const ValueKey<String>('remote.drawer.handoffArcs'),
              stackKey: listStackKey,
              scrollController: listScrollController,
              orderedChainIds: handoffChain,
              rowKeys: handoffRowKeys,
              color: handoffColor,
              openListenable: openListenable,
            ),
          ),
        ),
      ],
    );
  }
}

/// 列表尾部的截断提示包装：仅在增量结果超行预算被截断时显示。
class RemoteDrawerTruncationWrap extends StatelessWidget {
  const RemoteDrawerTruncationWrap({
    super.key,
    required this.info,
    required this.child,
  });

  final RemoteDrawerTruncation info;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!info.truncated || info.delivered <= 0) return child;
    final PartnerTokenColors tokens = context.tokenColors;
    final int? total = info.totalMatched;
    final String text = total == null
        ? '仅显示最近 ${info.delivered} 条'
        : '仅显示最近 ${info.delivered} 条，共 $total 条';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Expanded(child: child),
        Padding(
          key: const ValueKey<String>('remote.drawer.truncation.notice'),
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.xs,
            AppSpacing.pageMargin,
            AppSpacing.sm,
          ),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: PartnerTypography.sectionTitleOf(
              tokens,
              size: PartnerTypography.caption,
              color: tokens.textTertiary,
            ),
          ),
        ),
      ],
    );
  }
}

/// 抽屉空态视图：无会话或筛选为空时展示。
class RemoteDrawerEmptyView extends StatelessWidget {
  const RemoteDrawerEmptyView({
    super.key,
    required this.hasActiveFilter,
    required this.onClearFilters,
  });

  final bool hasActiveFilter;
  final VoidCallback onClearFilters;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.pageMargin),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            AppEmptyState(
              size: EmptyStateSize.section,
              icon: hasActiveFilter ? AppIcons.filterClear : AppIcons.messages,
              title: hasActiveFilter ? '没有符合筛选的会话' : '电脑上还没有会话',
            ),
            if (hasActiveFilter) ...<Widget>[
              const SizedBox(height: AppSpacing.sm),
              AppPill(
                key: const ValueKey<String>('remote.drawer.clear.filters'),
                label: '清除筛选',
                tone: AppPillTone.filterIdle,
                onTap: onClearFilters,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
