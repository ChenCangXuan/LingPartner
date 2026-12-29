import '../../../desktop/executors/execution_view_contract.dart';

enum TimelineApplyResult {
  applied,
  updated,
  duplicate,
  stale,
  conflict,
  rejected,
  revoked,
}

final class ThreadTimelineSnapshot {
  ThreadTimelineSnapshot({
    required this.thread,
    required List<TimelineItem> items,
    required List<ActionOption> actions,
  }) : items = List<TimelineItem>.unmodifiable(items),
       actions = List<ActionOption>.unmodifiable(actions);

  final ThreadView? thread;
  final List<TimelineItem> items;
  final List<ActionOption> actions;
}

final class ExecutionViewTimeline {
  final Map<ExecutionSourceRef, ThreadView> _threads =
      <ExecutionSourceRef, ThreadView>{};
  final Map<_BaseScope, Set<String>> _retiredEpochsByBase =
      <_BaseScope, Set<String>>{};
  final Set<ExecutionSourceRef> _revokedSources = <ExecutionSourceRef>{};
  final Set<_IdentityScope> _revokedIdentities = <_IdentityScope>{};
  final Set<_BaseScope> _revokedThreads = <_BaseScope>{};
  final Map<_ItemKey, TimelineItem> _items = <_ItemKey, TimelineItem>{};
  final Map<_ItemKey, int> _insertionOrder = <_ItemKey, int>{};
  final Map<_ItemKey, Set<String>> _bodyRefsByItem = <_ItemKey, Set<String>>{};
  int _nextInsertion = 0;

  TimelineApplyResult applyItem(TimelineItem item) {
    if (!item.source.connectionCurrent || item.item.trim().isEmpty) {
      return TimelineApplyResult.rejected;
    }
    final base = _BaseScope.of(item.source);
    if (_isRevoked(item.source)) {
      return TimelineApplyResult.revoked;
    }
    if (_retiredEpochsByBase[base]?.contains(item.source.epoch) == true) {
      return TimelineApplyResult.rejected;
    }
    _purgeOtherEpochs(base, item.source.epoch);

    final normalized = _normalizeItem(item);
    final key = _ItemKey.of(normalized);
    final bodyRef = normalized.bodyRef;
    if (bodyRef != null) {
      _bodyRefsByItem.putIfAbsent(key, () => <String>{}).add(bodyRef);
    }
    final existing = _items[key];
    if (existing == null) {
      _items[key] = normalized;
      _insertionOrder[key] = _nextInsertion++;
      return TimelineApplyResult.applied;
    }

    final decision = _decide(existing, normalized);
    if (decision == TimelineApplyResult.updated) {
      _items[key] = normalized;
    }
    return decision;
  }

  bool putThread(ThreadView thread) {
    final source = thread.source;
    if (_isRevoked(source) || !_present(source.thread)) {
      return false;
    }
    final base = _BaseScope.of(source);
    if (_retiredEpochsByBase[base]?.contains(source.epoch) == true) {
      return false;
    }
    if (!source.connectionCurrent) {
      if (thread.freshness != ExecutionFreshness.stale) return false;
      if (_isRevocationReason(thread.unavailableReason)) {
        revokeSource(source);
        return false;
      }
      _threads[source] = _sanitizeThread(thread);
      return true;
    }
    _purgeOtherEpochs(base, source.epoch);
    _threads[source] = _sanitizeThread(thread);
    return true;
  }

  ThreadTimelineSnapshot snapshot(ExecutionSourceRef source) {
    if (_isRevoked(source) ||
        _retiredEpochsByBase[_BaseScope.of(source)]?.contains(source.epoch) ==
            true) {
      return ThreadTimelineSnapshot(
        thread: null,
        items: const <TimelineItem>[],
        actions: const <ActionOption>[],
      );
    }
    final thread = _threads[source];
    final keys =
        _items.keys.where((key) => key.source == source).toList(growable: false)
          ..sort((left, right) => _compareKeys(left, right));
    final items = <TimelineItem>[
      for (final key in keys) _sanitizeItem(_items[key]!, thread, source),
    ];
    final actions = <ActionOption>[for (final item in items) ...item.actions];
    return ThreadTimelineSnapshot(
      thread: thread == null ? null : _sanitizeThread(thread),
      items: items,
      actions: actions,
    );
  }

  List<TimelineItem> itemsFor(ExecutionSourceRef source) =>
      snapshot(source).items;

  List<ActionOption> actionsFor(ExecutionSourceRef source) =>
      snapshot(source).actions;

  List<String> revokeSource(
    ExecutionSourceRef source, {
    bool allThreads = true,
  }) {
    final removedRefs = <String>[];
    if (allThreads) {
      _revokedIdentities.add(_IdentityScope.of(source));
    } else {
      _revokedThreads.add(_BaseScope.of(source));
    }
    for (final entry in _items.entries.toList(growable: false)) {
      final candidate = entry.key.source;
      final matches = allThreads
          ? _IdentityScope.of(candidate) == _IdentityScope.of(source)
          : _BaseScope.of(candidate) == _BaseScope.of(source);
      if (!matches) continue;
      final refs = _bodyRefsByItem.remove(entry.key);
      if (refs != null) removedRefs.addAll(refs);
      _items.remove(entry.key);
      _insertionOrder.remove(entry.key);
      _retiredEpochsByBase
          .putIfAbsent(_BaseScope.of(candidate), () => <String>{})
          .add(candidate.epoch);
      _revokedSources.add(candidate);
    }
    for (final candidate in _threads.keys.toList(growable: false)) {
      final matches = allThreads
          ? _IdentityScope.of(candidate) == _IdentityScope.of(source)
          : _BaseScope.of(candidate) == _BaseScope.of(source);
      if (matches) {
        _threads.remove(candidate);
        _retiredEpochsByBase
            .putIfAbsent(_BaseScope.of(candidate), () => <String>{})
            .add(candidate.epoch);
        _revokedSources.add(candidate);
      }
    }
    _retiredEpochsByBase
        .putIfAbsent(_BaseScope.of(source), () => <String>{})
        .add(source.epoch);
    _revokedSources.add(source);
    return removedRefs;
  }

  void _purgeOtherEpochs(_BaseScope base, String epoch) {
    final retired = _retiredEpochsByBase.putIfAbsent(base, () => <String>{});
    final staleSources = <ExecutionSourceRef>{
      for (final source in _items.keys.map((key) => key.source))
        if (_BaseScope.of(source) == base && source.epoch != epoch) source,
      for (final source in _threads.keys)
        if (_BaseScope.of(source) == base && source.epoch != epoch) source,
    };
    for (final stale in staleSources) {
      _items.removeWhere((key, _) => key.source == stale);
      _insertionOrder.removeWhere((key, _) => key.source == stale);
      _bodyRefsByItem.removeWhere((key, _) => key.source == stale);
      _threads.remove(stale);
      retired.add(stale.epoch);
      _revokedSources.add(stale);
    }
  }

  TimelineItem _normalizeItem(TimelineItem item) {
    final validActions = <ActionOption>[
      for (final option in item.actions)
        if (option.target == item.source)
          option.canExecute ? option.copyWith(canExecute: false) : option,
    ];
    return item.copyWith(
      capabilities: TimelineCapabilities(
        canOpenBody: item.bodyRef != null && item.capabilities.canOpenBody,
        canExpand: false,
        canAct: false,
      ),
      actions: validActions,
    );
  }

  ThreadView _sanitizeThread(ThreadView thread) {
    final capabilities = _runtimeCapabilities(thread);
    final requests = <ActionOption>[
      for (final option in thread.currentRequests)
        if (option.target == thread.source)
          _sanitizeAction(
            option,
            option.expectedTurn,
            live: thread.isLive,
            capability: capabilities.stateFor(option.requiredCapability),
          ),
    ];
    return thread.withRuntime(
      currentRequests: requests,
      capabilities: capabilities,
    );
  }

  TimelineItem _sanitizeItem(
    TimelineItem item,
    ThreadView? thread,
    ExecutionSourceRef source,
  ) {
    final actions = <ActionOption>[
      for (final option in item.actions)
        if (option.target == source)
          _sanitizeAction(
            option,
            item.turn,
            live: thread?.isLive ?? false,
            capability: thread?.capabilities.stateFor(
              option.requiredCapability,
            ),
          ),
    ];
    return item.copyWith(
      capabilities: TimelineCapabilities(
        canOpenBody: item.bodyRef != null && item.capabilities.canOpenBody,
        canExpand: false,
        canAct: false,
      ),
      actions: actions,
    );
  }

  ActionOption _sanitizeAction(
    ActionOption option,
    String? turn, {
    required bool live,
    CapabilityState? capability,
  }) {
    if (option.expectedTurn != null && option.expectedTurn != turn) {
      return option.copyWith(
        state: ActionState.unavailable,
        reason: '目标回合不匹配',
        canExecute: false,
      );
    }
    if (option.state == ActionState.available &&
        (!live || capability != CapabilityState.available)) {
      return option.copyWith(
        state: ActionState.unavailable,
        reason: '当前连接没有可用权限',
        canExecute: false,
      );
    }
    return option.copyWith(canExecute: false);
  }

  ThreadCapabilities _runtimeCapabilities(ThreadView thread) {
    if (thread.isLive) return thread.capabilities;
    const unavailable = CapabilityState.unavailable;
    return ThreadCapabilities(
      read: thread.freshness == ExecutionFreshness.stale
          ? thread.capabilities.read
          : unavailable,
      follow: unavailable,
      answerApproval: unavailable,
      answerQuestion: unavailable,
      sendPrompt: unavailable,
      queuePrompt: unavailable,
      editQueue: unavailable,
      steerCurrentTurn: unavailable,
      cancelWholeSession: unavailable,
      stopCurrentTurn: unavailable,
    );
  }

  TimelineApplyResult _decide(TimelineItem existing, TimelineItem incoming) {
    final sameContent = existing.contentDigest == incoming.contentDigest;
    final oldVersion = existing.version;
    final newVersion = incoming.version;
    if (sameContent) {
      if (oldVersion == null && newVersion != null) {
        return TimelineApplyResult.updated;
      }
      if (oldVersion != null && newVersion != null && newVersion > oldVersion) {
        return TimelineApplyResult.updated;
      }
      return TimelineApplyResult.duplicate;
    }
    if (oldVersion != null && newVersion != null) {
      if (newVersion > oldVersion) return TimelineApplyResult.updated;
      if (newVersion < oldVersion) return TimelineApplyResult.stale;
      return TimelineApplyResult.conflict;
    }

    final oldOrder = existing.order;
    final newOrder = incoming.order;
    if (oldOrder != null && newOrder != null) {
      if (newOrder > oldOrder) return TimelineApplyResult.updated;
      if (newOrder < oldOrder) return TimelineApplyResult.stale;
      return TimelineApplyResult.conflict;
    }

    if (_isTerminal(incoming.status) &&
        !_isTerminal(existing.status) &&
        oldVersion == null &&
        newVersion == null &&
        existing.order == null &&
        incoming.order != null) {
      return TimelineApplyResult.updated;
    }
    if (_isTerminal(existing.status) && !_isTerminal(incoming.status)) {
      return TimelineApplyResult.stale;
    }
    return TimelineApplyResult.conflict;
  }

  bool _isRevoked(ExecutionSourceRef source) =>
      _revokedSources.contains(source) ||
      _revokedIdentities.contains(_IdentityScope.of(source)) ||
      _revokedThreads.contains(_BaseScope.of(source));

  static bool _isRevocationReason(String? reason) =>
      reason == 'authorization-revoked' || reason == 'unauthorized';

  static bool _present(String value) => value.trim().isNotEmpty;

  int _compareKeys(_ItemKey left, _ItemKey right) {
    final leftItem = _items[left]!;
    final rightItem = _items[right]!;
    final leftOrder = leftItem.order;
    final rightOrder = rightItem.order;
    if (leftOrder != null && rightOrder != null && leftOrder != rightOrder) {
      return leftOrder.compareTo(rightOrder);
    }
    return (_insertionOrder[left] ?? 0).compareTo(_insertionOrder[right] ?? 0);
  }

  bool _isTerminal(TimelineStatus status) => const <TimelineStatus>{
    TimelineStatus.succeeded,
    TimelineStatus.failed,
    TimelineStatus.rejected,
    TimelineStatus.cancelled,
    TimelineStatus.completed,
    TimelineStatus.interrupted,
  }.contains(status);
}

final class _ItemKey {
  const _ItemKey(this.source, this.turn, this.item);

  factory _ItemKey.of(TimelineItem item) =>
      _ItemKey(item.source, item.turn, item.item);

  final ExecutionSourceRef source;
  final String? turn;
  final String item;

  @override
  bool operator ==(Object other) =>
      other is _ItemKey &&
      source == other.source &&
      turn == other.turn &&
      item == other.item;

  @override
  int get hashCode => Object.hash(source, turn, item);
}

final class _BaseScope {
  const _BaseScope(this.provider, this.service, this.identity, this.thread);

  factory _BaseScope.of(ExecutionSourceRef source) => _BaseScope(
    source.provider,
    source.service,
    source.identity,
    source.thread,
  );

  final ExecutionProvider provider;
  final String service;
  final String identity;
  final String thread;

  @override
  bool operator ==(Object other) =>
      other is _BaseScope &&
      provider == other.provider &&
      service == other.service &&
      identity == other.identity &&
      thread == other.thread;

  @override
  int get hashCode => Object.hash(provider, service, identity, thread);
}

final class _IdentityScope {
  const _IdentityScope(this.provider, this.service, this.identity);

  factory _IdentityScope.of(ExecutionSourceRef source) =>
      _IdentityScope(source.provider, source.service, source.identity);

  final ExecutionProvider provider;
  final String service;
  final String identity;

  @override
  bool operator ==(Object other) =>
      other is _IdentityScope &&
      provider == other.provider &&
      service == other.service &&
      identity == other.identity;

  @override
  int get hashCode => Object.hash(provider, service, identity);
}
