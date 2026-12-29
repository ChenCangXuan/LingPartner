part of 'report_inbox_feed.dart';

/// 已提交报告通知的作用域内待发表。
///
/// 这里只保存轻量通知结果与数据库实例令牌，不长期持有数据层对象，也不复制
/// 报告正文到持久层。
abstract final class _ReportInboxRegistry {
  static final Expando<Object> _dataScopes =
      Expando<Object>('report_inbox_data_scope');
  static final Expando<WeakReference<PartnerDatabase>> _databases =
      Expando<WeakReference<PartnerDatabase>>(
        'report_inbox_data_scope_database',
      );
  static final Finalizer<Object> _dataScopeFinalizer = Finalizer<Object>((
    Object token,
  ) {
    _ownedPending.removeWhere(
      (_OwnedReportKey key, _) => identical(key.scope, token),
    );
  });
  static final Object _unscopedDataScope = Object();
  static final Map<_OwnedReportKey, IngestResult> _ownedPending =
      <_OwnedReportKey, IngestResult>{};

  static Object dataScopeOf(PartnerDatabase database) {
    final Object? existing = _dataScopes[database];
    if (existing != null) return existing;
    final Object token = _DataScopeToken();
    _dataScopes[database] = token;
    _databases[token] = WeakReference<PartnerDatabase>(database);
    _dataScopeFinalizer.attach(database, token, detach: token);
    return token;
  }

  static PartnerDatabase? databaseOfScope(Object? scope) =>
      scope == null ? null : _databases[scope]?.target;

  static int get pendingCount => _ownedPending.length;

  static void clear() => _ownedPending.clear();

  static Object scopeOf(ReportInboxFeed feed) =>
      feed.dataScope ?? _unscopedDataScope;

  static bool hasOwnership(IngestResult result) {
    final String host = result.reportHostId?.trim() ?? '';
    final String persona = result.reportPersonaKey?.trim() ?? '';
    return host.isNotEmpty && persona.isNotEmpty;
  }

  static bool hasAnyOwnership(IngestResult result) =>
      (result.reportHostId?.trim().isNotEmpty ?? false) ||
      (result.reportPersonaKey?.trim().isNotEmpty ?? false);

  static _OwnedReportKey? keyOf(IngestResult result) =>
      hasOwnership(result)
      ? _OwnedReportKey(
          _unscopedDataScope,
          result.reportHostId!.trim(),
          result.reportPersonaKey!.trim(),
          result.entryId,
        )
      : null;

  static void stage(
    Iterable<IngestResult> results, {
    Object? dataScope,
  }) {
    for (final IngestResult result in results) {
      final _OwnedReportKey? key = keyOf(result);
      if (key == null) continue;
      final Object scope = dataScope ?? _unscopedDataScope;
      _ownedPending[
          _OwnedReportKey(scope, key.host, key.persona, key.entryId)] = result;
    }
  }

  static Future<int> absorbOwned(
    List<IngestResult> results, {
    Object? dataScope,
    Future<IngestResult?> Function(IngestResult result)? ownershipOf,
  }) async {
    if (results.isEmpty) return 0;
    for (final IngestResult result in results) {
      final IngestResult? owned = await _resolveMissingOwnership(
        result,
        ownershipOf,
      );
      if (owned == null) continue;
      stage(<IngestResult>[owned], dataScope: dataScope);
    }
    int delivered = 0;
    for (final ReportInboxFeed feed
        in List<ReportInboxFeed>.of(ReportInboxFeed._shared.values)) {
      final Object scope = scopeOf(feed);
      final bool hasOwnedForPersona = _ownedPending.entries.any(
        (MapEntry<_OwnedReportKey, IngestResult> entry) =>
            identical(entry.key.scope, scope) &&
            entry.value.reportPersonaKey?.trim() == feed.personaKey,
      );
      if (!hasOwnedForPersona || feed._ticking) continue;
      delivered += await feed.tick();
    }
    return delivered;
  }

  static ReportInboxFeed ensureStarted({
    required String personaKey,
    required Future<List<IngestResult>> Function() drain,
    required AttentionInbox inbox,
    Object? dataScope,
    Future<IngestResult?> Function(IngestResult result)? ownershipOf,
    Future<List<IngestResult>> Function(Set<String> sessionIds)? drainSessions,
    bool Function(String sessionId, int reportSeq)? isReportHandled,
    Future<String?> Function(String assignmentId)? reportStateOf,
    Future<String?> Function(String ownerSessionId)? sourceLabelOf,
    bool Function(String ownerSessionId)? isUserForeground,
    bool Function()? linkConnected,
    DateTime? Function()? disconnectedAt,
    void Function()? clearDisconnectedAt,
    Future<RouterModelClient?> Function()? modelClientOf,
    void Function()? onReconnectWindow,
    Future<void> Function()? onReconnectWindowAsync,
    Duration? staleUnmanagedCutoff,
    bool dropUnmanaged = false,
    StewardDecision Function(String sessionId, {required bool terminal})?
    stewardGate,
    StewardUndeliveredReplay? undelivered,
    StewardTurnGate? turnGate,
    DateTime Function()? clock,
    Duration interval = kDefaultReportFeedInterval,
    bool replace = false,
  }) {
    final ReportInboxFeed? existing = ReportInboxFeed._shared[personaKey];
    if (existing != null) {
      final bool sameDataScope =
          identical(existing.dataScope, dataScope) ||
          (existing.dataScope == null && dataScope == null);
      if (!replace && sameDataScope) {
        existing.bindOwnership(ownershipOf);
        existing.bindDeliveryGate(
          turnGate: turnGate,
          stewardGate: stewardGate,
          undelivered: undelivered,
        );
        existing.start();
        return existing;
      }
      existing.stop();
      ReportInboxFeed._shared.remove(personaKey);
    }
    return ReportInboxFeed._shared[personaKey] = ReportInboxFeed(
      personaKey: personaKey,
      dataScope: dataScope,
      ownershipOf: ownershipOf,
      drain: drain,
      drainSessions: drainSessions,
      isReportHandled: isReportHandled,
      inbox: inbox,
      reportStateOf: reportStateOf,
      sourceLabelOf: sourceLabelOf,
      isUserForeground: isUserForeground,
      linkConnected: linkConnected,
      disconnectedAt: disconnectedAt,
      clearDisconnectedAt: clearDisconnectedAt,
      modelClientOf: modelClientOf,
      onReconnectWindow: onReconnectWindow,
      onReconnectWindowAsync: onReconnectWindowAsync,
      staleUnmanagedCutoff: staleUnmanagedCutoff,
      dropUnmanaged: dropUnmanaged,
      stewardGate: stewardGate,
      undelivered: undelivered,
      turnGate: turnGate,
      clock: clock,
      interval: interval,
    )..start();
  }
}

extension _ReportInboxOwnershipOps on ReportInboxFeed {
  Object get _effectiveDataScope => _ReportInboxRegistry.scopeOf(this);

  Future<List<IngestResult>> _stageDrainedResults(
    Iterable<IngestResult> results,
  ) async {
    final List<IngestResult> unowned = <IngestResult>[];
    for (final IngestResult result in results) {
      if (!_ReportInboxRegistry.hasOwnership(result)) {
        if (!_ReportInboxRegistry.hasAnyOwnership(result)) {
          unowned.add(result);
        } else {
          final IngestResult? owned = await _resolveMissingOwnership(
            result,
            ownershipOf,
          );
          if (owned != null) {
            _stageOwned(owned);
          }
        }
        continue;
      }
      _stageOwned(result);
    }
    return unowned;
  }

  void _stageOwned(IngestResult result) {
    final _OwnedReportKey key = _ReportInboxRegistry.keyOf(result)!;
    _ReportInboxRegistry._ownedPending[
        _OwnedReportKey(
          _effectiveDataScope,
          key.host,
          key.persona,
          key.entryId,
        )] =
        result;
  }

  Future<List<IngestResult>> _claimOwned(DeliverySnapshot? snapshot) async {
    final String? currentHost = snapshot != null && snapshot.usable
        ? snapshot.hostId.trim()
        : null;
    if (currentHost == null || currentHost.isEmpty) {
      return const <IngestResult>[];
    }
    final Object scope = _effectiveDataScope;
    final List<IngestResult> claimed = <IngestResult>[];
    final Future<IngestResult?> Function(IngestResult)? resolve = ownershipOf;
    for (final MapEntry<_OwnedReportKey, IngestResult> entry
        in List<MapEntry<_OwnedReportKey, IngestResult>>.of(
          _ReportInboxRegistry._ownedPending.entries,
        )) {
      if (!identical(entry.key.scope, scope)) continue;
      IngestResult result = entry.value;
      if (resolve != null) {
        final IngestResult? resolved =
            await _revalidateOwnership(result, resolve);
        if (resolved == null) continue;
        result = resolved;
      }
      if ((result.reportHostId?.trim() ?? '') == currentHost &&
          (result.reportPersonaKey?.trim() ?? '') == personaKey) {
        final _OwnedReportKey? key = _ReportInboxRegistry.keyOf(result);
        if (key == null) continue;
        _ReportInboxRegistry._ownedPending.remove(
          _OwnedReportKey(
            scope,
            entry.key.host,
            entry.key.persona,
            entry.key.entryId,
          ),
        );
        _ReportInboxRegistry._ownedPending[
            _OwnedReportKey(scope, key.host, key.persona, key.entryId)] =
            result;
        claimed.add(result);
      }
    }
    return claimed;
  }

  void _resolveOwned(IngestResult result) {
    final _OwnedReportKey? key = _ReportInboxRegistry.keyOf(result);
    if (key == null) return;
    _ReportInboxRegistry._ownedPending.remove(
      _OwnedReportKey(
        _effectiveDataScope,
        key.host,
        key.persona,
        key.entryId,
      ),
    );
  }
}

Future<int> _absorbIntoFeed(
  ReportInboxFeed feed,
  List<IngestResult> results,
) async {
  if (results.isEmpty) return 0;
  for (final IngestResult result in results) {
    final IngestResult? owned = await _resolveMissingOwnership(
      result,
      feed.ownershipOf,
    );
    if (owned != null) {
      feed._stageOwned(owned);
    } else if (!_ReportInboxRegistry.hasAnyOwnership(result)) {
      feed._pendingAbsorbed.add(result);
    }
  }
  return feed._ticking ? 0 : feed.tick();
}

Future<IngestResult?> _resolveMissingOwnership(
  IngestResult result,
  Future<IngestResult?> Function(IngestResult result)? ownershipOf,
) async {
  if (_ReportInboxRegistry.hasOwnership(result)) return result;
  if (!_ReportInboxRegistry.hasAnyOwnership(result) || ownershipOf == null) {
    return null;
  }
  try {
    final IngestResult? resolved = await ownershipOf(result);
    return _sameOwnershipSource(result, resolved) ? resolved : null;
  } catch (_) {
    return null;
  }
}

Future<IngestResult?> _revalidateOwnership(
  IngestResult result,
  Future<IngestResult?> Function(IngestResult result) ownershipOf,
) async {
  try {
    final IngestResult? resolved = await ownershipOf(result);
    return _sameOwnershipSource(result, resolved) ? resolved : null;
  } catch (_) {
    return null;
  }
}

bool _sameOwnershipSource(IngestResult original, IngestResult? resolved) {
  if (resolved == null ||
      !_ReportInboxRegistry.hasOwnership(resolved) ||
      original.entryId != resolved.entryId) {
    return false;
  }
  final String originalHost = original.reportHostId?.trim() ?? '';
  final String originalPersona = original.reportPersonaKey?.trim() ?? '';
  return (originalHost.isEmpty ||
          originalHost == resolved.reportHostId?.trim()) &&
      (originalPersona.isEmpty ||
          originalPersona == resolved.reportPersonaKey?.trim());
}

final class _OwnedReportKey {
  const _OwnedReportKey(
    this.scope,
    this.host,
    this.persona,
    this.entryId,
  );

  final Object scope;
  final String host;
  final String persona;
  final String entryId;

  @override
  bool operator ==(Object other) =>
      other is _OwnedReportKey &&
      identical(scope, other.scope) &&
      host == other.host &&
      persona == other.persona &&
      entryId == other.entryId;

  @override
  int get hashCode => Object.hash(
    identityHashCode(scope),
    host,
    persona,
    entryId,
  );
}

final class _DataScopeToken {}
