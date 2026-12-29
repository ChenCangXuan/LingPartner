import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../app/runtime/app_runtime_container.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/work/work_types.dart';
import '../../../../remote/partner_link/partner_link_registry_factory.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_top_bar.dart';
import '../../../../worker/work_query.dart';
import '../../../leads/data/partner_lead_registry.dart';
import '../../../leads/domain/lead_models.dart';
import '../../../leads/presentation/lead_owner_section.dart';
import '../../../leads/presentation/lead_dialogue_page.dart';
import 'cockpit_work_state.dart';
import '../../../../core/theme/app_icons.dart';
import 'cockpit_work_owner_action.dart';
import 'cockpit_work_discussion_entry.dart';
import 'cockpit_work_sessions.dart';
import 'work_discussion_gateway.dart';
import 'work_requirements_review_entry.dart';

export 'cockpit_work_owner_action.dart' show WorkOwnerBinder;

part 'cockpit_work_detail_widgets.dart';

/// Work detail from the same authorized query as the cockpit.
///
/// Opening a row does not approve a delivery, mute a work or write a receipt.
/// Only safe labels and evidence states cross into this page.
class CockpitWorkDetailPage extends StatefulWidget {
  const CockpitWorkDetailPage({
    super.key,
    required this.snapshot,
    required this.workKey,
    this.source,
    this.accessChanges,
    this.staleCheck,
    this.onRefresh,
    this.leadRegistry,
    this.leadScope,
    this.onBindOwner,
    this.discussionGatewayBuilder,
    this.sessionLoader,
    this.resolveResult,
  });

  final WorkPageSnapshot snapshot;
  final WorkKey workKey;
  final WorkPageSnapshot Function()? source;
  final Listenable? accessChanges;
  final bool Function()? staleCheck;
  final Future<void> Function()? onRefresh;
  final LeadRegistry? leadRegistry;
  final LeadScope? leadScope;
  final WorkOwnerBinder? onBindOwner;
  final WorkDiscussionGatewayBuilder? discussionGatewayBuilder;
  final WorkSessionLoader? sessionLoader;

  /// Return a callback only for an original resolved to this exact revision.
  final WorkResultResolver? resolveResult;

  @override
  State<CockpitWorkDetailPage> createState() => _CockpitWorkDetailPageState();
}

class _CockpitWorkDetailPageState extends State<CockpitWorkDetailPage> {
  final ScrollController _scroll = ScrollController();
  WorkDetailResult? _result;
  bool _loading = true;
  bool _stale = false;
  int _request = 0;
  WorkSessionGroup? _sessions;
  bool _sessionsLoading = false;
  int _leadRequest = 0;
  LeadRegistry? _ownedLeadRegistry;
  List<Lead> _leads = const <Lead>[];
  bool _leadsLoaded = false;
  bool _leadsFailed = false;

  @override
  void initState() {
    super.initState();
    widget.accessChanges?.addListener(_onAccessChanged);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant CockpitWorkDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accessChanges != widget.accessChanges) {
      oldWidget.accessChanges?.removeListener(_onAccessChanged);
      widget.accessChanges?.addListener(_onAccessChanged);
    }
    if (oldWidget.workKey != widget.workKey) {
      _result = null;
      _sessions = null;
      _leads = const <Lead>[];
      _leadsLoaded = false;
      _leadsFailed = false;
      _leadRequest++;
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    widget.accessChanges?.removeListener(_onAccessChanged);
    _scroll.dispose();
    super.dispose();
  }

  bool _authorized(WorkKey key) {
    if (!mounted || widget.workKey != key) return false;
    final changes = widget.accessChanges;
    if (changes is CockpitWorkState && changes.snapshot == null) return false;
    final source = widget.source?.call() ?? widget.snapshot;
    return source.authorized && source.scope == key.scope;
  }

  // An open discussion keeps its draft across failed refreshes, but never
  // across a change of identity, work or revision.
  bool _canReadRevision(WorkKey key, WorkDetailSnapshot detail) =>
      _authorized(key) &&
      _result?.detail?.recordVersion == detail.recordVersion &&
      _result?.detail?.currentRev == detail.currentRev;

  bool _current(WorkKey key, WorkDetailSnapshot detail) =>
      _canReadRevision(key, detail) &&
      !_stale &&
      widget.staleCheck?.call() != true;

  Future<void> _readSessions(WorkDetailSnapshot detail, int request) async {
    final loader = widget.sessionLoader;
    if (loader == null) return;
    final key = widget.workKey;
    List<WorkSessionEntry>? entries;
    try {
      entries = await loader(key, detail);
    } on Object {
      entries = null;
    }
    if (!mounted || request != _request || !_current(key, detail)) return;
    setState(() {
      _sessionsLoading = false;
      _sessions = entries == null
          ? null
          : WorkSessionGroup(
              workKey: key,
              sessions: entries,
              canRead: () => _current(key, detail),
              accessChanges: widget.accessChanges,
              onReturn: _refresh,
            );
    });
  }

  Future<void> _load() async {
    final request = ++_request;
    final source = widget.source?.call() ?? widget.snapshot;
    if (!_authorized(widget.workKey)) {
      _showCleared(WorkDetailState.denied);
      return;
    }
    if (widget.staleCheck?.call() == true) {
      if (!mounted || request != _request) return;
      if (_result?.detail != null) {
        setState(() {
          _loading = false;
          _stale = true;
        });
      } else {
        setState(() {
          _result = (state: WorkDetailState.failed, detail: null);
          _loading = false;
          _stale = false;
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        _loading = true;
      });
    }
    WorkDetailResult next;
    try {
      next = await source.detail(widget.workKey);
    } catch (_) {
      next = (state: WorkDetailState.failed, detail: null);
    }
    if (!mounted || request != _request) return;
    if (!_authorized(widget.workKey)) {
      _showCleared(WorkDetailState.denied);
      return;
    }
    setState(() {
      _loading = false;
      if (next.state == WorkDetailState.available) {
        _result = next;
        _sessions = null;
        _sessionsLoading = widget.sessionLoader != null && next.detail != null;
        _stale = false;
      } else if (next.state == WorkDetailState.failed &&
          _result?.detail != null) {
        _stale = true;
      } else {
        _result = next;
        _sessions = null;
        _sessionsLoading = widget.sessionLoader != null && next.detail != null;
        _stale = false;
      }
    });
    final detail = next.detail;
    if (next.state == WorkDetailState.available && detail != null) {
      unawaited(_loadLeads());
      unawaited(_readSessions(detail, request));
    } else {
      _clearLeads();
    }
  }

  void _showCleared(WorkDetailState state) {
    _request++;
    if (!mounted) return;
    setState(() {
      _result = (state: state, detail: null);
      _sessions = null;
      _sessionsLoading = false;
      _loading = false;
      _stale = false;
    });
    _clearLeads();
  }

  void _clearLeads() {
    _leadRequest++;
    _leads = const <Lead>[];
    _leadsLoaded = false;
    _leadsFailed = false;
  }

  LeadScope? _resolvedLeadScope() {
    final expected = LeadScope(
      account: widget.workKey.scope.account,
      persona: widget.workKey.scope.persona,
    );
    final supplied = widget.leadScope;
    final scope = supplied ?? expected;
    if (!scope.isValid || scope.isLocal || scope != expected) return null;
    return scope;
  }

  Future<void> _loadLeads() async {
    final scope = _resolvedLeadScope();
    if (scope == null) {
      // The roster for this work could not be proven. That is an unreadable
      // roster, never an empty one.
      if (mounted) {
        setState(() {
          _leadRequest++;
          _leads = const <Lead>[];
          _leadsLoaded = false;
          _leadsFailed = true;
        });
      }
      return;
    }
    LeadRegistry? registry = widget.leadRegistry;
    if (registry == null) {
      final layer = AppRuntimeContainer.instance.partnerDataLayer;
      if (layer == null) {
        if (mounted) {
          setState(() {
            _leads = const <Lead>[];
            _leadsLoaded = false;
            _leadsFailed = true;
          });
        }
        return;
      }
      registry = _ownedLeadRegistry ??= PartnerLinkRegistryFactory.of(
        layer.partnerDatabase,
        workScopeProvider: _provenWorkScopes,
      );
    }
    final request = ++_leadRequest;
    final key = widget.workKey;
    try {
      final leads = await registry.listLeads(scope);
      if (!mounted ||
          request != _leadRequest ||
          widget.workKey != key ||
          _resolvedLeadScope() != scope) {
        return;
      }
      setState(() {
        _leads = leads;
        _leadsLoaded = true;
        _leadsFailed = false;
      });
    } on Object {
      if (!mounted || request != _leadRequest || widget.workKey != key) {
        return;
      }
      setState(() {
        _leads = const <Lead>[];
        _leadsLoaded = false;
        _leadsFailed = true;
      });
    }
  }

  /// The work storage scopes proven for one roster scope.
  ///
  /// Returns null when the authenticated connection cannot prove that this
  /// roster and this work belong together, so retirement fails closed.
  Future<Iterable<WorkScope>?> _provenWorkScopes(LeadScope scope) async {
    if (scope.isLocal) return const <WorkScope>[];
    final identity = AppRuntimeContainer.instance.assignmentWorkIdentity;
    final link = await identity.provenLinkFor(scope.persona);
    if (link == null ||
        link.rosterAccount != scope.account ||
        !link.coversWork(widget.workKey.scope)) {
      return null;
    }
    return <WorkScope>[(account: link.workAccount, persona: scope.persona)];
  }

  void _onAccessChanged() {
    if (!_authorized(widget.workKey)) {
      _showCleared(WorkDetailState.denied);
      return;
    }
    if (widget.staleCheck?.call() == true) {
      _request++;
      if (!mounted) return;
      if (_result?.detail != null) {
        setState(() {
          _loading = false;
          _stale = true;
        });
      } else {
        setState(() {
          _result = (state: WorkDetailState.failed, detail: null);
          _loading = false;
        });
      }
      return;
    }
    unawaited(_load());
  }

  Future<void> _refresh() async {
    final external = widget.onRefresh;
    if (external != null) {
      await external();
      if (!mounted) return;
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Column(
        children: [
          AppTopBar(
            title: '事项详情',
            centerTitleWhenPossible: true,
            leading: AppTopBarButton.back(context),
            menuItems: const [],
          ),
          Expanded(child: _body(context)),
        ],
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_loading && _result == null) {
      return const Center(child: Text('正在读取这件工作'));
    }
    final result = _result;
    if (result == null || result.state == WorkDetailState.failed) {
      return _message('这次没有读到这件工作', retry: true);
    }
    if (result.state == WorkDetailState.denied) {
      return _message('这件工作的查看权限已撤回');
    }
    if (result.state == WorkDetailState.missing) {
      return _message('这件工作已经不在可查看范围内');
    }
    final detail = result.detail;
    if (detail == null) {
      return _message('这次没有读到这件工作', retry: true);
    }
    final showOwnership =
        widget.leadRegistry != null ||
        widget.leadScope != null ||
        widget.onBindOwner != null ||
        detail.leadId != null ||
        detail.pendingTransfer != null ||
        AppRuntimeContainer.instance.partnerDataLayer != null;
    final key = widget.workKey;
    final live = !_loading && _current(key, detail);
    final group = _sessions;
    final sessions = group != null && group.available ? group : null;
    final decisions =
        sessions?.entries.where((item) => item.decision != null).toList() ??
        const <WorkSessionEntry>[];
    final owner = _leads.where((lead) => lead.id == detail.leadId).firstOrNull;
    final oldVersions = detail.versions
        .where((version) => !version.current)
        .toList(growable: false);
    final latestSource = widget.source?.call() ?? widget.snapshot;
    return RefreshIndicator(
      onRefresh: _refresh,
      child: FocusTraversalGroup(
        child: ListView(
          key: const ValueKey('cockpit_work_detail_list'),
          controller: _scroll,
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.md,
            AppSpacing.pageMargin,
            AppSpacing.xl,
          ),
          children: [
            if (_stale) _StaleNotice(asOf: latestSource.asOf),
            Text(
              detail.title,
              style: PartnerTypography.readingTitle.copyWith(
                color: context.tokenColors.textPrimary,
                fontSize: PartnerTypography.h2,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              _meta(detail),
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: context.tokenColors.textSecondary),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              [
                detail.statusLabel,
                if (detail.stopped) '已暂停',
                if (detail.muted) '已静音',
                if (detail.dueAt != null && detail.group != WorkGroup.history)
                  '${_date(detail.dueAt!)} 截止',
              ].join(' · '),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            if (detail.openQuestions.isNotEmpty || decisions.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.md),
              Text(
                detail.openQuestions.isEmpty
                    ? '等我决定'
                    : '等我决定 · ${detail.openQuestions.length} 个问题',
                style: PartnerTypography.sectionTitleOf(context.tokenColors)
                    .copyWith(color: context.tokenColors.primaryText),
              ),
              for (final entry in decisions)
                Align(
                  alignment: Alignment.centerLeft,
                  child: AppButton(
                    label: '回答 · ${entry.title}',
                    variant: AppButtonVariant.neutralText,
                    onPressed: live
                        ? () => sessions!.open(context, entry, decision: true)
                        : null,
                  ),
                ),
            ],
            if ((detail.goal ?? '').trim().isNotEmpty) ...[
              const SizedBox(height: AppSpacing.md),
              const _SectionLabel('你要的结果'),
              const SizedBox(height: AppSpacing.xs),
              Text(detail.goal!, style: Theme.of(context).textTheme.bodyMedium),
            ],
            if (detail.oldTitles.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(
                '以前叫 · ${detail.oldTitles.join('、')}',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: context.tokenColors.textSecondary),
              ),
            ],
            if (showOwnership) ...[
              const SizedBox(height: AppSpacing.lg),
              LeadOwnerSection(
                detail: detail,
                leads: _leads,
                leadsLoaded: _leadsLoaded,
                leadsFailed: _leadsFailed,
                canPick: widget.onBindOwner != null,
                onPick: widget.onBindOwner == null || !live
                    ? null
                    : () => unawaited(_chooseOwner(detail)),
              ),
            ],
            if (owner != null || widget.discussionGatewayBuilder != null) ...[
              const SizedBox(height: AppSpacing.sm),
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.xs,
                children: [
                  if (owner != null)
                    AppButton(
                      key: const ValueKey('work.owner.dialogue'),
                      label: '私聊主办',
                      size: AppButtonSize.small,
                      variant: AppButtonVariant.secondary,
                      onPressed: !live
                          ? null
                          : () => Navigator.of(context).push<void>(
                              MaterialPageRoute<void>(
                                builder: (_) => LeadDialoguePage(
                                  lead: owner,
                                  account: key.scope.account,
                                  persona: key.scope.persona,
                                  workKey: key,
                                ),
                              ),
                            ),
                    ),
                  if (widget.discussionGatewayBuilder != null)
                    CockpitWorkDiscussionEntry(
                      workKey: key,
                      workTitle: detail.title,
                      detail: detail,
                      leads: _leads,
                      builder: widget.discussionGatewayBuilder!,
                      enabled: live,
                      sessions: sessions,
                      accessChanges: widget.accessChanges,
                      canRead: () => _canReadRevision(key, detail),
                      onReturn: _refresh,
                    ),
                ],
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                const Expanded(child: _SectionLabel('成果')),
                if (live)
                  WorkRequirementsReviewEntry(
                    workKey: widget.workKey,
                    onSaved: _refresh,
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            if (detail.currentRequirements.isEmpty)
              Text(
                '还没有列出要交付的材料',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: context.tokenColors.textSecondary),
              )
            else
              for (final (index, item)
                  in detail.currentRequirements.indexed) ...[
                _MaterialRow(
                  item: item,
                  onOpen: live && item.state != WorkRequirementState.missing
                      ? widget.resolveResult?.call(key, detail, index)
                      : null,
                ),
                if (index < detail.currentRequirements.length - 1)
                  Divider(
                    height: AppSpacing.md,
                    thickness: AppSpacing.dividerWidth,
                    color: context.tokenColors.dividerLine,
                  ),
              ],
            if (widget.sessionLoader != null && !_stale) ...[
              if (sessions == null || sessions.entries.isEmpty)
                const SizedBox(height: AppSpacing.lg),
              if (sessions != null && sessions.entries.isNotEmpty)
                WorkSessionRows(group: sessions)
              else
                Text(
                  _sessionsLoading
                      ? '正在读取执行会话'
                      : sessions == null
                      ? '暂时无法读取执行会话'
                      : '还没有关联的执行会话',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: context.tokenColors.textSecondary),
                ),
            ],
            if (oldVersions.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.lg),
              Container(
                width: AppSpacing.xl,
                height: AppSpacing.dividerWidth,
                color: context.tokenColors.dividerLine,
              ),
              const SizedBox(height: AppSpacing.sm),
              const _SectionLabel('以前的版本'),
              const SizedBox(height: AppSpacing.xs),
              for (final (index, version) in oldVersions.indexed) ...[
                _OldVersionRow(version: version),
                if (index < oldVersions.length - 1)
                  Divider(
                    height: AppSpacing.md,
                    thickness: AppSpacing.dividerWidth,
                    color: context.tokenColors.dividerLine,
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _chooseOwner(WorkDetailSnapshot detail) async {
    final binder = widget.onBindOwner;
    if (binder == null) return;
    final key = widget.workKey;
    await chooseWorkOwner(
      context: context,
      workKey: key,
      detail: detail,
      leads: _leads,
      onBindOwner: binder,
      refresh: _refresh,
      stillCurrent: () => _current(key, detail),
    );
  }

  String _meta(WorkDetailSnapshot detail) {
    final date = _date(detail.updatedAt);
    return [
      if (detail.workspace != null) '工作区 · ${detail.workspace}',
      '$date 更新',
      '第 ${detail.currentRev} 版',
    ].join(' · ');
  }

  Widget _message(String text, {bool retry = false}) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(text),
            if (retry) ...[
              const SizedBox(height: AppSpacing.sm),
              AppButton(
                label: '重新读取',
                variant: AppButtonVariant.ghost,
                onPressed: () => unawaited(_load()),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _date(DateTime raw) {
    final date = raw.toLocal();
    return '${date.month}月${date.day}日';
  }
}
