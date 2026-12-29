import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../app/runtime/app_runtime_container.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/partner/companion_profile.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/work/work_types.dart' show WorkScope;
import '../../../data/partner_data_layer.dart';
import '../../../remote/partner_link/partner_link_registry_factory.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_segmented_control.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../../../widgets/common/partner_model_picker.dart';
import '../../../widgets/common/primary_page_scaffold.dart';
import '../application/lead_identity_watch.dart';
import '../application/lead_scope_resolver.dart';
import '../data/partner_lead_registry.dart';
import '../domain/lead_models.dart';
import 'lead_editor_page.dart';
import 'lead_model_entry.dart';
import 'lead_roster_unavailable_view.dart';

class LeadsRosterPage extends StatefulWidget {
  const LeadsRosterPage({
    super.key,
    this.registry,
    this.initialScope,
    this.scopeResolver,
    this.nextInt,
    this.modelTargets = const {},
  });

  /// 由当前名册的调用方按负责人 ID 提供，缺少目标时沿用原资料页。
  final Map<String, PartnerModelTarget> modelTargets;
  final LeadRegistry? registry;
  final LeadScope? initialScope;
  final LeadScopeResolver? scopeResolver;
  final int Function(int max)? nextInt;

  @override
  State<LeadsRosterPage> createState() => _LeadsRosterPageState();
}

class _LeadsRosterPageState extends State<LeadsRosterPage>
    with LeadModelBindings<LeadsRosterPage> {
  @override
  Map<String, PartnerModelTarget> get modelTargets => widget.modelTargets;

  final TextEditingController _searchController = TextEditingController();
  late final int Function(int max) _nextInt;
  LeadRegistry? _registry;
  LeadScope? _scope;
  List<Lead> _leads = const <Lead>[];
  LeadStatus? _statusFilter;
  String _query = '';
  bool _loading = true;
  Object? _error;
  int _loadRevision = 0;
  int _identityRevision = 0;
  int _checkRevision = 0;
  int _availabilityRevision = 0;
  String? _switchReason;
  bool _resolvingLocal = false;
  bool _accountAvailable = false;
  LeadIdentityWatch? _identityWatch;

  bool get _watchIdentity => widget.initialScope == null;
  bool get _isLocal => _scope?.isLocal ?? false;
  LeadScopeResolver get _resolver =>
      widget.scopeResolver ??
      LeadScopeResolver(
        portProvider: () => AppRuntimeContainer.instance.remoteSessionPort,
      );
  Iterable<String> get _personas =>
      AppRuntimeContainer.instance.partnerDataLayer?.personaKeys ??
      CompanionProfileStore.builtInPersonas;

  /// The work storage scopes proven for one roster scope.
  ///
  /// The roster and the work graph keep their own released storage keys, so
  /// open items are only located through the authenticated connection. A
  /// null result means nothing was proven and retirement must fail closed.
  Future<Iterable<WorkScope>?> _provenWorkScopes(LeadScope scope) async {
    if (scope.isLocal) return const <WorkScope>[];
    final AppRuntimeContainer container = AppRuntimeContainer.instance;
    final identity = container.assignmentWorkIdentity;
    final link = await identity.provenLinkFor(scope.persona);
    if (link == null || link.rosterAccount != scope.account) return null;
    return <WorkScope>[(account: link.workAccount, persona: scope.persona)];
  }

  @override
  void initState() {
    super.initState();
    _nextInt = widget.nextInt ?? math.Random.secure().nextInt;
    _searchController.addListener(_onSearchChanged);
    if (_watchIdentity) {
      _identityWatch = LeadIdentityWatch(onChanged: _onIdentitySignal)..start();
    }
    unawaited(_initialize());
  }

  @override
  void dispose() {
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    _identityWatch?.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final String next = _searchController.text;
    if (next == _query) return;
    setState(() => _query = next);
  }

  void _onIdentitySignal(LeadIdentityChange change) {
    if (!mounted || !_watchIdentity) return;
    if (_isLocal) {
      if (change == LeadIdentityChange.companion) {
        unawaited(_useLocal());
      } else if (change == LeadIdentityChange.port ||
          change == LeadIdentityChange.link) {
        unawaited(_probeAvailableAccount());
      }
      return;
    }
    if (_loading && _scope == null) {
      if (!_resolvingLocal) unawaited(_initialize());
      return;
    }
    if (_scope != null) {
      unawaited(_revalidateAccount());
    }
  }

  void _showUnavailable(Object error) {
    _searchController.clear();
    _loadRevision++;
    setState(() {
      _scope = null;
      _registry = null;
      _leads = const <Lead>[];
      _statusFilter = null;
      _loading = false;
      _switchReason = null;
      _resolvingLocal = false;
      _accountAvailable = false;
      _error = error;
    });
  }

  Future<void> _initialize() async {
    final int revision = ++_identityRevision;
    _checkRevision++;
    _availabilityRevision++;
    _resolvingLocal = false;
    _loadRevision++;
    _searchController.clear();
    if (mounted) {
      setState(() {
        _scope = null;
        _registry = null;
        _leads = const <Lead>[];
        _statusFilter = null;
        _loading = true;
        _switchReason = null;
        _accountAvailable = false;
        _error = null;
      });
    }
    try {
      final LeadScope scope =
          widget.initialScope ?? await _resolver.resolve(_personas);
      await _bindScope(scope, revision);
    } on Object catch (error) {
      if (!mounted || revision != _identityRevision) return;
      _showUnavailable(
        error is LeadScopeUnavailable
            ? error
            : const LeadScopeUnavailable('account'),
      );
    }
  }

  Future<void> _useLocal() async {
    if (!mounted) return;
    final int revision = ++_identityRevision;
    _checkRevision++;
    _availabilityRevision++;
    _resolvingLocal = true;
    _loadRevision++;
    _searchController.clear();
    setState(() {
      _scope = null;
      _registry = null;
      _leads = const <Lead>[];
      _statusFilter = null;
      _loading = true;
      _switchReason = null;
      _accountAvailable = false;
      _error = null;
    });
    try {
      final LeadScope scope = await _resolver.resolveLocal(_personas);
      if (!mounted || revision != _identityRevision) return;
      _resolvingLocal = false;
      await _bindScope(scope, revision);
    } on Object catch (error) {
      if (!mounted || revision != _identityRevision) return;
      _showUnavailable(
        error is LeadScopeUnavailable
            ? error
            : const LeadScopeUnavailable('local-identity'),
      );
    }
  }

  Future<void> _bindScope(LeadScope scope, int identity) async {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    final LeadRegistry? registry =
        widget.registry ??
        (layer == null
            ? null
            : PartnerLinkRegistryFactory.of(
                layer.partnerDatabase,
                workScopeProvider: _provenWorkScopes,
              ));
    if (!mounted || identity != _identityRevision) return;
    setState(() {
      _scope = scope;
      _registry = registry;
      _loading = registry != null && scope.isValid;
      _error = registry == null || !scope.isValid
          ? StateError('data-layer')
          : null;
      if (!scope.isValid || registry == null) {
        _leads = const <Lead>[];
      }
    });
    if (registry == null || !scope.isValid) return;
    await _load(scope: scope, registry: registry, identity: identity);
  }

  Future<void> _revalidateAccount() async {
    final LeadScope? previous = _scope;
    if (previous == null || previous.isLocal) return;
    final int check = ++_checkRevision;
    final int identity = _identityRevision;
    LeadScope? next;
    try {
      next = await _resolver.resolve(_personas);
    } on Object catch (error) {
      if (!mounted ||
          check != _checkRevision ||
          identity != _identityRevision ||
          _scope != previous) {
        return;
      }
      _showUnavailable(
        error is LeadScopeUnavailable
            ? error
            : const LeadScopeUnavailable('account'),
      );
      return;
    }
    if (!mounted ||
        check != _checkRevision ||
        identity != _identityRevision ||
        _scope != previous ||
        next == previous) {
      return;
    }
    final String reason = next.account != previous.account
        ? 'account-switched'
        : 'persona-switched';
    _searchController.clear();
    _loadRevision++;
    setState(() {
      _scope = null;
      _registry = null;
      _leads = const <Lead>[];
      _statusFilter = null;
      _loading = false;
      _switchReason = reason;
      _accountAvailable = false;
      _error = LeadScopeUnavailable(reason);
    });
  }

  Future<void> _probeAvailableAccount() async {
    if (!_isLocal) return;
    final int revision = ++_availabilityRevision;
    bool available = false;
    try {
      final LeadScope scope = await _resolver.resolve(_personas);
      available = scope.isAccount;
    } on Object {
      available = false;
    }
    if (!mounted || revision != _availabilityRevision || !_isLocal) return;
    if (_accountAvailable != available) {
      setState(() => _accountAvailable = available);
    }
  }

  Future<void> _load({
    LeadScope? scope,
    LeadRegistry? registry,
    int? identity,
  }) async {
    final LeadScope? effectiveScope = scope ?? _scope;
    final LeadRegistry? effectiveRegistry = registry ?? _registry;
    if (effectiveScope == null || effectiveRegistry == null) return;
    final int identityRevision = identity ?? _identityRevision;
    final int revision = ++_loadRevision;
    if (_leads.isEmpty && mounted) {
      setState(() => _loading = true);
    }
    try {
      final List<Lead> next = await effectiveRegistry.listLeads(effectiveScope);
      if (!mounted ||
          revision != _loadRevision ||
          identityRevision != _identityRevision ||
          effectiveScope != _scope) {
        return;
      }
      setState(() {
        _leads = next;
        _loading = false;
        _error = null;
      });
    } on Object catch (error) {
      if (!mounted ||
          revision != _loadRevision ||
          identityRevision != _identityRevision) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error;
      });
    }
  }

  Future<void> _openEditor([Lead? lead]) async {
    final LeadScope? scope = _scope;
    final LeadRegistry? registry = _registry;
    if (scope == null || registry == null) return;
    final int identityRevision = _identityRevision;
    await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => bindLeadModel(
          lead,
          (target) => LeadEditorPage(
            scope: scope,
            registry: registry,
            lead: lead,
            modelTarget: target,
            existingLeads: _leads,
            nextInt: _nextInt,
            watchIdentity: _watchIdentity,
            scopeResolver: _resolver,
          ),
        ),
      ),
    );
    if (!mounted || identityRevision != _identityRevision || _scope != scope) {
      return;
    }
    await _load(scope: scope, registry: registry);
  }

  List<Lead> _visibleLeads() {
    final String needle = _query.trim().toLowerCase();
    return _leads
        .where((Lead lead) {
          if (_statusFilter != null && lead.status != _statusFilter) {
            return false;
          }
          if (needle.isEmpty) return true;
          final Iterable<String> fields = <String>[
            lead.name,
            lead.mandate,
            lead.exclusions,
            ...lead.workspaceRefs,
            ...lead.skillRefs,
            if (lead.defaultEngine != null) lead.defaultEngine!,
          ];
          return fields.any(
            (String value) => value.toLowerCase().contains(needle),
          );
        })
        .toList(growable: false);
  }

  bool get _hasFilter => _query.trim().isNotEmpty || _statusFilter != null;

  @override
  Widget build(BuildContext context) {
    final String title = _isLocal ? '本机负责人' : '负责人';
    return PrimaryPageScaffold(
      title: title,
      contentPadding: PageInset.none,
      topBar: AppTopBar(title: title, leading: AppTopBarButton.back(context)),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _leads.isEmpty) {
      return _buildUnavailable(context);
    }
    final List<Lead> visible = _visibleLeads();
    final tokens = context.tokenColors;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        key: const ValueKey<String>('leads.roster.list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: AppSpacing.section),
        children: <Widget>[
          if (_isLocal && _accountAvailable)
            Padding(
              key: const ValueKey<String>('leads.roster.accountReady'),
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                AppSpacing.md,
                AppSpacing.pageMargin,
                0,
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '当前账号名册可用',
                      style: context.textTheme.bodySmall?.copyWith(
                        color: tokens.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  AppButton(
                    key: const ValueKey<String>('leads.roster.viewAccount'),
                    variant: AppButtonVariant.neutral,
                    size: AppButtonSize.small,
                    label: '查看账号名册',
                    onPressed: _initialize,
                  ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.md,
              AppSpacing.pageMargin,
              AppSpacing.md,
            ),
            child: AppInput(
              key: const ValueKey<String>('leads.roster.search'),
              controller: _searchController,
              hint: '搜索姓名、职责或能力',
              prefixIcon: AppIcons.search,
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      key: const ValueKey<String>('leads.roster.clearSearch'),
                      icon: const Icon(AppIcons.close),
                      tooltip: '清除搜索',
                      onPressed: _searchController.clear,
                    ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        _isLocal ? '本机负责人' : '负责人名册',
                        style: context.textTheme.titleMedium?.copyWith(
                          fontSize: PartnerTypography.titleLarge,
                          fontWeight: FontWeight.w600,
                          color: tokens.textPrimary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        (_hasFilter
                                ? '找到 ${visible.length} 位'
                                : '共 ${_leads.length} 位') +
                            (_isLocal ? ' · 仅保存在这台手机' : ''),
                        style: context.textTheme.bodySmall?.copyWith(
                          color: tokens.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                AppButton(
                  key: const ValueKey<String>('leads.roster.create'),
                  size: AppButtonSize.small,
                  icon: AppIcons.add,
                  label: '新建负责人',
                  onPressed: _registry == null ? null : () => _openEditor(),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          AppSegmentedControl.single(
            key: const ValueKey<String>('leads.roster.status'),
            placement: SegmentedPlacement.pageToolbar,
            segments: const <SegmentItem<String>>[
              SegmentItem<String>(value: '', label: '全部'),
              SegmentItem<String>(value: 'active', label: '在任'),
              SegmentItem<String>(value: 'paused', label: '暂停'),
              SegmentItem<String>(value: 'transferPending', label: '待移交'),
              SegmentItem<String>(value: 'retired', label: '已退休'),
            ],
            selectedValue: _statusFilter?.wireValue ?? '',
            onValueChanged: (String value) {
              setState(() {
                _statusFilter = value.isEmpty
                    ? null
                    : LeadStatus.fromWire(value);
              });
            },
          ),
          if (_error != null && _leads.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                AppSpacing.md,
                AppSpacing.pageMargin,
                AppSpacing.none,
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '刷新失败，仍显示上次结果。',
                      style: context.textTheme.bodySmall?.copyWith(
                        color: tokens.textSecondary,
                      ),
                    ),
                  ),
                  AppButton(
                    variant: AppButtonVariant.text,
                    size: AppButtonSize.small,
                    label: '重试',
                    onPressed: _load,
                  ),
                ],
              ),
            ),
          if (visible.isEmpty)
            _buildEmptyState(context)
          else
            ..._buildGroups(context, visible),
        ],
      ),
    );
  }

  Widget _buildUnavailable(BuildContext context) {
    return LeadRosterUnavailableView(
      error: _error,
      switchReason: _switchReason,
      onRetryAccount: _initialize,
      onUseLocal: _useLocal,
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final tokens = context.tokenColors;
    final bool filtered = _hasFilter && _leads.isNotEmpty;
    if (!filtered) {
      return Padding(
        key: const ValueKey<String>('leads.roster.emptyGuide'),
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.pageMargin,
          AppSpacing.lg,
          AppSpacing.pageMargin,
          AppSpacing.xxl,
        ),
        child: Text(
          '可以委托负责人核对工会回执、整理季度档案，或维护办公室网络。',
          textAlign: TextAlign.center,
          style: context.textTheme.bodyMedium?.copyWith(
            color: tokens.textSecondary,
            height: AppSpacing.textLineHeightCompact,
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.lg,
        AppSpacing.pageMargin,
        AppSpacing.xxl,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            AppIcons.searchEmpty,
            size: AppIconSize.huge,
            color: tokens.textTertiary,
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            '没有找到匹配的负责人',
            textAlign: TextAlign.center,
            style: context.textTheme.titleMedium?.copyWith(
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            '换个关键词或状态看看。',
            textAlign: TextAlign.center,
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
          if (_query.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            AppButton(
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              label: '清除搜索',
              onPressed: _searchController.clear,
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _buildGroups(BuildContext context, List<Lead> visible) {
    final Map<LeadStatus, List<Lead>> grouped = <LeadStatus, List<Lead>>{
      for (final LeadStatus status in LeadStatus.values) status: <Lead>[],
    };
    for (final Lead lead in visible) {
      grouped[lead.status]!.add(lead);
    }
    final List<Widget> children = <Widget>[];
    for (final LeadStatus status in LeadStatus.values) {
      final List<Lead> group = grouped[status]!;
      if (group.isEmpty) continue;
      children.add(_sectionHeader(context, status, group.length));
      for (int index = 0; index < group.length; index++) {
        children.add(_leadRow(context, group[index]));
        if (index < group.length - 1) {
          children.add(_rowDivider(context));
        }
      }
    }
    return children;
  }

  Widget _sectionHeader(BuildContext context, LeadStatus status, int count) {
    final tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.xl,
        AppSpacing.pageMargin,
        AppSpacing.xs,
      ),
      child: Row(
        children: <Widget>[
          Text(
            status.label,
            style: context.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text(
            '$count 位',
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _leadRow(BuildContext context, Lead lead) => LeadModelEntry(
    key: ValueKey((lead.id, _loadRevision)),
    lead: lead,
    target: widget.modelTargets[lead.id],
    onTap: () => _openEditor(lead),
  );

  Widget _rowDivider(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
      child: Divider(
        height: AppSpacing.hairline,
        thickness: AppSpacing.dividerWidth,
        color: context.tokenColors.dividerSubtle,
      ),
    );
  }
}
