import 'dart:async';

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/partner_copy.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/folio_tokens.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../data/db/databases.dart';
import '../devtest/automation_keys.dart';
import '../remote/remote_session_port.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_error_state.dart';
import '../widgets/common/app_segmented_control.dart';
import '../features/remote_workbench/partner_office.dart';
import 'settings/pages/partner_link_page.dart';
import 'partner_clock_page.dart';
import 'partner_fingerprint_page.dart';
import 'partner_home_route.dart';
import 'partner_home_frame.dart';
import 'partner_home_folio.dart';
import 'partner_shield_page.dart';
import 'runtime/app_runtime_container.dart';
import 'settings/pages/settings_persona_page.dart';
import 'worker_detail_page.dart';
import 'worker_filter_semantics.dart';
import 'worker_history_anchor.dart';
import 'worker_list_page.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 伙伴专属页：完整对话席位与固定五分段，下方分区按需挂载。
class PartnerHomePage extends StatefulWidget {
  const PartnerHomePage({
    super.key,
    this.rowsLoader,
    this.source,
    this.progress = const AlwaysStoppedAnimation<double>(1),
    this.initialTab = PartnerKeySlot.workline,
  });

  final PartnerHomeSeatSource? source;
  final Animation<double> progress;

  /// 工作线读取入口。默认走真实数据链 [loadLocalWorkerRows]。
  @visibleForTesting
  final Future<List<WorkerAssignmentRow>> Function()? rowsLoader;

  /// 打开伙伴主页时默认停留在哪个标签。
  final PartnerKeySlot initialTab;

  @override
  State<PartnerHomePage> createState() => _PartnerHomePageState();
}

class _PartnerHomePageState extends State<PartnerHomePage> {
  List<WorkerAssignmentRow> _rows = const <WorkerAssignmentRow>[];
  bool _refreshing = false;
  DateTime? _lastRefreshedAt;
  int _readEpoch = 0;
  bool _loadFailed = false;
  bool _loaded = false;

  late PartnerKeySlot _selectedTab = widget.initialTab;
  late final Set<PartnerKeySlot> _visitedTabs = <PartnerKeySlot>{
    widget.initialTab,
  };

  @override
  void initState() {
    super.initState();
    activeCompanionNotifier.addListener(_onCompanionChanged);
    if (_selectedTab == PartnerKeySlot.workline) unawaited(_load());
  }

  @override
  void dispose() {
    activeCompanionNotifier.removeListener(_onCompanionChanged);
    super.dispose();
  }

  void _onCompanionChanged() {
    if (!mounted) return;
    setState(() {
      _rows = const <WorkerAssignmentRow>[];
      _loaded = _refreshing = _loadFailed = false;
      _lastRefreshedAt = null;
    });
    if (_visitedTabs.contains(PartnerKeySlot.workline)) unawaited(_load());
  }

  Future<void> _load({bool userInitiated = false}) async {
    if (!mounted) return;
    final int epoch = ++_readEpoch;
    if (userInitiated) setState(() => _refreshing = true);
    try {
      final rows = filterWorkerRows(await _readRows(), MissionBoardFilter.all);
      if (!mounted || epoch != _readEpoch) return;
      setState(() {
        _rows = rows;
        _loaded = true;
        _loadFailed = false;
        _refreshing = false;
        if (userInitiated) _lastRefreshedAt = DateTime.now();
      });
    } catch (_) {
      if (!mounted || epoch != _readEpoch) return;
      setState(() {
        _refreshing = false;
        _loadFailed = true;
      });
    }
  }

  Future<List<WorkerAssignmentRow>> _readRows() {
    final Future<List<WorkerAssignmentRow>> Function()? loader =
        widget.rowsLoader;
    return loader == null ? loadLocalWorkerRows() : loader();
  }

  void _selectTab(PartnerKeySlot slot) {
    if (_selectedTab == slot) return;
    setState(() {
      _selectedTab = slot;
      _visitedTabs.add(slot);
    });
    if (slot == PartnerKeySlot.workline) {
      unawaited(_load());
    }
  }

  Future<void> _openPersonaSettings() async {
    await openPersonaSettings(Navigator.of(context));
    if (!mounted) return;
    setState(() {});
  }

  int _pairing = 0;
  Future<void> _openPairing() async {
    await openPartnerLinkPage(context);
    if (mounted) setState(() => _pairing++);
  }

  Future<void> _openFullWorkerList() async {
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => const WorkerListPage()));
    await _load();
  }

  int _tabIndex(PartnerKeySlot slot) =>
      kPartnerKeys.indexWhere((PartnerKeyDef d) => d.slot == slot);

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return PartnerHomeFrame(
      source: widget.source,
      progress: widget.progress,
      onDress: _openPersonaSettings,
      selector: _buildTabSwitcher(),
      content: IndexedStack(
        index: _tabIndex(_selectedTab),
        children: <Widget>[
          _visitedTabs.contains(PartnerKeySlot.workline)
              ? _buildWorklineTab(tokens)
              : const SizedBox.shrink(),
          _visitedTabs.contains(PartnerKeySlot.shield)
              ? const PartnerShieldPage(embedded: true)
              : const SizedBox.shrink(),
          _visitedTabs.contains(PartnerKeySlot.screen)
              ? _buildComputerTab(tokens)
              : const SizedBox.shrink(),
          _visitedTabs.contains(PartnerKeySlot.clock)
              ? const PartnerClockPage(embedded: true)
              : const SizedBox.shrink(),
          _visitedTabs.contains(PartnerKeySlot.fingerprint)
              ? const PartnerFingerprintPage(embedded: true)
              : const SizedBox.shrink(),
        ],
      ),
    );
  }

  Widget _buildTabSwitcher() {
    return AppSegmentedControl.singleValue<PartnerKeySlot>(
      key: AutomationKeys.partnerHomeWorkline,
      placement: SegmentedPlacement.topBarCenter,
      selectedValue: _selectedTab,
      onValueChanged: _selectTab,
      segments: [
        for (final def in kPartnerKeys)
          SegmentItem(
            value: def.slot,
            label: def.label,
            labelKey: def.key,
            icon: def.icon,
          ),
      ],
    );
  }

  Widget _buildWorklineTab(PartnerTokenColors tokens) {
    return RefreshIndicator(
      onRefresh: () => _load(userInitiated: true),
      child: ListView(
        key: const PageStorageKey('partner.home.activity'),
        primary: false,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.pageMargin,
          AppSpacing.sm,
          AppSpacing.pageMargin,
          AppSpacing.xl,
        ),
        children: <Widget>[
          if (_refreshing) ...<Widget>[
            _buildRefreshing(tokens),
            const SizedBox(height: AppSpacing.md),
          ],
          FolioHeading(
            '最近的工作',
            note: _rows.isEmpty ? null : '${_rows.length} 项',
            action: AppButton(
              label: '全部',
              icon: AppIcons.chevronRight,
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              onPressed: _openFullWorkerList,
            ),
          ),
          if (_lastRefreshedAt != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              '上次刷新 ${_formatClock(_lastRefreshedAt!)}',
              key: AutomationKeys.partnerHomeRefreshedAt,
              style: PartnerTypography.monoNum(
                tokens.textTertiary,
                size: PartnerTypography.caption,
              ),
            ),
          ],
          if (_loadFailed)
            AppErrorState(
              title: '工作记录暂时读不到',
              description: _rows.isEmpty
                  ? '请稍后再试。'
                  : '刷新没有成功，下面仍是上次读到的内容，可稍后重试。',
              onRetry: () => _load(userInitiated: true),
            ),
          if (!_loaded && !_refreshing && !_loadFailed)
            ..._worklineNote(loading: true),
          if (_loaded && (!_loadFailed || _rows.isNotEmpty))
            ..._buildWorkline(tokens),
        ],
      ),
    );
  }

  Widget _buildComputerTab(PartnerTokenColors tokens) {
    return ListView(
      key: const PageStorageKey('partner.home.computer'),
      primary: false,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.md,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: [
        PartnerOfficeDirectory(
          key: ValueKey(_pairing),
          pageContext: context,
          onPair: _openPairing,
        ),
        const FolioRule(),
        FolioAction(
          title: '交办的事',
          icon: AppIcons.workspaceTerminal,
          open: () => openComputerWork(context),
        ),
        const FolioRule(),
        FolioAction(title: '电脑与配对', icon: AppIcons.plug, open: _openPairing),
        ValueListenableBuilder<RemoteSessionPort?>(
          valueListenable:
              AppRuntimeContainer.instance.remoteSessionPortNotifier,
          builder: (context, saved, _) {
            final id = saved?.settings.hostId?.trim() ?? '';
            if (id.isEmpty) return const SizedBox.shrink();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const FolioRule(),
                Text('历史电脑', style: FolioTokens.caption(tokens)),
                const SizedBox(height: AppSpacing.xs),
                SelectableText(
                  id,
                  style: PartnerTypography.monoNum(
                    tokens.textSecondary,
                    size: PartnerTypography.caption,
                  ),
                ),
              ],
            );
          },
        ),
      ],
    );
  }

  static String _formatClock(DateTime at) {
    final String hh = at.hour.toString().padLeft(2, '0');
    final String mm = at.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  Widget _buildRefreshing(PartnerTokenColors tokens) {
    return Row(
      key: AutomationKeys.partnerHomeRefreshing,
      children: <Widget>[
        SizedBox(
          width: AppSpacing.section,
          child: LinearProgressIndicator(
            minHeight: AppSpacing.s1_5,
            color: tokens.primary,
            backgroundColor: tokens.primaryTint2,
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Text(
          '正在刷新…',
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            color: tokens.textSecondary,
          ),
        ),
      ],
    );
  }

  List<Widget> _worklineNote({required bool loading}) {
    final canReturn =
        !loading && widget.source != null && Navigator.canPop(context);
    return [
      const SizedBox(height: AppSpacing.sm),
      const FolioRule(),
      const SizedBox(height: AppSpacing.space16),
      AppEmptyState(
        key: loading ? null : AutomationKeys.partnerWorklineEmpty,
        size: EmptyStateSize.section,
        icon: loading ? AppIcons.hourglass : AppIcons.partnerWorkline,
        title: loading ? '正在读取工作记录' : '还没有手机工作记录',
        description: loading
            ? null
            : '请${PartnerCopy.pronoun}在手机上办事后，\n可以在这里看进展和结果。',
        secondaryActionLabel: '回到对话',
        onSecondaryAction: canReturn
            ? () => Navigator.of(context).maybePop()
            : null,
      ),
    ];
  }

  List<Widget> _buildWorkline(PartnerTokenColors tokens) {
    if (_rows.isEmpty) return _worklineNote(loading: false);
    return [
      for (final WorkerDayGroup group in groupWorkerRowsByDay(_rows)) ...[
        Padding(
          padding: const EdgeInsets.only(
            top: AppSpacing.xl,
            bottom: AppSpacing.xs,
          ),
          child: Text(
            group.label,
            style: PartnerTypography.monoNum(
              tokens.primaryText,
              size: PartnerTypography.bodyMedium,
            ),
          ),
        ),
        for (final WorkerAssignmentRow row in group.rows)
          WorkerRecordTile(
            row: row,
            onTap: () async {
              await Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => WorkerDetailPage(
                    assignmentId: row.id,
                    historyMemory: WorkerHistoryMemory.shared,
                  ),
                ),
              );
              if (mounted) await _load();
            },
          ),
      ],
      Align(
        alignment: Alignment.centerLeft,
        child: AppButton(
          label: '看全部任务',
          icon: AppIcons.chevronRight,
          variant: AppButtonVariant.text,
          size: AppButtonSize.small,
          onPressed: _openFullWorkerList,
        ),
      ),
    ];
  }
}
