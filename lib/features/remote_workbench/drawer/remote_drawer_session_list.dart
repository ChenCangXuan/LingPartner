/// 远控工作台会话抽屉的会话分区列表视图（加载/失败/空态、树形家庭组与扁平状态分组、交接链叠加层）。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/min_touch_target.dart';
import '../models/remote_session_models.dart';
import '../models/remote_session_summary.dart';
import 'remote_drawer_family_logic.dart';
import 'remote_drawer_session_rows.dart';
import 'remote_drawer_workspace_drag.dart';
import 'remote_drawer_workspace_list.dart';
import 'remote_handoff_arc_overlay.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 抽屉会话列表区：负责树形家庭组视图、单状态扁平视图以及加载/错误/空状态渲染。
class RemoteDrawerSessionList extends StatefulWidget {
  const RemoteDrawerSessionList({
    super.key,
    required this.loading,
    required this.loadError,
    required this.hasAnySessions,
    required this.isTreeMode,
    required this.hasActiveFilter,
    required this.activeSessionId,
    required this.activeSectionExpanded,
    required this.collapsedGroups,
    required this.workspacePreferences,
    required this.activeFamilyGroups,
    required this.idleFamilyBuckets,
    required this.handoffChain,
    required this.handoffRowKeys,
    required this.listStackKey,
    required this.listScrollController,
    required this.activeFlatEntries,
    required this.idleFlatBuckets,
    this.workspaceBuckets = const <RemoteDrawerWorkspaceBucket>[],
    this.overview = false,
    this.workspaceDrag,
    required this.openListenable,
    required this.onRetryLoad,
    required this.onClearFilters,
    required this.onToggleActiveSection,
    required this.onToggleGroup,
    required this.onSelectSession,
    required this.onOpenRowActions,
    this.truncation = RemoteDrawerTruncation.empty,
  });

  final bool loading;
  final String? loadError;
  final bool hasAnySessions;
  final bool isTreeMode;
  final bool hasActiveFilter;
  final String? activeSessionId;
  final bool activeSectionExpanded;
  final Set<String> collapsedGroups;
  final List<RemoteWorkspacePreference> workspacePreferences;
  final List<RemoteSessionFamilyGroup> activeFamilyGroups;
  final List<({String label, List<RemoteSessionFamilyGroup> groups})>
  idleFamilyBuckets;
  final List<String> handoffChain;
  final Map<String, GlobalKey> handoffRowKeys;
  final GlobalKey listStackKey;
  final ScrollController listScrollController;
  final List<RemoteSessionSummary> activeFlatEntries;
  final List<({String label, List<RemoteSessionSummary> rows})> idleFlatBuckets;
  final List<RemoteDrawerWorkspaceBucket> workspaceBuckets;

  /// 工作区总览态：会话行全部不渲染，只剩工作区头（长按拖拽期间）。
  ///
  /// 默认 false——直接构造本组件的既有用例（抽屉折叠水位、截断提示）不必传。
  final bool overview;

  /// 视图侧拖拽接线；为空表示本列表不接拖拽（直接构造的用例即如此）。
  final RemoteDrawerWorkspaceDragBinding? workspaceDrag;

  final ValueListenable<bool>? openListenable;
  final VoidCallback onRetryLoad;
  final VoidCallback onClearFilters;
  final VoidCallback onToggleActiveSection;
  final ValueChanged<String> onToggleGroup;
  final ValueChanged<RemoteSessionSummary> onSelectSession;
  final ValueChanged<RemoteSessionSummary> onOpenRowActions;

  /// 最近一次默认会话增量的截断摘要；截断为假时列表尾部不渲染任何提示。
  final RemoteDrawerTruncation truncation;

  @override
  State<RemoteDrawerSessionList> createState() =>
      _RemoteDrawerSessionListState();

  GlobalKey? _handoffAnchorKeyFor(String sessionId, Set<String> chainSet) {
    if (!chainSet.contains(sessionId)) return null;
    return handoffRowKeys.putIfAbsent(sessionId, GlobalKey.new);
  }
}

class _RemoteDrawerSessionListState extends State<RemoteDrawerSessionList> {
  /// 本地 UI 折叠状态：只记住哪些闲置时间桶被用户点开，不提升到会话层、不持久化。
  final Set<String> _expandedIdleBuckets = <String>{};

  /// 每个父会话的子会话展开水位（键为 parentSessionId），默认缺省即展示前 5 条。
  final Map<String, int> _expandedChildLimits = <String, int>{};

  /// 契约 §8.17.2「折叠与排序」：单个展开的工作区默认展示最近 5 条家族记录。
  static const int _defaultVisibleFamilyCount = 5;

  RemoteFamilyChildSlice _childSliceOf(RemoteSessionFamilyGroup group) {
    return sliceRemoteFamilyChildren(
      group.children,
      storedLimit: _expandedChildLimits[group.parent.sessionId],
      activeSessionId: widget.activeSessionId,
    );
  }

  void _expandChildren(String parentId, RemoteFamilyChildSlice slice) {
    setState(() {
      _expandedChildLimits[parentId] = nextRemoteFamilyChildLimit(
        effectiveLimit: slice.effectiveLimit,
        hiddenCount: slice.hiddenCount,
      );
    });
  }

  void _collapseChildren(String parentId) {
    if (!_expandedChildLimits.containsKey(parentId)) return;
    setState(() {
      _expandedChildLimits.remove(parentId);
    });
  }

  /// 渲染某个父会话下可见的子会话行与尾部的展开/收起控制行。
  List<Widget> _buildFamilyChildWidgets(
    RemoteSessionFamilyGroup group, {
    required bool active,
    required Set<String> breathingIds,
  }) {
    if (group.children.isEmpty) return const <Widget>[];
    final RemoteFamilyChildSlice slice = _childSliceOf(group);
    final String parentId = group.parent.sessionId;
    return <Widget>[
      for (int ci = 0; ci < slice.visible.length; ci += 1)
        RemoteDrawerSessionRow(
          active: active,
          session: slice.visible[ci],
          selected: slice.visible[ci].sessionId == widget.activeSessionId,
          breathe: breathingIds.contains(slice.visible[ci].sessionId),
          workspaceSubtitle: active
              ? remoteDrawerWorkspaceSubtitle(
                  slice.visible[ci],
                  widget.workspacePreferences,
                  now: widget.workspaceDrag?.rowTimeNow,
                )
              : '',
          openListenable: active ? widget.openListenable : null,
          isChild: true,
          isFirstChild: ci == 0,
          isLastChild: !slice.hasToggle && ci == slice.visible.length - 1,
          onTap: () => widget.onSelectSession(slice.visible[ci]),
          onOpenActions: () => widget.onOpenRowActions(slice.visible[ci]),
        ),
      if (slice.hasToggle)
        RemoteDrawerChildFoldToggle(
          parentSessionId: parentId,
          hiddenCount: slice.hiddenCount,
          canCollapse: slice.canCollapse,
          onExpand: () => _expandChildren(parentId, slice),
          onCollapse: () => _collapseChildren(parentId),
        ),
    ];
  }

  /// 默认视图下被折掉的家族组：第 6 个起；含运行中/待确认会话的组永不被折掉。
  List<RemoteSessionFamilyGroup> _foldedIdleGroups(
    List<RemoteSessionFamilyGroup> groups,
  ) {
    final List<RemoteSessionFamilyGroup> folded = <RemoteSessionFamilyGroup>[];
    for (int i = _defaultVisibleFamilyCount; i < groups.length; i += 1) {
      if (!groups[i].isActive) folded.add(groups[i]);
    }
    return folded;
  }

  /// 当前实际渲染的家族组；分区标题行的折叠（collapsedGroups）由调用方先行拦下。
  List<RemoteSessionFamilyGroup> _visibleIdleGroups(
    String label,
    List<RemoteSessionFamilyGroup> groups,
  ) {
    if (_expandedIdleBuckets.contains(label)) return groups;
    final List<RemoteSessionFamilyGroup> visible = <RemoteSessionFamilyGroup>[];
    for (int i = 0; i < groups.length; i += 1) {
      if (i < _defaultVisibleFamilyCount || groups[i].isActive) {
        visible.add(groups[i]);
      }
    }
    return visible;
  }

  /// 按实际展开状态给出屏幕上的展示顺序，呼吸名额只发给前 3 个运行中会话。
  Iterable<RemoteSessionSummary> _visibleOrderedRows() sync* {
    if (widget.workspaceBuckets.isNotEmpty) {
      for (final RemoteDrawerWorkspaceBucket ws in widget.workspaceBuckets) {
        final String key = 'ws:${ws.workspaceId}';
        if (widget.collapsedGroups.contains(key)) continue;
        if (ws.families.isNotEmpty) {
          for (final RemoteSessionFamilyGroup g
              in _visibleIdleGroups(key, ws.families)) {
            yield g.parent;
            yield* _childSliceOf(g).visible;
          }
        } else {
          yield* ws.flatRows;
        }
      }
      return;
    }
    if (widget.isTreeMode) {
      if (widget.activeFamilyGroups.isNotEmpty && widget.activeSectionExpanded) {
        for (final RemoteSessionFamilyGroup group in widget.activeFamilyGroups) {
          yield group.parent;
          yield* _childSliceOf(group).visible;
        }
      }
      for (final ({String label, List<RemoteSessionFamilyGroup> groups}) bucket
          in widget.idleFamilyBuckets) {
        if (widget.collapsedGroups.contains(bucket.label)) continue;
        for (final RemoteSessionFamilyGroup group
            in _visibleIdleGroups(bucket.label, bucket.groups)) {
          yield group.parent;
          yield* _childSliceOf(group).visible;
        }
      }
      return;
    }
    // 扁平模式是单状态筛选/搜索态的匹配行，不按家庭组原子分区；
    // 契约 §8.17.2「折叠与排序」只约束「单个展开的工作区」的家庭组展示，故此处保持现状。
    if (widget.activeFlatEntries.isNotEmpty && widget.activeSectionExpanded) {
      yield* widget.activeFlatEntries;
    }
    for (final ({String label, List<RemoteSessionSummary> rows}) bucket
        in widget.idleFlatBuckets) {
      if (widget.collapsedGroups.contains(bucket.label)) continue;
      yield* bucket.rows;
    }
  }

  /// 桶末尾的轻量折叠开关：默认「展开其余 N 个会话」，展开后「收起」。
  Widget _buildFoldToggle(
    PartnerTokenColors tokens, {
    required String label,
    required int remaining,
    required bool expanded,
  }) {
    final String text = expanded ? '收起' : '展开其余 $remaining 个会话';
    return Semantics(
      label: text,
      button: true,
      child: SizedBox(
        height: AppSpacing.dateFieldRowHeight,
        child: InkWell(
          key: ValueKey<String>('remote.drawer.idle.fold.$label'),
          onTap: () {
            setState(() {
              if (expanded) {
                _expandedIdleBuckets.remove(label);
              } else {
                _expandedIdleBuckets.add(label);
              }
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: ExcludeSemantics(
                child: Text(
                  text,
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
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Set<String> breathingIds = remoteDrawerBreathingSessionIds(
      _visibleOrderedRows(),
    );
    if (widget.loading && !widget.hasAnySessions) {
      return Padding(
        padding: const EdgeInsets.all(AppSpacing.pageMargin),
        child: Text(
          '正在读取电脑上的会话…',
          style: context.textTheme.bodySmall?.copyWith(
            color: tokens.textSecondary,
          ),
        ),
      );
    }
    if (widget.loadError != null && !widget.hasAnySessions) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.pageMargin),
          child: MinTouchTarget(
            tooltip: '重新加载会话列表',
            child: InkWell(
              onTap: widget.onRetryLoad,
              child: Text(
                widget.loadError!,
                textAlign: TextAlign.center,
                style: context.textTheme.bodySmall?.copyWith(
                  color: context.colorScheme.error,
                ),
              ),
            ),
          ),
        ),
      );
    }
    if (widget.workspaceBuckets.isNotEmpty) {
      return _withTruncationNotice(
        tokens,
        RemoteDrawerWorkspaceTreeView(
          buckets: widget.workspaceBuckets,
          collapsedGroups: widget.collapsedGroups,
          expandedWorkspaces: _expandedIdleBuckets,
          activeSessionId: widget.activeSessionId,
          handoffChain: widget.handoffChain,
          handoffRowKeys: widget.handoffRowKeys,
          listStackKey: widget.listStackKey,
          listScrollController: widget.listScrollController,
          breathingIds: breathingIds,
          openListenable: widget.openListenable,
          overview: widget.overview,
          workspaceDrag: widget.workspaceDrag,
          visibleFamiliesOf: _visibleIdleGroups,
          foldedFamiliesOf: _foldedIdleGroups,
          buildFamilyChildren: _buildFamilyChildWidgets,
          buildFoldToggle: _buildFoldToggle,
          anchorKeyFor: widget._handoffAnchorKeyFor,
          onToggleGroup: widget.onToggleGroup,
          onSelectSession: widget.onSelectSession,
          onOpenRowActions: widget.onOpenRowActions,
        ),
      );
    }
    if (widget.isTreeMode) {
      if (widget.activeFamilyGroups.isEmpty &&
          widget.idleFamilyBuckets.isEmpty) {
        return _buildEmptySessionList();
      }
      final Set<String> handoffChainSet = widget.handoffChain.toSet();
      widget.handoffRowKeys.removeWhere(
        (String id, GlobalKey _) => !handoffChainSet.contains(id),
      );
      final Widget listView = ListView.builder(
        controller: widget.listScrollController,
        padding: const EdgeInsets.only(bottom: AppSpacing.sm),
        itemCount:
            widget.idleFamilyBuckets.length +
            (widget.activeFamilyGroups.isEmpty ? 0 : 1),
        itemBuilder: (BuildContext context, int index) {
          if (widget.activeFamilyGroups.isNotEmpty && index == 0) {
            return _buildActiveFamilySection(
              tokens,
              widget.activeFamilyGroups,
              handoffChainSet: handoffChainSet,
              breathingIds: breathingIds,
            );
          }
          final ({String label, List<RemoteSessionFamilyGroup> groups}) bucket =
              widget.idleFamilyBuckets[
                  widget.activeFamilyGroups.isEmpty ? index : index - 1];
          final bool collapsed = widget.collapsedGroups.contains(bucket.label);
          final int totalCount = bucket.groups.fold<int>(
            0,
            (int sum, RemoteSessionFamilyGroup g) => sum + 1 + g.children.length,
          );
          final List<RemoteSessionFamilyGroup> foldedGroups =
              _foldedIdleGroups(bucket.groups);
          final int foldedRows = foldedGroups.fold<int>(
            0,
            (int sum, RemoteSessionFamilyGroup g) => sum + 1 + g.children.length,
          );
          final bool bucketExpanded =
              _expandedIdleBuckets.contains(bucket.label);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildGroupHeader(
                tokens,
                label: bucket.label,
                count: totalCount,
                collapsed: collapsed,
                onTap: () => widget.onToggleGroup(bucket.label),
              ),
              if (!collapsed) ...<Widget>[
                for (final RemoteSessionFamilyGroup group
                    in _visibleIdleGroups(bucket.label, bucket.groups)) ...<Widget>[
                  RemoteDrawerSessionRow(
                    session: group.parent,
                    selected: group.parent.sessionId == widget.activeSessionId,
                    showParentSource: group.parent.isDispatchedChild,
                    breathe: breathingIds.contains(group.parent.sessionId),
                    anchorKey: widget._handoffAnchorKeyFor(
                      group.parent.sessionId,
                      handoffChainSet,
                    ),
                    onTap: () => widget.onSelectSession(group.parent),
                    onOpenActions: () => widget.onOpenRowActions(group.parent),
                  ),
                  ..._buildFamilyChildWidgets(
                    group,
                    active: false,
                    breathingIds: breathingIds,
                  ),
                ],
                if (foldedGroups.isNotEmpty)
                  _buildFoldToggle(
                    tokens,
                    label: bucket.label,
                    remaining: foldedRows,
                    expanded: bucketExpanded,
                  ),
              ],
            ],
          );
        },
      );
      if (widget.handoffChain.length < 2) {
        return _withTruncationNotice(tokens, listView);
      }
      final Color handoffColor = Color.alphaBlend(
        tokens.textPrimary.withValues(alpha: 0.22),
        tokens.drawerSurface,
      );
      final Widget stack = Stack(
        key: widget.listStackKey,
        clipBehavior: Clip.hardEdge,
        children: <Widget>[
          listView,
          Positioned.fill(
            child: IgnorePointer(
              child: RemoteHandoffArcOverlay(
                key: const ValueKey<String>('remote.drawer.handoffArcs'),
                stackKey: widget.listStackKey,
                scrollController: widget.listScrollController,
                orderedChainIds: widget.handoffChain,
                rowKeys: widget.handoffRowKeys,
                color: handoffColor,
                openListenable: widget.openListenable,
              ),
            ),
          ),
        ],
      );
      return _withTruncationNotice(tokens, stack);
    }

    if (widget.idleFlatBuckets.isEmpty && widget.activeFlatEntries.isEmpty) {
      return _buildEmptySessionList();
    }
    final Widget flatList = ListView.builder(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      itemCount:
          widget.idleFlatBuckets.length +
          (widget.activeFlatEntries.isEmpty ? 0 : 1),
      itemBuilder: (BuildContext context, int index) {
        if (widget.activeFlatEntries.isNotEmpty && index == 0) {
          return _buildActiveFlatSection(
            tokens,
            widget.activeFlatEntries,
            breathingIds: breathingIds,
          );
        }
        final ({String label, List<RemoteSessionSummary> rows}) group =
            widget.idleFlatBuckets[
                widget.activeFlatEntries.isEmpty ? index : index - 1];
        final bool collapsed = widget.collapsedGroups.contains(group.label);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildGroupHeader(
              tokens,
              label: group.label,
              count: group.rows.length,
              collapsed: collapsed,
              onTap: () => widget.onToggleGroup(group.label),
            ),
            if (!collapsed)
              for (final RemoteSessionSummary s in group.rows)
                RemoteDrawerSessionRow(
                  session: s,
                  selected: s.sessionId == widget.activeSessionId,
                  showParentSource: s.isDispatchedChild,
                  breathe: breathingIds.contains(s.sessionId),
                  onTap: () => widget.onSelectSession(s),
                  onOpenActions: () => widget.onOpenRowActions(s),
                ),
          ],
        );
      },
    );
    return _withTruncationNotice(tokens, flatList);
  }

  Widget _buildGroupHeader(
    PartnerTokenColors tokens, {
    required String label,
    required int count,
    required bool collapsed,
    required VoidCallback onTap,
    Key? headerKey,
    String? tooltip,
  }) {
    return MinTouchTarget(
      key: headerKey,
      tooltip: tooltip ?? (collapsed ? '展开分组' : '收起分组'),
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          // 与工作区文件夹行、一级会话行严格等高：三者共用同一行高令牌（契约 §8.17.2「行高」）。
          height: kRemoteDrawerRowHeightSingleLine,
          child: Padding(
            // 与工作区文件夹行、一级会话行严格共轴：左起 8dp + 16dp 图标槽（中心 16dp）+ 8dp 间距（文字起点 32dp）。
            // 左右内边距保持原值，只把纵向内边距交给行高令牌统一。
            padding: const EdgeInsets.only(
              left: AppSpacing.sm,
              right: AppSpacing.pageMargin,
            ),
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: kRemoteDrawerLeftChannelSlotWidth,
                  height: kRemoteDrawerLeftChannelSlotWidth,
                  child: Center(
                    child: ExcludeSemantics(
                      child: Icon(
                        collapsed
                            ? AppIcons.chevronRight
                            : AppIcons.chevronDown,
                        size: AppIconSize.xxs,
                        color: tokens.textTertiary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  label,
                  style: PartnerTypography.sectionTitleOf(
                    tokens,
                    size: PartnerTypography.caption,
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Text(
                  '$count',
                  style: PartnerTypography.monoNum(
                    tokens.textTertiary,
                    size: PartnerTypography.label,
                    weight: FontWeight.w400,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _withTruncationNotice(PartnerTokenColors tokens, Widget list) =>
      RemoteDrawerTruncationWrap(info: widget.truncation, child: list);

  Widget _buildEmptySessionList() => RemoteDrawerEmptyView(
    hasActiveFilter: widget.hasActiveFilter,
    onClearFilters: widget.onClearFilters,
  );

  /// 树形模式进行中与待处理分区：按家庭组原子置顶、带计数、支持整组折叠。
  Widget _buildActiveFamilySection(
    PartnerTokenColors tokens,
    List<RemoteSessionFamilyGroup> groups, {
    Set<String> handoffChainSet = const <String>{},
    Set<String> breathingIds = const <String>{},
  }) {
    final bool collapsed = !widget.activeSectionExpanded;
    final int totalCount = groups.fold<int>(
      0,
      (int sum, RemoteSessionFamilyGroup g) => sum + 1 + g.children.length,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildGroupHeader(
          tokens,
          headerKey: const ValueKey<String>('remote.drawer.active.header'),
          tooltip: collapsed ? '展开进行中与待处理' : '收起进行中与待处理',
          label: '进行中与待处理',
          count: totalCount,
          collapsed: collapsed,
          onTap: widget.onToggleActiveSection,
        ),
        if (!collapsed)
          for (final RemoteSessionFamilyGroup group in groups) ...<Widget>[
            RemoteDrawerSessionRow(
              active: true,
              session: group.parent,
              selected: group.parent.sessionId == widget.activeSessionId,
              breathe: breathingIds.contains(group.parent.sessionId),
              workspaceSubtitle: remoteDrawerWorkspaceSubtitle(
                group.parent,
                widget.workspacePreferences,
                now: widget.workspaceDrag?.rowTimeNow,
              ),
              openListenable: widget.openListenable,
              showParentSource: group.parent.isDispatchedChild,
              anchorKey: widget._handoffAnchorKeyFor(
                group.parent.sessionId,
                handoffChainSet,
              ),
              onTap: () => widget.onSelectSession(group.parent),
              onOpenActions: () => widget.onOpenRowActions(group.parent),
            ),
            ..._buildFamilyChildWidgets(
              group,
              active: true,
              breathingIds: breathingIds,
            ),
          ],
      ],
    );
  }

  /// 扁平模式进行中与待处理分区：置顶常驻、带计数、可折叠。
  Widget _buildActiveFlatSection(
    PartnerTokenColors tokens,
    List<RemoteSessionSummary> entries, {
    Set<String> breathingIds = const <String>{},
  }) {
    final bool collapsed = !widget.activeSectionExpanded;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildGroupHeader(
          tokens,
          headerKey: const ValueKey<String>('remote.drawer.active.header'),
          tooltip: collapsed ? '展开进行中与待处理' : '收起进行中与待处理',
          label: '进行中与待处理',
          count: entries.length,
          collapsed: collapsed,
          onTap: widget.onToggleActiveSection,
        ),
        if (!collapsed)
          for (final RemoteSessionSummary s in entries)
            RemoteDrawerSessionRow(
              active: true,
              session: s,
              selected: s.sessionId == widget.activeSessionId,
              breathe: breathingIds.contains(s.sessionId),
              workspaceSubtitle: remoteDrawerWorkspaceSubtitle(
                s,
                widget.workspacePreferences,
                now: widget.workspaceDrag?.rowTimeNow,
              ),
              openListenable: widget.openListenable,
              showParentSource: s.isDispatchedChild,
              onTap: () => widget.onSelectSession(s),
              onOpenActions: () => widget.onOpenRowActions(s),
            ),
      ],
    );
  }
}
