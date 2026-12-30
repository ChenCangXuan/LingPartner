import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../widgets/common/partner_model_picker.dart';
import '../widgets/common/partner_model_usage_row.dart';
import '../features/leads/domain/lead_models.dart';
import '../features/leads/presentation/lead_avatar.dart';
import '../features/leads/presentation/lead_editor_page.dart';
import '../features/leads/presentation/lead_model_entry.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_segmented_control.dart';
import 'desktop_detail_frame.dart';
import 'desktop_lead_registry.dart';
import 'companion/desktop_model.dart';
import 'windows_launch.dart' show desktopChannel;
import '../features/leads/application/lead_profile_generator.dart';
import 'desktop_panes.dart';
import 'desktop_workspace_labels.dart';

class DesktopLeadsPage extends StatefulWidget {
  DesktopLeadsPage({
    super.key,
    required this.request,
    this.initialLeadId,
    this.modelTargets = const {},
  }) : registry = DesktopLeadRegistry(request);

  final DesktopRpcRequest request;
  final DesktopLeadRegistry registry;
  final String? initialLeadId;
  final Map<String, PartnerModelTarget> modelTargets;

  @override
  State<DesktopLeadsPage> createState() => _DesktopLeadsPageState();
}

class _DesktopLeadsPageState extends State<DesktopLeadsPage>
    with LeadModelBindings<DesktopLeadsPage> {
  @override
  Map<String, PartnerModelTarget> get modelTargets => widget.modelTargets;

  static const LeadScope _pageOnlyScope = LeadScope(
    account: 'page-only',
    persona: 'page-only',
  );

  final TextEditingController _search = TextEditingController();
  final ValueNotifier<Lead?> _landingLead = ValueNotifier<Lead?>(null);
  final GlobalKey<NavigatorState> _detailNavigator =
      GlobalKey<NavigatorState>();
  late final int Function(int max) _nextInt;
  List<Lead> _leads = const <Lead>[];
  DesktopWorkspaceLabels _labels = const DesktopWorkspaceLabels();
  LeadStatus? _statusFilter;
  String _query = '';
  String? _selectedId;
  Object? _error;
  bool _loading = true;
  bool _editing = false;
  int _loadRevision = 0;
  int _openRevision = 0;
  int _modelRevision = 0;

  @override
  void initState() {
    super.initState();
    _nextInt = math.Random.secure().nextInt;
    _selectedId = widget.initialLeadId;
    _search.addListener(_onSearchChanged);
    unawaited(_reload());
  }

  @override
  void dispose() {
    _search.removeListener(_onSearchChanged);
    _search.dispose();
    _landingLead.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final String next = _search.text;
    if (next == _query) return;
    setState(() => _query = next);
  }

  Future<void> _reload() async {
    final int revision = ++_loadRevision;
    if (mounted) {
      setState(() {
        _loading = _leads.isEmpty;
        _error = null;
      });
    }
    try {
      final List<Lead> next = await widget.registry.listLeads(_pageOnlyScope);
      if (!mounted || revision != _loadRevision) return;
      DesktopWorkspaceLabels labels = const DesktopWorkspaceLabels();
      if (next.any(
        (lead) =>
            lead.workspaceRefs.any(DesktopWorkspaceLabels.looksLikeWorkspaceId),
      )) {
        try {
          labels = await DesktopWorkspaceLabels.load(widget.request);
        } on Object {
          labels = DesktopWorkspaceLabels.unavailable;
        }
        if (!mounted || revision != _loadRevision) return;
      }
      String? selectedId = _selectedId;
      if (selectedId == null && next.isNotEmpty) {
        selectedId = next.first.id;
      }
      Lead? selected;
      for (final Lead lead in next) {
        if (lead.id == selectedId) {
          selected = lead;
          break;
        }
      }
      if (selected == null) selectedId = null;
      setState(() {
        _leads = next;
        _labels = labels;
        _selectedId = selectedId;
        _loading = false;
        _error = null;
      });
      _landingLead.value = selected;
    } on Object catch (error) {
      if (!mounted || revision != _loadRevision) return;
      setState(() {
        _loading = false;
        _error = error;
      });
    }
  }

  String _workspaceSummary(Lead lead) =>
      lead.workspaceRefs.map(_labels.label).join('、');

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
            ...lead.workspaceRefs.map(_labels.label),
            ...lead.skillRefs,
            if (lead.defaultEngine != null) lead.defaultEngine!,
          ];
          return fields.any(
            (String value) => value.toLowerCase().contains(needle),
          );
        })
        .toList(growable: false);
  }

  Future<void> _openEditor(Lead? lead, {bool create = false}) async {
    if (!mounted) return;
    final int serial = ++_openRevision;
    final Set<String> before = <String>{
      for (final Lead item in _leads) item.id,
    };
    setState(() {
      _selectedId = lead?.id;
      _editing = true;
    });
    _landingLead.value = lead;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || serial != _openRevision) return;
    final NavigatorState? navigator = _detailNavigator.currentState;
    if (navigator == null) return;
    navigator.popUntil((Route<dynamic> route) => route.isFirst);
    final bool? changed = await navigator.push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => bindLeadModel(
          lead,
          (target) => LeadEditorPage(
            scope: _pageOnlyScope,
            registry: widget.registry,
            folderLabel: (ref) =>
                _labels.isInternalRef(ref) ? _labels.label(ref) : null,
            lead: lead,
            modelTarget: target,
            onModelClosed: _refreshModel,
            desktop: true,
            generate: (description) async => generateLeadProfile(
              description: description,
              client: await DesktopModelAccess.forChannel(desktopChannel)
                  .client(),
            ),
            existingLeads: _leads,
            nextInt: _nextInt,
          ),
        ),
      ),
    );
    if (!mounted || serial != _openRevision) return;
    await _reload();
    if (!mounted || serial != _openRevision) return;
    if (changed == true && create) {
      final List<Lead> added = _leads
          .where((Lead item) => !before.contains(item.id))
          .toList(growable: false);
      if (added.isNotEmpty) {
        setState(() => _selectedId = added.first.id);
        _landingLead.value = added.first;
      }
    }
    if (mounted) {
      setState(() => _editing = false);
    }
  }

  void _refreshModel() {
    if (mounted) setState(() => _modelRevision++);
  }

  Future<void> _selectLead(Lead lead) => _openEditor(lead);

  Future<void> _createLead() => _openEditor(null, create: true);

  Widget _buildRoster(BuildContext context) {
    final tokens = context.tokenColors;
    final List<Lead> visible = _visibleLeads();
    final bool filtered = _query.trim().isNotEmpty || _statusFilter != null;
    return ColoredBox(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.lg,
              AppSpacing.sm,
              AppSpacing.md,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '负责人名册',
                        style: context.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: tokens.textPrimary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        filtered
                            ? '找到 ${visible.length} 位'
                            : '共 ${_leads.length} 位',
                        style: context.textTheme.bodySmall?.copyWith(
                          color: tokens.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey<String>('leads.desktop.refresh'),
                  tooltip: '刷新负责人',
                  onPressed: _loading ? null : _reload,
                  icon: const Icon(AppIcons.refresh),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
            child: AppInput(
              key: const ValueKey<String>('leads.desktop.search'),
              controller: _search,
              hint: '搜索姓名、职责或能力',
              prefixIcon: AppIcons.search,
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清除搜索',
                      icon: const Icon(AppIcons.close),
                      onPressed: _search.clear,
                    ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.md,
              AppSpacing.lg,
              AppSpacing.sm,
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                key: const ValueKey<String>('leads.desktop.create'),
                size: AppButtonSize.small,
                label: '新建负责人',
                onPressed: _loading ? null : _createLead,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          AppSegmentedControl.single(
            key: const ValueKey<String>('leads.desktop.status'),
            placement: SegmentedPlacement.pageToolbar,
            segments: const <SegmentItem<String>>[
              SegmentItem<String>(value: '', label: '全部'),
              SegmentItem<String>(value: 'active', label: '在任'),
              SegmentItem<String>(value: 'paused', label: '暂停'),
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
                AppSpacing.lg,
                AppSpacing.md,
                AppSpacing.lg,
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
                    onPressed: _reload,
                  ),
                ],
              ),
            ),
          const SizedBox(height: AppSpacing.sm),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null && _leads.isEmpty
                ? _buildUnavailable(context)
                : visible.isEmpty
                ? _buildEmpty(context, filtered: filtered)
                : ListView.builder(
                    key: const ValueKey<String>('leads.desktop.list'),
                    padding: DesktopDirectoryStyle.listPadding,
                    itemCount: visible.length,
                    itemBuilder: (BuildContext context, int index) =>
                        _buildLeadRow(context, visible[index]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildUnavailable(BuildContext context) {
    final tokens = context.tokenColors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              AppIcons.users,
              size: AppIconSize.xxl,
              color: tokens.textTertiary,
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              '负责人资料暂不可用',
              style: context.textTheme.titleMedium?.copyWith(
                color: tokens.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              '身份或本机资料暂时无法核对，请稍后重试。',
              textAlign: TextAlign.center,
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            AppButton(
              variant: AppButtonVariant.secondary,
              size: AppButtonSize.small,
              icon: AppIcons.refresh,
              label: '重试',
              onPressed: _reload,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmpty(BuildContext context, {required bool filtered}) {
    final tokens = context.tokenColors;
    if (filtered) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xl),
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
                style: context.textTheme.titleMedium?.copyWith(
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                '换个关键词或状态看看。',
                style: context.textTheme.bodySmall?.copyWith(
                  color: tokens.textSecondary,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Text(
          '可以委托负责人核对工会回执、整理季度档案，或维护办公室网络。',
          textAlign: TextAlign.center,
          style: context.textTheme.bodyMedium?.copyWith(
            color: tokens.textSecondary,
            height: AppSpacing.textLineHeightCompact,
          ),
        ),
      ),
    );
  }

  Widget _buildLeadRow(BuildContext context, Lead lead) {
    final PartnerModelTarget? target = leadModelTarget(
      lead,
      widget.modelTargets[lead.id],
    );
    final Lead displayLead = lead.workspaceRefs.any(_labels.isInternalRef)
        ? lead.copyWith(
            workspaceRefs: lead.workspaceRefs
                .map(_labels.label)
                .toList(growable: false),
          )
        : lead;
    return LeadModelEntry(
      key: ValueKey((
        lead.id,
        _loadRevision,
        lead.id == _selectedId ? _modelRevision : 0,
      )),
      lead: displayLead,
      target: target,
      desktop: true,
      selected: lead.id == _selectedId,
      onTap: () => _selectLead(lead),
    );
  }

  Widget _buildDetail(BuildContext context) {
    return ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Navigator(
        key: _detailNavigator,
        onGenerateRoute: (RouteSettings settings) => MaterialPageRoute<void>(
          settings: settings,
          builder: (_) => ValueListenableBuilder<Lead?>(
            valueListenable: _landingLead,
            builder: (BuildContext context, Lead? lead, Widget? child) =>
                _buildLanding(context, lead),
          ),
        ),
      ),
    );
  }

  Widget _buildLanding(BuildContext context, Lead? lead) {
    final tokens = context.tokenColors;
    if (lead == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xxl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                AppIcons.users,
                size: AppIconSize.xxl,
                color: tokens.textTertiary,
              ),
              const SizedBox(height: AppSpacing.md),
              Text(
                '从左侧选择负责人',
                style: context.textTheme.titleMedium?.copyWith(
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                '查看资料，或新建一位负责人。',
                style: context.textTheme.bodySmall?.copyWith(
                  color: tokens.textSecondary,
                ),
              ),
            ],
          ),
        ),
      );
    }
    final String workspace = _workspaceSummary(lead);
    final more = [
      bindLeadModel(lead, (binding) {
        final target = leadModelTarget(lead, binding);
        if (target == null) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.lg),
          child: PartnerModelUsageRow(
            key: ValueKey((lead.id, _loadRevision)),
            target: target,
            workspace: workspace,
            desktop: true,
            onClosed: _refreshModel,
          ),
        );
      }),
      _profileSection(
        context,
        '常用目录',
        lead.workspaceRefs.isEmpty ? '未填写' : workspace,
      ),
      _profileSection(
        context,
        '能力标签',
        lead.skillRefs.isEmpty ? '未填写' : lead.skillRefs.join('、'),
      ),
      _profileSection(context, '默认工具', lead.defaultEngine ?? '未指定'),
    ];
    return LayoutBuilder(
      builder: (context, box) {
        final wide = box.maxWidth >= DesktopDetailMetrics.split;
        return DesktopDetailFrame(
          header: DesktopDetailHeader(
            title: lead.name,
            titleKey: const ValueKey<String>('leads.desktop.detail.name'),
            leading: LeadAvatar(
              paletteKey: lead.avatarKey,
              size: LeadAvatar.profileSize,
            ),
            caption: Text('当前状态：${lead.status.label}'),
            actions: [
              if (!lead.isRetired)
                AppButton(
                  key: const ValueKey<String>('leads.desktop.edit'),
                  variant: AppButtonVariant.neutral,
                  icon: AppIcons.edit,
                  label: '编辑资料',
                  onPressed: () => _openEditor(lead),
                ),
            ],
          ),
          inspector: wide
              ? ListView(
                  padding: const EdgeInsets.all(AppSpacing.xl),
                  children: more,
                )
              : null,
          child: ListView(
            key: const ValueKey<String>('leads.desktop.detail'),
            padding: EdgeInsets.symmetric(
              horizontal: DesktopDetailMetrics.inset(box.maxWidth),
              vertical: DesktopDetailMetrics.afterHeading,
            ),
            children: [
              _profileSection(context, '职责', lead.mandate),
              _profileSection(
                context,
                '边界',
                lead.exclusions.isEmpty ? '未填写' : lead.exclusions,
              ),
              if (!wide) ...more,
              if (lead.isRetired) ...<Widget>[
                const SizedBox(height: AppSpacing.lg),
                Text(
                  '已退休，资料只读，历史记录会继续保留。',
                  style: context.textTheme.bodyMedium?.copyWith(
                    color: tokens.textSecondary,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _profileSection(BuildContext context, String label, String value) {
    final tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            label,
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            value,
            style: context.textTheme.bodyLarge?.copyWith(
              color: tokens.textPrimary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final split = DesktopPaneKind.people.fits(
          context,
          constraints.maxWidth,
        );
        return DesktopPanes(
          kind: DesktopPaneKind.people,
          directory: split ? Builder(builder: _buildRoster) : null,
          child: Builder(
            builder: (inner) =>
                !split && !_editing ? _buildRoster(inner) : _buildDetail(inner),
          ),
        );
      },
    );
  }
}
