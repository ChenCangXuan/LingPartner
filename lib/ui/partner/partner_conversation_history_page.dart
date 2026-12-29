/// 唯一伙伴的只读往来：按本机原时间查旧档，不切换主聊。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../present/session_list_rows.dart' show PartnerConversationHistoryEntry;
import '../../data/partner_data_layer.dart';
import '../../remote/remote_session_port.dart';
import '../../router/session_registry.dart' show PartnerSessionIds;
import '../../widgets/common/app_card.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_info_pill.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_top_bar.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'partner_chat_history_loader.dart' show PartnerConversationHistoryDetail;
import 'partner_chat_view_models.dart' show PartnerMessage;
import 'partner_message_bubble.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

typedef PartnerConversationHistoryDetailLoader = Future<PartnerConversationHistoryDetail?> Function(String sessionId);

class PartnerConversationHistoryIdentity {
  const PartnerConversationHistoryIdentity({
    required this.ownerPersonaKey,
    required this.mainSessionId,
    required this.dataLayer,
    required this.databaseGeneration,
    required this.accountScope,
    required this.accountRevision,
    required this.remotePort,
  });

  final String ownerPersonaKey;
  final String mainSessionId;
  final PartnerDataLayer? dataLayer;
  final int databaseGeneration;
  final String accountScope;
  final int accountRevision;
  final Object? remotePort;

  static PartnerConversationHistoryIdentity capture({
    required String ownerPersonaKey,
    required String mainSessionId,
    required PartnerDataLayer? dataLayer,
  }) {
    final remote = AppRuntimeContainer.instance.remoteSessionPort;
    return PartnerConversationHistoryIdentity(
      ownerPersonaKey: ownerPersonaKey,
      mainSessionId: mainSessionId,
      dataLayer: dataLayer,
      databaseGeneration: dataLayer?.databaseGroup.databaseGeneration ?? 0,
      accountScope: remote == null || remote.isStorageScopeTemporary ? '' : remote.storageScope,
      accountRevision: AppRuntimeContainer.instance.remoteAccountRevision.value,
      remotePort: remote,
    );
  }

  bool isCurrent() {
    final container = AppRuntimeContainer.instance;
    final remote = container.remoteSessionPort;
    final String scope = remote == null || remote.isStorageScopeTemporary ? '' : remote.storageScope;
    return identical(container.partnerDataLayer, dataLayer) &&
        (dataLayer?.databaseGroup.databaseGeneration ?? 0) == databaseGeneration &&
        identical(remote, remotePort) &&
        scope == accountScope &&
        container.remoteAccountRevision.value == accountRevision &&
        activeCompanionNotifier.value.activePersonaKey == ownerPersonaKey &&
        PartnerSessionIds.mainConversationFor(ownerPersonaKey) == mainSessionId;
  }
}

/// 只读旧信列表。没有新建、切换、改名、归档或删除。
class PartnerConversationHistoryPage extends StatefulWidget {
  const PartnerConversationHistoryPage({
    super.key,
    required this.ownerPersonaKey,
    required this.mainSessionId,
    required this.entries,
    required this.dataLayer,
    this.identity,
    this.initialSessionId,
    this.onQuoteIntoCurrentConversation,
    required this.loadDetail,
  });

  final String ownerPersonaKey;
  final String mainSessionId;
  final List<PartnerConversationHistoryEntry> entries;
  final PartnerDataLayer? dataLayer;
  final PartnerConversationHistoryIdentity? identity;
  final String? initialSessionId;
  final ValueChanged<String>? onQuoteIntoCurrentConversation;
  final PartnerConversationHistoryDetailLoader loadDetail;

  @override
  State<PartnerConversationHistoryPage> createState() => _PartnerConversationHistoryPageState();
}

class _PartnerConversationHistoryPageState extends State<PartnerConversationHistoryPage> {
  late final PartnerConversationHistoryIdentity _identity =
      widget.identity ??
      PartnerConversationHistoryIdentity.capture(
        ownerPersonaKey: widget.ownerPersonaKey,
        mainSessionId: widget.mainSessionId,
        dataLayer: widget.dataLayer,
      );
  bool _hidden = false;
  String? _missingLegacySessionId;
  late final TextEditingController _search = TextEditingController();
  StreamSubscription<RemoteHostIdentity>? _identitySubscription;
  late final Listenable _identityListenables = Listenable.merge(<Listenable>[
    activeCompanionNotifier,
    AppRuntimeContainer.instance.partnerDataLayerNotifier,
    AppRuntimeContainer.instance.remoteSessionPortNotifier,
    AppRuntimeContainer.instance.remoteAccountRevision,
  ]);

  @override
  void initState() {
    super.initState();
    _attachIdentityListeners();
    _checkIdentity();
    final String legacyId = widget.initialSessionId?.trim() ?? '';
    if (legacyId.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _hidden || !_identity.isCurrent()) return;
        for (final PartnerConversationHistoryEntry entry in widget.entries) {
          if (entry.id == legacyId) {
            unawaited(_open(entry));
            return;
          }
        }
        setState(() => _missingLegacySessionId = legacyId);
      });
    }
  }

  @override
  void dispose() {
    _search.dispose();
    _detachIdentityListeners();
    super.dispose();
  }

  void _attachIdentityListeners() {
    activeCompanionNotifier.addListener(_checkIdentity);
    AppRuntimeContainer.instance.partnerDataLayerNotifier.addListener(_checkIdentity);
    AppRuntimeContainer.instance.remoteSessionPortNotifier.addListener(_checkIdentity);
    AppRuntimeContainer.instance.remoteAccountRevision.addListener(_checkIdentity);
    _identity.dataLayer?.databaseGroup
        .addDatabaseGenerationListener(_checkIdentity);
    _identitySubscription = _remoteIdentityChanges()?.listen((_) => _checkIdentity());
  }

  void _detachIdentityListeners() {
    activeCompanionNotifier.removeListener(_checkIdentity);
    AppRuntimeContainer.instance.partnerDataLayerNotifier.removeListener(_checkIdentity);
    AppRuntimeContainer.instance.remoteSessionPortNotifier.removeListener(_checkIdentity);
    AppRuntimeContainer.instance.remoteAccountRevision.removeListener(_checkIdentity);
    _identity.dataLayer?.databaseGroup
        .removeDatabaseGenerationListener(_checkIdentity);
    unawaited(_identitySubscription?.cancel() ?? Future<void>.value());
    _identitySubscription = null;
  }

  Stream<RemoteHostIdentity>? _remoteIdentityChanges() {
    final remote = _identity.remotePort;
    if (remote is RemoteSessionPort) return remote.hostIdentityChanges;
    return null;
  }

  void _checkIdentity() {
    if (_hidden || !mounted || _identity.isCurrent()) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _hidden || _identity.isCurrent()) return;
      setState(() => _hidden = true);
    });
  }

  Future<void> _open(PartnerConversationHistoryEntry entry) async {
    if (_hidden || !_identity.isCurrent()) return;
    final String? quoted = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        builder: (_) => PartnerConversationHistoryDetailPage(
          identity: _identity,
          entry: entry,
          loadDetail: widget.loadDetail,
        ),
      ),
    );
    if (!mounted ||
        quoted == null ||
        _hidden ||
        !_identity.isCurrent() ||
        widget.onQuoteIntoCurrentConversation == null) {
      return;
    }
    widget.onQuoteIntoCurrentConversation!(quoted);
    if (Navigator.of(context).canPop()) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _identityListenables,
      builder: (BuildContext context, Widget? _) => _buildPage(context),
    );
  }

  Widget _buildPage(BuildContext context) {
    final String activePersona = CompanionProfileStore.activePersonaKey.trim();
    if (widget.ownerPersonaKey.trim().isEmpty ||
        activePersona != widget.ownerPersonaKey ||
        _hidden) {
      return _unavailable(context);
    }
    final String expectedMain = PartnerSessionIds.mainConversationFor(widget.ownerPersonaKey);
    if (expectedMain != widget.mainSessionId) {
      return _unavailable(context);
    }
    final String query = _search.text.trim().toLowerCase();
    final List<PartnerConversationHistoryEntry> visibleEntries = query.isEmpty
        ? widget.entries
        : widget.entries
              .where(
                (PartnerConversationHistoryEntry entry) =>
                    entry.title.toLowerCase().contains(query) ||
                    entry.summary.toLowerCase().contains(query),
              )
              .toList(growable: false);
    return PrimaryPageScaffold(
      title: '往来',
      topBar: AppTopBar(
        title: '往来',
        leading: AppTopBarButton.back(context),
        centerTitleWhenPossible: true,
      ),
      contentPadding: PageInset.pageMargin,
      body: Column(
        key: const ValueKey<String>('conversation-history-list'),
        children: <Widget>[
          AppInput(
            key: const ValueKey<String>('conversation-history-search'),
            controller: _search,
            hint: '搜索旧信标题或原话',
            prefixIcon: AppIcons.search,
            isDense: true,
            onChanged: (_) => setState(() {}),
          ),
          if (_missingLegacySessionId != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: Text(
                '这条旧链接不属于当前伙伴的旧档，仍在原范围保留。',
                key: const ValueKey<String>('conversation-history-missing-link'),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: context.tokenColors.textSecondary,
                ),
              ),
            ),
          const SizedBox(height: AppSpacing.sm),
          if (widget.entries.isEmpty)
            const Expanded(
              child: AppEmptyState(icon: AppIcons.mail, title: '还没有可查的旧信', description: '主聊一直保留。这里只会出现当前伙伴已经存下的旧往来。'),
            )
          else if (visibleEntries.isEmpty)
            const Expanded(
              child: AppEmptyState(icon: AppIcons.searchEmpty, title: '没有匹配的旧信', description: '换个词再找，当前主聊不受影响。'),
            )
          else
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.only(bottom: AppSpacing.xl),
                itemCount: visibleEntries.length,
                separatorBuilder: (context, _) => Divider(
                  height: AppSpacing.dividerWidth,
                  thickness: AppSpacing.dividerWidth,
                  color: context.tokenColors.dividerSubtle,
                ),
                itemBuilder: (BuildContext context, int index) {
                  final PartnerConversationHistoryEntry entry = visibleEntries[index];
                  return AppCard(
                    key: ValueKey<String>('conversation-history-${entry.id}'),
                    inset: AppCardInset.none,
                    selection: AppCardSelection.paper,
                    onTap: () => unawaited(_open(entry)),
                    semanticsLabel: '查看旧信 ${entry.title}',
                    semanticsHint: '只读',
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
                      child: _HistoryRow(entry: entry),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _unavailable(BuildContext context) {
    return PrimaryPageScaffold(
      title: '往来',
      topBar: AppTopBar(
        title: '往来',
        leading: AppTopBarButton.back(context),
        centerTitleWhenPossible: true,
      ),
      contentPadding: PageInset.pageMargin,
      body: const AppEmptyState(icon: AppIcons.fileText, title: '当前伙伴的往来不可用', description: '主聊身份没有核实，本机旧档保持原样。'),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({required this.entry});

  final PartnerConversationHistoryEntry entry;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(AppIcons.mail, size: AppIconSize.md, color: tokens.textSecondary),
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      entry.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: tokens.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (entry.archived) ...<Widget>[
                    const SizedBox(width: AppSpacing.sm),
                    const AppInfoPill(label: '旧档', tone: AppInfoPillTone.tertiary),
                  ],
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                entry.summary,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: tokens.textSecondary),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                entry.timeLabel,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: tokens.textSecondary),
              ),
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Icon(AppIcons.chevronRight, size: AppIconSize.sm, color: tokens.textSecondary),
      ],
    );
  }
}

/// 旧信详情只显示本人旧原文与已存附件信息，没有输入框或发送动作。
class PartnerConversationHistoryDetailPage extends StatefulWidget {
  const PartnerConversationHistoryDetailPage({
    super.key,
    required this.identity,
    required this.entry,
    required this.loadDetail,
  });

  final PartnerConversationHistoryIdentity identity;
  final PartnerConversationHistoryEntry entry;
  final PartnerConversationHistoryDetailLoader loadDetail;

  @override
  State<PartnerConversationHistoryDetailPage> createState() => _PartnerConversationHistoryDetailPageState();
}

class _PartnerConversationHistoryDetailPageState extends State<PartnerConversationHistoryDetailPage> {
  Future<PartnerConversationHistoryDetail?>? _detail;
  bool _hidden = false;
  StreamSubscription<RemoteHostIdentity>? _identitySubscription;
  late final Listenable _identityListenables = Listenable.merge(<Listenable>[
    activeCompanionNotifier,
    AppRuntimeContainer.instance.partnerDataLayerNotifier,
    AppRuntimeContainer.instance.remoteSessionPortNotifier,
    AppRuntimeContainer.instance.remoteAccountRevision,
  ]);

  Future<PartnerConversationHistoryDetail?> _loadIfCurrent() async {
    if (!widget.identity.isCurrent()) return null;
    final PartnerConversationHistoryDetail? detail;
    try {
      detail = await widget.loadDetail(widget.entry.id);
    } on Object {
      return null;
    }
    if (!widget.identity.isCurrent()) return null;
    return detail;
  }

  @override
  void initState() {
    super.initState();
    activeCompanionNotifier.addListener(_checkIdentity);
    AppRuntimeContainer.instance.partnerDataLayerNotifier.addListener(_checkIdentity);
    AppRuntimeContainer.instance.remoteSessionPortNotifier.addListener(_checkIdentity);
    AppRuntimeContainer.instance.remoteAccountRevision.addListener(_checkIdentity);
    widget.identity.dataLayer?.databaseGroup
        .addDatabaseGenerationListener(_checkIdentity);
    _identitySubscription = _remoteIdentityChanges()?.listen((_) => _checkIdentity());
    _checkIdentity();
    if (!_hidden && widget.identity.isCurrent()) {
      _detail = _loadIfCurrent();
    }
  }

  @override
  void dispose() {
    activeCompanionNotifier.removeListener(_checkIdentity);
    AppRuntimeContainer.instance.partnerDataLayerNotifier.removeListener(_checkIdentity);
    AppRuntimeContainer.instance.remoteSessionPortNotifier.removeListener(_checkIdentity);
    AppRuntimeContainer.instance.remoteAccountRevision.removeListener(_checkIdentity);
    widget.identity.dataLayer?.databaseGroup
        .removeDatabaseGenerationListener(_checkIdentity);
    unawaited(_identitySubscription?.cancel() ?? Future<void>.value());
    _identitySubscription = null;
    super.dispose();
  }

  Stream<RemoteHostIdentity>? _remoteIdentityChanges() {
    final remote = widget.identity.remotePort;
    if (remote is RemoteSessionPort) return remote.hostIdentityChanges;
    return null;
  }

  void _checkIdentity() {
    if (_hidden || !mounted || widget.identity.isCurrent()) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _hidden || widget.identity.isCurrent()) return;
      setState(() => _hidden = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _identityListenables,
      builder: (BuildContext context, Widget? _) => _buildPage(context),
    );
  }

  Widget _buildPage(BuildContext context) {
    return PrimaryPageScaffold(
      title: widget.entry.title,
      topBar: AppTopBar(
        title: widget.entry.title,
        leading: AppTopBarButton.back(context),
        centerTitleWhenPossible: true,
      ),
      contentPadding: PageInset.pageMargin,
      body: _hidden ||
              CompanionProfileStore.activePersonaKey !=
                  widget.identity.ownerPersonaKey ||
              !widget.identity.isCurrent()
          ? const AppEmptyState(
              icon: AppIcons.fileText,
              title: '身份已经变化',
              description: '这封旧信已隐藏，当前主聊和其他页面不受影响。',
            )
          : FutureBuilder<PartnerConversationHistoryDetail?>(
              future: _detail,
              builder: (BuildContext context, AsyncSnapshot<PartnerConversationHistoryDetail?> snapshot) {
                if (_detail == null || snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                final PartnerConversationHistoryDetail? detail = snapshot.data;
                if (detail == null) {
                  return const AppEmptyState(
                    icon: AppIcons.fileText,
                    title: '这封旧信现在打不开',
                    description: '本机记录仍在，请稍后再试。当前主聊没有变化。',
                  );
                }
                if (detail.entry.id != widget.entry.id || !widget.identity.isCurrent()) {
                  return const AppEmptyState(
                    icon: AppIcons.fileText,
                    title: '这封旧信的归属对不上',
                    description: '为避免串到别的伙伴，当前只显示未打开状态。主聊没有变化。',
                  );
                }
                return _ReadonlyThread(
                  detail: detail,
                  onContinue: (String quote) =>
                      Navigator.of(context).pop<String>(quote),
                  onQuoteMessage: (String quote) =>
                      Navigator.of(context).pop<String>(quote),
                );
              },
            ),
    );
  }
}

class _ReadonlyThread extends StatelessWidget {
  const _ReadonlyThread({
    required this.detail,
    required this.onContinue,
    required this.onQuoteMessage,
  });

  final PartnerConversationHistoryDetail detail;
  final ValueChanged<String> onContinue;
  final ValueChanged<String> onQuoteMessage;

  String? get _latestQuotable {
    for (final PartnerMessage message in detail.messages.reversed) {
      final String text = message.text.trim();
      if (text.isNotEmpty) return text;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final double width = MediaQuery.sizeOf(context).width;
    return ListView(
      key: const ValueKey<String>('conversation-history-detail'),
      padding: const EdgeInsets.only(bottom: AppSpacing.xl),
      children: <Widget>[
        AppInfoPill(
          icon: AppIcons.archive,
          label: detail.entry.archived ? '旧档 · 只读' : '往来 · 只读',
          tone: AppInfoPillTone.tertiary,
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          '这里是当时保存的原话。查看不会替你回答，也不会改动当前主聊。',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: tokens.textSecondary),
        ),
        const SizedBox(height: AppSpacing.sm),
        Align(
          alignment: Alignment.centerRight,
          child: AppButton(
            key: const ValueKey<String>('conversation-history-continue'),
            variant: AppButtonVariant.secondary,
            size: AppButtonSize.small,
            label: '带回当前对话继续',
            onPressed: _latestQuotable == null ? null : () => onContinue(_latestQuotable!),
          ),
        ),
        const SizedBox(height: AppSpacing.lg),
        if (detail.messages.isEmpty)
          const AppEmptyState(
            size: EmptyStateSize.section,
            icon: AppIcons.fileText,
            title: '这封旧信没有可读正文',
            description: '原记录仍然保留，当前主聊没有变化。',
          )
        else
          for (int i = 0; i < detail.messages.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(height: AppSpacing.md),
            PartnerMessageBubble(
              message: detail.messages[i],
              loadedPack: null,
              labels: null,
              screenWidth: width,
              onConfirmCard: (_) {},
              onCancelCard: (_) {},
            ),
            if (detail.messages[i].text.trim().isNotEmpty)
              Align(
                alignment: Alignment.centerRight,
                child: AppButton(
                  key: ValueKey<String>('conversation-history-quote-$i'),
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  label: '引用到当前对话',
                  onPressed: () => onQuoteMessage(detail.messages[i].text),
                ),
              ),
          ],
      ],
    );
  }
}
