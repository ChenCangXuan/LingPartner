import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/folio_tokens.dart';
import '../../../../core/theme/partner_token_colors.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../worker/work_query.dart';
import 'cockpit_shared_widgets.dart';
import 'cockpit_work_controls.dart';
import 'cockpit_work_detail_page.dart';
import 'cockpit_work_search_page.dart';
import 'cockpit_work_sessions.dart';
import 'work_discussion_gateway.dart';

enum WorkAccess { available, offline, unavailable, failed }

/// Display only. Resolve the grant again on every page, including after a
/// return from background. Never keep an earlier title in widget state.
class CockpitWorkRows extends StatefulWidget {
  const CockpitWorkRows({
    super.key,
    required this.snapshot,
    this.access = WorkAccess.available,
    this.accessChanges,
    this.initialFilter = BoardFilter.current,
    this.showSearchAction = true,
    this.showSummary = true,
    this.hasOtherMissions = false,
    this.boardScope = WorkBoardScope.all,
    this.onBoardScopeChanged,
    this.onOpenSearch,
    this.source,
    this.staleCheck,
    this.onRefresh,
    this.onBindOwner,
    this.discussionGatewayBuilder,
    this.sessionLoader,
    this.resolveResult,
  });

  final WorkPageSnapshot snapshot;
  final WorkAccess access;
  final Listenable? accessChanges;
  final BoardFilter initialFilter;
  final bool showSearchAction;
  final bool showSummary;
  final bool hasOtherMissions;
  final WorkBoardScope boardScope;
  final ValueChanged<WorkBoardScope>? onBoardScopeChanged;
  final ValueChanged<WorkSearchTab>? onOpenSearch;
  final WorkPageSnapshot Function()? source;
  final bool Function()? staleCheck;
  final Future<void> Function()? onRefresh;
  final WorkOwnerBinder? onBindOwner;
  final WorkDiscussionGatewayBuilder? discussionGatewayBuilder;
  final WorkSessionLoader? sessionLoader;
  final WorkResultResolver? resolveResult;

  @override
  State<CockpitWorkRows> createState() => _CockpitWorkRowsState();
}

class _CockpitWorkRowsState extends State<CockpitWorkRows> {
  late WorkBoardScope _scope;
  int _expandedPages = 1;

  @override
  void initState() {
    super.initState();
    _scope = widget.boardScope;
  }

  @override
  void didUpdateWidget(CockpitWorkRows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.boardScope != widget.boardScope) {
      _scope = widget.boardScope;
      _expandedPages = 1;
    }
    if (oldWidget.initialFilter != widget.initialFilter &&
        widget.onBoardScopeChanged == null) {
      _scope = WorkBoardScope.all;
      _expandedPages = 1;
    }
  }

  @override
  Widget build(BuildContext context) {
    final changes = widget.accessChanges;
    if (changes == null) return _rows(context);
    return ListenableBuilder(
      listenable: changes,
      builder: (context, _) => _rows(context),
    );
  }

  Widget _rows(BuildContext context) {
    if (widget.access == WorkAccess.unavailable ||
        widget.snapshot.coverage == BoardCoverage.unavailable ||
        !widget.snapshot.authorized) {
      return const Text('查看权限已撤回，工作内容已清空');
    }
    final scoped = widget.snapshot.withBoardScope(_scope);
    final first = scoped.page();
    final pages = _pagesFor(scoped);
    final visibleRows = [for (final page in pages) ...page.items];
    final hasRows = visibleRows.isNotEmpty;
    final failed =
        widget.access == WorkAccess.failed ||
        widget.snapshot.coverage == BoardCoverage.failed;
    final showSummary =
        widget.showSummary && widget.initialFilter == BoardFilter.current;
    final showSearch = widget.showSearchAction && !showSummary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.access == WorkAccess.offline)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.sm),
            child: Text('当前离线，显示上次同步的工作 · ${_updatedAt(scoped.asOf)}'),
          ),
        if (failed)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.sm),
            child: Text(
              hasRows
                  ? '这次没有读到新变化，正在显示上次内容 · ${_updatedAt(scoped.asOf)}'
                  : '这次没有读到工作内容',
            ),
          ),
        if (showSummary && !(failed && !hasRows)) ...[
          CockpitWorkSummary(
            snapshot: widget.snapshot,
            scope: _scope,
            onScopeChanged: _setScope,
            onSearch: () => _openSearch(context, WorkSearchTab.current),
          ),
        ],
        if (showSearch)
          Align(
            alignment: Alignment.centerRight,
            child: AppButton(
              key: const ValueKey('cockpit_work_search'),
              label: '查找工作',
              variant: AppButtonVariant.ghost,
              size: AppButtonSize.small,
              onPressed: () => _openSearch(context, WorkSearchTab.current),
            ),
          ),
        if (failed && !hasRows)
          CockpitWorkFailure(onRetry: widget.onRefresh)
        else if (!hasRows)
          _emptyScope(context)
        else
          for (final (index, group) in _visibleGroups(visibleRows).indexed) ...[
            _WorkGroupHeader(
              group: group,
              count: visibleRows.where((row) => row.group == group).length,
              first: index == 0,
            ),
            for (final item in visibleRows.where((row) => row.group == group))
              CockpitWorkRow(
                key: ValueKey(item.key),
                item: item,
                onTap: () => _openDetail(context, item),
              ),
            const SizedBox(height: AppSpacing.sm),
          ],
        if (hasRows &&
            first.after != null &&
            pages.isNotEmpty &&
            pages.last.after != null &&
            !failed)
          AppButton(
            label: '查看更多工作',
            variant: AppButtonVariant.ghost,
            onPressed: () => setState(() => _expandedPages++),
          ),
      ],
    );
  }

  Widget _emptyScope(BuildContext context) {
    final message = switch (_scope) {
      WorkBoardScope.decisions => '现在没有等我决定的工作',
      WorkBoardScope.risk => '现在没有独立风险',
      WorkBoardScope.all => '当前没有未完工作',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!widget.hasOtherMissions || _scope != WorkBoardScope.all) ...[
          Text(
            message,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: context.tokenColors.textSecondary),
          ),
          const SizedBox(height: AppSpacing.xs),
        ],
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          children: [
            if (_scope != WorkBoardScope.all)
              AppButton(
                key: const ValueKey('cockpit_work_filter_empty_all'),
                label: '查看全部未完',
                variant: AppButtonVariant.ghost,
                size: AppButtonSize.small,
                onPressed: () => _setScope(WorkBoardScope.all),
              ),
            if (widget.showSummary || widget.showSearchAction)
              AppButton(
                key: const ValueKey('cockpit_work_search_empty'),
                label: '查找工作',
                variant: AppButtonVariant.ghost,
                size: AppButtonSize.small,
                onPressed: () => _openSearch(context, WorkSearchTab.current),
              ),
            if (_scope == WorkBoardScope.all) ...[
              AppButton(
                key: const ValueKey('cockpit_work_recent_empty'),
                label: '最近交付',
                variant: AppButtonVariant.ghost,
                size: AppButtonSize.small,
                onPressed: () => _openSearch(context, WorkSearchTab.recent),
              ),
              AppButton(
                key: const ValueKey('cockpit_work_history_empty'),
                label: '历史',
                variant: AppButtonVariant.ghost,
                size: AppButtonSize.small,
                onPressed: () => _openSearch(context, WorkSearchTab.history),
              ),
            ],
          ],
        ),
      ],
    );
  }

  void _setScope(WorkBoardScope scope) {
    if (_scope == scope) return;
    final callback = widget.onBoardScopeChanged;
    if (callback != null) {
      callback(scope);
    } else {
      setState(() {
        _scope = scope;
        _expandedPages = 1;
      });
    }
  }

  List<BoardPage> _pagesFor(WorkPageSnapshot snapshot) {
    final pages = <BoardPage>[];
    BoardCursor? cursor;
    while (pages.length < _expandedPages) {
      final page = snapshot.page(after: cursor);
      pages.add(page);
      cursor = page.after;
      if (cursor == null) break;
    }
    return pages;
  }

  List<WorkGroup> _visibleGroups(List<BoardItem> rows) => [
    for (final group in WorkGroup.values)
      if (rows.any((row) => row.group == group)) group,
  ];

  String _updatedAt(DateTime raw) {
    final time = raw.toLocal();
    final hour = time.hour.toString().padLeft(2, '0');
    final minute = time.minute.toString().padLeft(2, '0');
    return '更新于 ${time.month}月${time.day}日 $hour:$minute';
  }

  void _openSearch(BuildContext context, WorkSearchTab tab) {
    final callback = widget.onOpenSearch;
    if (callback != null) {
      callback(tab);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CockpitWorkSearchPage(
          initialSnapshot: widget.snapshot,
          initialTab: tab,
          source: widget.source,
          accessChanges: widget.accessChanges,
          staleCheck: widget.staleCheck,
          onRefresh: widget.onRefresh,
          onBindOwner: widget.onBindOwner,
          resolveResult: widget.resolveResult,
          sessionLoader: widget.sessionLoader,
          discussionGatewayBuilder: widget.discussionGatewayBuilder,
        ),
      ),
    );
  }

  void _openDetail(BuildContext context, BoardItem item) {
    final current = widget.source?.call() ?? widget.snapshot;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CockpitWorkDetailPage(
          snapshot: current,
          workKey: item.key,
          source: widget.source,
          accessChanges: widget.accessChanges,
          staleCheck: widget.staleCheck,
          onRefresh: widget.onRefresh,
          onBindOwner: widget.onBindOwner,
          resolveResult: widget.resolveResult,
          sessionLoader: widget.sessionLoader,
          discussionGatewayBuilder: widget.discussionGatewayBuilder,
        ),
      ),
    );
  }
}

class _WorkGroupHeader extends StatelessWidget {
  const _WorkGroupHeader({
    required this.group,
    required this.count,
    required this.first,
  });

  final WorkGroup group;
  final int count;
  final bool first;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final (title, color) = switch (group) {
      WorkGroup.decisions => ('等我决定', tokens.primaryText),
      WorkGroup.risk => ('有风险', tokens.statusError),
      WorkGroup.active => ('进行中', tokens.statusInfo),
      WorkGroup.waiting => ('在等待', tokens.textSecondary),
      WorkGroup.history => ('最近交付与历史', tokens.textSecondary),
    };
    return Padding(
      padding: EdgeInsets.only(
        top: first ? 0 : AppSpacing.lg,
        bottom: AppSpacing.sm,
      ),
      child: CockpitSectionHeader(title: title, count: count, tone: color),
    );
  }
}

class CockpitWorkRow extends StatelessWidget {
  const CockpitWorkRow({super.key, required this.item, required this.onTap});

  final BoardItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final (details, tone) = _details(ink);
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(context.shape.button),
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                width: AppSpacing.dividerWidth,
                color: ink.dividerLine,
              ),
            ),
          ),
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      style: PartnerTypography.cardTitle(
                        ink,
                        size: PartnerTypography.titleMedium,
                      ),
                    ),
                    if (item.workspace != null) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        item.workspace!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: FolioTokens.caption(ink),
                      ),
                    ],
                    if (details.isNotEmpty) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Wrap(
                        spacing: AppSpacing.md,
                        runSpacing: AppSpacing.xs,
                        children: [
                          for (final (index, text) in details.indexed)
                            Text(
                              text,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(
                                    color: index == 0
                                        ? tone
                                        : ink.textSecondary,
                                    fontWeight: index == 0
                                        ? FontWeight.w500
                                        : FontWeight.w400,
                                  ),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              if (item.rev > 1) ...[
                const SizedBox(width: AppSpacing.sm),
                Text(
                  '第 ${item.rev} 版',
                  textAlign: TextAlign.end,
                  style: PartnerTypography.monoNum(
                    ink.textSecondary,
                    size: PartnerTypography.caption,
                  ),
                ),
              ],
              const SizedBox(width: AppSpacing.sm),
              Icon(
                AppIcons.chevronRight,
                size: PartnerTypography.titleMedium,
                color: ink.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  (List<String>, Color) _details(PartnerTokenColors ink) {
    final details = <String>[];
    var tone = ink.textSecondary;
    void add(String text, [Color? accent]) {
      if (details.isEmpty && accent != null) tone = accent;
      if (!details.contains(text)) details.add(text);
    }

    if (item.cancelled) {
      add('已取消');
    } else if (item.group == WorkGroup.history) {
      add('已完成', ink.statusSuccess);
    } else {
      // 只给首条状态着色。待答和风险排在缺件前，静音不掩盖问题。
      if (item.questions > 0) {
        add('待我决定', ink.primaryText);
        add('${item.questions} 个问题待回复');
      }
      if (item.overdue) add('已超过期限', ink.statusError);
      if (item.blocked) add('当前有阻塞', ink.statusError);
      if (item.missingOwner) add('还没有负责人', ink.statusError);
      if (item.pendingOperations > 0) {
        add('${item.pendingOperations} 项操作待核对', ink.statusError);
      }
      if (item.rejectedLabel != null) {
        add('${item.rejectedLabel}未通过核对', ink.statusError);
      } else if (item.rejected > 0) {
        add('${item.rejected} 项材料未通过核对', ink.statusError);
      }
      if (item.stopped) add('已暂停推进');
      if (item.missingLabel != null) {
        add('还缺${item.missingLabel}', ink.statusWarning);
      } else if (item.missing > 0) {
        add('还缺 ${item.missing} 项材料', ink.statusWarning);
      }
      if (item.checking > 0) {
        add('${item.checking} 项材料待核实', ink.statusInfo);
      }
      if (details.isEmpty) {
        if (item.group == WorkGroup.waiting) {
          add('等待下一步');
        } else {
          add('进行中', ink.statusInfo);
        }
        if (item.requiredParts > 0) add('材料已核实');
      }
    }
    if (item.muted) add('已静音');
    return (details, tone);
  }
}
