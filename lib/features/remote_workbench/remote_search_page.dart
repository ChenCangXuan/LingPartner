/// 电脑会话搜索页（v1.7-W2）：
/// - 以已载入会话的本地即时过滤为底，远端会话检索（session/search）作为增强，
///   依据 `docs/spec/08-界面与在场.md` §8.17.2「搜索」一节；
/// - 输入后经短防抖再发起远端检索，远端命中与本地结果按会话标识合并去重，
///   已载入会话保留标题与更新时间，只借用远端命中的摘要；
/// - 电脑未开启搜索索引时降级为本地结果并如实说明，上游没有游标可分页，
///   因此只提示细化关键词，不伪造翻页入口。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_top_bar.dart';
import 'drawer/remote_drawer_source.dart';
import 'remote_detail_widgets.dart';
import 'remote_editorial_tokens.dart';
import 'remote_search_access.dart';
import 'remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 会话搜索结果行最多展示的摘要行数。
const int _snippetMaxLines = 2;

/// 电脑会话搜索页。
class RemoteSearchPage extends StatefulWidget {
  const RemoteSearchPage({
    super.key,
    required this.gateway,
    required this.localSessions,
    required this.onSelectSession,
    this.isCurrentTarget,
    this.access,
  });

  /// 远控网关，仅用于远端检索增强。
  final RemoteWorkbenchGateway gateway;

  /// 已载入的会话，作为本地即时过滤的数据源。
  final List<RemoteSessionSummary> localSessions;

  /// 选中某条会话后的回调。
  final ValueChanged<String> onSelectSession;
  final bool Function()? isCurrentTarget;

  /// Shared only by search routes for the same connected workbench source.
  final RemoteSearchAccess? access;

  @override
  State<RemoteSearchPage> createState() => _RemoteSearchPageState();
}

class _RemoteSearchPageState extends State<RemoteSearchPage> {
  /// 本地结果最多展示条数。
  static const int _localResultLimit = 50;

  /// 远端检索防抖窗口，避免逐字触发远端请求。
  static const Duration _debounceWindow = Duration(milliseconds: 300);

  /// 远端检索的等待上限：电脑端没开索引或链路卡住时不能让「正在搜索…」常驻，
  /// 超时后按远端失败处理，只用本地结果。
  static const Duration _remoteTimeout = Duration(seconds: 3);

  final TextEditingController _queryController = TextEditingController();
  Timer? _debounce;

  late RemoteDrawerSource? _source;
  late RemoteSearchAccess _access;
  int _requestSeq = 0;
  List<RemoteSessionSummary> _remoteHits = const <RemoteSessionSummary>[];
  bool _searching = false;
  bool _checkingAccess = false;
  bool _indexDisabled = false;
  bool _hasMore = false;

  @override
  void initState() {
    super.initState();
    _bindAccess();
  }

  @override
  void didUpdateWidget(RemoteSearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.gateway, oldWidget.gateway) ||
        !identical(widget.access, oldWidget.access)) {
      _access.removeListener(_accessChanged);
      _bindAccess();
      _clearResults();
    } else if (!_targetCurrent) {
      _clearResults();
    }
  }

  void _bindAccess() {
    _source = remoteDrawerSource(widget.gateway);
    _access = widget.access ?? RemoteSearchAccess();
    _access.addListener(_accessChanged);
  }

  void _clearResults() {
    _debounce?.cancel();
    _requestSeq++;
    _remoteHits = const <RemoteSessionSummary>[];
    _hasMore = false;
    _indexDisabled = false;
    _searching = false;
    _checkingAccess = false;
  }

  void _accessChanged() => setState(_clearResults);

  @override
  void dispose() {
    _access.removeListener(_accessChanged);
    _debounce?.cancel();
    _queryController.dispose();
    super.dispose();
  }

  String get _query => _queryController.text.trim();
  bool get _targetCurrent =>
      _source != null &&
      (widget.isCurrentTarget?.call() ?? true) &&
      _source == remoteDrawerSource(widget.gateway);

  void _onQueryChanged(String value) {
    final String query = value.trim();
    setState(() {
      _clearResults();
      _searching = query.isNotEmpty && _targetCurrent && !_access.denied;
    });
    if (!_searching) return;
    _debounce = Timer(_debounceWindow, () {
      unawaited(_runRemoteSearch(query));
    });
  }

  bool get _canCheckAccess =>
      _targetCurrent &&
      _access.denied &&
      !_checkingAccess &&
      _query.isNotEmpty &&
      widget.gateway is DshRemoteWorkbenchGateway;

  void _checkAccess() {
    if (!_canCheckAccess) return;
    setState(() => _checkingAccess = true);
    unawaited(_runRemoteSearch(_query, recheck: true));
  }

  Future<void> _runRemoteSearch(String query, {bool recheck = false}) async {
    if (!_targetCurrent || _access.denied != recheck || query != _query) return;
    final RemoteWorkbenchGateway gateway = widget.gateway;
    final RemoteDrawerSource source = _source!;
    final RemoteSearchAccess access = _access;
    final bool Function()? isCurrent = widget.isCurrentTarget;
    final int seq = _requestSeq;
    final int generation = access.generation;

    bool sameSource() =>
        (isCurrent?.call() ?? true) && source == remoteDrawerSource(gateway);
    bool sameRequest() =>
        mounted &&
        identical(_access, access) &&
        sameSource() &&
        seq == _requestSeq &&
        query == _query &&
        generation == access.generation;

    try {
      // Watch the raw result even after the UI timeout, even after changing
      // words or closing this route. Only an actual denial survives those
      // events; old successes cannot serve as authorization checks.
      final raw = Future.sync(() => gateway.searchSessionsPage(query))
          .onError<Object>((error, stack) {
            if (sameSource() && remoteSearchAuthorizationLost(error)) {
              access.deny();
            }
            Error.throwWithStackTrace(error, stack);
          });
      final page = await raw.timeout(_remoteTimeout);
      if (!sameRequest()) return;
      // The concrete gateway's session/search always goes through DshClient;
      // the directory cache can only enrich a live response, not stand in for it.
      if (recheck && !access.acceptFreshCheck(generation)) return;
      setState(() {
        _remoteHits = page.items;
        _hasMore = page.hasMore;
        _indexDisabled = false;
        _searching = false;
        _checkingAccess = false;
      });
    } on RemoteSearchCapabilityMissingException {
      if (!sameRequest()) return;
      setState(() {
        _remoteHits = const <RemoteSessionSummary>[];
        _hasMore = false;
        _indexDisabled = !recheck;
        _searching = false;
        _checkingAccess = false;
      });
    } on Object {
      // Timeout or an ordinary failure is still local-only unless access
      // was denied. Neither this nor an unavailable index can reopen access.
      if (!sameRequest()) return;
      setState(() {
        _hasMore = false;
        _searching = false;
        _checkingAccess = false;
      });
    }
  }

  List<RemoteSessionSummary> get _seed => _access.allowsInitialSeed
      ? widget.localSessions
      : const <RemoteSessionSummary>[];

  /// 本地命中：空关键词时按更新时间倒序，最多 50 条。
  List<RemoteSessionSummary> get _localMatches {
    final List<RemoteSessionSummary> ordered = <RemoteSessionSummary>[..._seed]
      ..sort(
        (RemoteSessionSummary a, RemoteSessionSummary b) =>
            b.updatedAt.compareTo(a.updatedAt),
      );
    final String query = _query.toLowerCase();
    final List<RemoteSessionSummary> matched = query.isEmpty
        ? ordered
        : ordered
              .where(
                (RemoteSessionSummary session) => _matchesLocal(session, query),
              )
              .toList(growable: false);
    return matched.take(_localResultLimit).toList(growable: false);
  }

  static bool _matchesLocal(RemoteSessionSummary session, String lowerQuery) {
    if (session.title.toLowerCase().contains(lowerQuery)) {
      return true;
    }
    if (session.sessionId.toLowerCase().contains(lowerQuery)) {
      return true;
    }
    final String? snippet = session.snippet;
    return snippet != null && snippet.toLowerCase().contains(lowerQuery);
  }

  /// 远端命中排在前面（相关性更高），与本地结果按会话标识去重。
  List<RemoteSessionSummary> get _visibleSessions {
    final List<RemoteSessionSummary> locals = _localMatches;
    if (_query.isEmpty || _remoteHits.isEmpty) {
      return locals;
    }
    final Map<String, RemoteSessionSummary> localById =
        <String, RemoteSessionSummary>{
          for (final RemoteSessionSummary session in _seed)
            session.sessionId: session,
        };
    final List<RemoteSessionSummary> merged = <RemoteSessionSummary>[];
    final Set<String> seen = <String>{};
    for (final RemoteSessionSummary hit in _remoteHits) {
      if (!seen.add(hit.sessionId)) {
        continue;
      }
      final RemoteSessionSummary? local = localById[hit.sessionId];
      final String? snippet = hit.snippet ?? local?.snippet;
      if (local == null) {
        merged.add(snippet == null ? hit : hit.copyWith(snippet: snippet));
      } else {
        merged.add(local.copyWith(snippet: snippet));
      }
    }
    for (final RemoteSessionSummary local in locals) {
      if (seen.add(local.sessionId)) {
        merged.add(local);
      }
    }
    return merged;
  }

  void _selectSession(String sessionId, int generation, int seq) {
    if (!mounted ||
        !_targetCurrent ||
        !_access.allowsSelection(generation) ||
        seq != _requestSeq ||
        !_visibleSessions.any((session) => session.sessionId == sessionId)) {
      return;
    }
    // The route owns returning the selection and checks its generation again
    // after the Navigator has returned. Never pop a second route from here.
    widget.onSelectSession(sessionId);
  }

  @override
  Widget build(BuildContext context) {
    final bool valid = _targetCurrent;
    final bool allowed = valid && !_access.denied;
    final List<RemoteSessionSummary> sessions = allowed
        ? _visibleSessions
        : const <RemoteSessionSummary>[];
    final bool hasQuery = _query.isNotEmpty;

    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(title: '搜索会话', leading: AppTopBarButton.back(context)),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.sm,
              AppSpacing.pageMargin,
              AppSpacing.sm,
            ),
            child: RemoteSearchField(
              key: const ValueKey<String>('remote.search.field'),
              controller: _queryController,
              hint: '搜索会话标题或内容',
              autofocus: true,
              onChanged: _onQueryChanged,
              onSubmitted: _onQueryChanged,
            ),
          ),
          if (!valid) const _SearchNoteLine(text: '电脑连接已变化，请返回后重新搜索。'),
          if (allowed && _indexDisabled)
            _SearchNoteLine(
              text: '这台电脑未开启搜索索引，仅显示已载入会话',
              textKey: const ValueKey<String>('remote.search.index.disabled'),
            ),
          if (allowed && _searching) const _SearchNoteLine(text: '正在搜索…'),
          Expanded(
            child: !valid
                ? const SizedBox.shrink()
                : !allowed
                ? AppEmptyState(
                    icon: AppIcons.searchEmpty,
                    title: '这台电脑不再允许搜索',
                    description: _checkingAccess
                        ? '正在重新检查授权…'
                        : hasQuery
                        ? '旧结果已隐藏。核对电脑授权后，可以重新检查。'
                        : '旧结果已隐藏。输入关键词后再重新检查。',
                    primaryActionLabel: '重新检查',
                    primaryActionKey: const ValueKey('remote.search.recheck'),
                    onPrimaryAction: _canCheckAccess ? _checkAccess : null,
                  )
                : _hasQueryResults(sessions: sessions, hasQuery: hasQuery)
                ? _buildList(sessions: sessions)
                : _buildEmpty(hasQuery: hasQuery),
          ),
        ],
      ),
    );
  }

  bool _hasQueryResults({
    required List<RemoteSessionSummary> sessions,
    required bool hasQuery,
  }) {
    if (sessions.isNotEmpty) {
      return true;
    }
    return hasQuery && _searching;
  }

  Widget _buildEmpty({required bool hasQuery}) {
    if (hasQuery) {
      return const AppEmptyState(
        icon: AppIcons.searchEmpty,
        title: '没有找到匹配的会话',
        description: '换个关键词试试。',
      );
    }
    return const AppEmptyState(
      icon: AppIcons.messages,
      title: '这台电脑还没有会话',
      description: '回到工作台新建一条，就会出现在这里。',
    );
  }

  Widget _buildList({required List<RemoteSessionSummary> sessions}) {
    final int generation = _access.generation;
    final int seq = _requestSeq;
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.xs,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      itemCount: sessions.length + (_hasMore ? 1 : 0),
      separatorBuilder: (_, _) => const RemoteDivider(),
      itemBuilder: (BuildContext context, int index) {
        if (index >= sessions.length) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: _SearchNoteLine(text: '还有更多结果，请细化关键词'),
          );
        }
        final RemoteSessionSummary session = sessions[index];
        return _SearchResultRow(
          session: session,
          onTap: () => _selectSession(session.sessionId, generation, seq),
        );
      },
    );
  }
}

/// 一行说明文字（降级提示 / 检索中 / 结果过多提示）。
class _SearchNoteLine extends StatelessWidget {
  const _SearchNoteLine({required this.text, this.textKey});

  final String text;
  final Key? textKey;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.none,
        AppSpacing.pageMargin,
        AppSpacing.sm,
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          text,
          key: textKey,
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            color: tokens.textSecondary,
          ),
        ),
      ),
    );
  }
}

/// 搜索结果最多展示两行标题、来源会话和两行摘要。
class _SearchResultRow extends StatelessWidget {
  const _SearchResultRow({required this.session, required this.onTap});

  final RemoteSessionSummary session;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final type = RemoteEditorialTokens(context.tokenColors);
    final String snippet = (session.snippet ?? '').trim();
    final String parentLabel = session.isDispatchedChild
        ? ((session.parentTitle ?? '').trim().isNotEmpty
              ? session.parentTitle!.trim()
              : (session.dispatchedParentId!.length <= 8
                    ? session.dispatchedParentId!
                    : session.dispatchedParentId!.substring(0, 8)))
        : '';
    return RemotePaperItem(
      onTap: onTap,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            session.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: type.heading,
          ),
          if (parentLabel.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.hairline),
            Text(
              '来自《$parentLabel》',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: type.note,
            ),
          ],
          if (snippet.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              snippet,
              maxLines: _snippetMaxLines,
              overflow: TextOverflow.ellipsis,
              style: type.note,
            ),
          ],
        ],
      ),
    );
  }
}
