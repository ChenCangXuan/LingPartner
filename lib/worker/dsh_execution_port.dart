/// DSH native execution lookup over follow snapshots, session lists and
/// delivery receipts.
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';

import 'execution_port.dart';

class DshExecutionPort implements ExecutionPort {
  DshExecutionPort({
    required this.watch,
    this.listSessions,
    this.timeout = const Duration(seconds: 3),
  });

  factory DshExecutionPort.fromClient(DshClient client) =>
      DshExecutionPort(watch: client.watch, listSessions: client.listSessions);

  factory DshExecutionPort.dynamicClient(DshClient? Function() clientOf) =>
      DshExecutionPort(
        watch: (String sessionId) {
          final DshClient? live = clientOf();
          if (live == null) throw StateError('host-unreachable');
          return live.watch(sessionId);
        },
        listSessions: () {
          final DshClient? live = clientOf();
          if (live == null) throw StateError('host-unreachable');
          return live.listSessions();
        },
      );

  final Stream<DshEvent> Function(String sessionId) watch;
  final Future<List<SessionSummary>> Function()? listSessions;
  final Duration timeout;

  @override
  Future<LookupResult> lookup(ActionKey action) async {
    if (action.hasUncertainDelivery) {
      return const LookupResult.indeterminate('delivery-uncertain');
    }
    // 换壳后行可能仍指向旧壳（唯一索引冲突时只记交接指向），新壳同样在跑。
    // 只读旧壳会把「新壳正在跑」判成已停，所以每一个壳都要核对。
    final List<String> shells = _shellsOf(action);
    final List<SessionSnapshotEvent> snapshots = <SessionSnapshotEvent>[];
    for (final String shell in shells) {
      final SessionSnapshotEvent? shellSnapshot = await _readSnapshot(shell);
      if (shellSnapshot == null) {
        return const LookupResult.indeterminate('snapshot-unavailable');
      }
      snapshots.add(shellSnapshot);
    }

    final List<bool?> rootFlags = <bool?>[
      for (final SessionSnapshotEvent shellSnapshot in snapshots)
        _rootRunning(shellSnapshot),
    ];
    final bool? rootRunning = _anyOf(rootFlags);
    final bool? queueEmpty = _allOf(<bool?>[
      for (final SessionSnapshotEvent shellSnapshot in snapshots)
        _queueEmpty(shellSnapshot.projections),
    ]);
    final bool? toolsRunning = _anyOf(<bool?>[
      for (int i = 0; i < snapshots.length; i++)
        _toolsRunning(snapshots[i], rootFlags[i]),
    ]);
    final ({
      bool? running,
      List<String> activeIds,
      List<String> verifiedActiveIds,
    })
    children = await _childrenState(snapshots, action);
    final Set<String> wanted = action.requestIds
        .map((String id) => id.trim())
        .where((String id) => id.isNotEmpty)
        .toSet();
    final bool traceFound =
        wanted.isNotEmpty &&
        snapshots.any(
          (SessionSnapshotEvent shellSnapshot) => shellSnapshot.events.any(
            (SessionLogEvent event) =>
                event is UserMessageEvent &&
                wanted.contains(event.requestId?.trim()),
          ),
        );

    if (rootRunning == true) {
      return LookupResult(
        verdict: LookupVerdict.stillActive,
        reason: 'root-running',
        rootRunning: true,
        queueEmpty: queueEmpty,
        toolsRunning: toolsRunning,
        childrenRunning: children.running,
        requestTraceFound: traceFound,
        activeChildSessionIds: children.activeIds,
        verifiedActiveChildSessionIds: children.verifiedActiveIds,
      );
    }
    if (queueEmpty == false) {
      return LookupResult(
        verdict: LookupVerdict.stillActive,
        reason: 'queue-not-empty',
        rootRunning: rootRunning,
        queueEmpty: false,
        toolsRunning: toolsRunning,
        childrenRunning: children.running,
        requestTraceFound: traceFound,
        activeChildSessionIds: children.activeIds,
        verifiedActiveChildSessionIds: children.verifiedActiveIds,
      );
    }
    if (toolsRunning == true) {
      return LookupResult(
        verdict: LookupVerdict.stillActive,
        reason: 'tool-active',
        rootRunning: rootRunning,
        queueEmpty: queueEmpty,
        toolsRunning: true,
        childrenRunning: children.running,
        requestTraceFound: traceFound,
        activeChildSessionIds: children.activeIds,
        verifiedActiveChildSessionIds: children.verifiedActiveIds,
      );
    }
    if (children.running == true) {
      return LookupResult(
        verdict: LookupVerdict.stillActive,
        reason: 'child-running',
        rootRunning: rootRunning,
        queueEmpty: queueEmpty,
        toolsRunning: toolsRunning,
        childrenRunning: true,
        requestTraceFound: traceFound,
        activeChildSessionIds: children.activeIds,
        verifiedActiveChildSessionIds: children.verifiedActiveIds,
      );
    }
    if (rootRunning == false &&
        queueEmpty == true &&
        toolsRunning == false &&
        children.running == false) {
      return LookupResult(
        verdict: LookupVerdict.provenStopped,
        reason: 'native-idle',
        rootRunning: false,
        queueEmpty: true,
        toolsRunning: false,
        childrenRunning: false,
        requestTraceFound: traceFound,
      );
    }
    return LookupResult(
      verdict: LookupVerdict.indeterminate,
      reason: rootRunning == null
          ? 'root-unknown'
          : queueEmpty == null
          ? 'queue-unknown'
          : toolsRunning == null
          ? 'tools-unknown'
          : 'children-unknown',
      rootRunning: rootRunning,
      queueEmpty: queueEmpty,
      toolsRunning: toolsRunning,
      childrenRunning: children.running,
      requestTraceFound: traceFound,
      activeChildSessionIds: children.activeIds,
      verifiedActiveChildSessionIds: children.verifiedActiveIds,
    );
  }

  Future<SessionSnapshotEvent?> _readSnapshot(String sessionId) async {
    final Completer<SessionSnapshotEvent?> done =
        Completer<SessionSnapshotEvent?>();
    StreamSubscription<DshEvent>? sub;
    final Timer timer = Timer(timeout, () {
      if (!done.isCompleted) done.complete(null);
    });
    try {
      sub = watch(sessionId).listen(
        (DshEvent event) {
          if (event is SessionSnapshotEvent && !done.isCompleted) {
            done.complete(event);
          }
        },
        onError: (Object _) {
          if (!done.isCompleted) done.complete(null);
        },
        onDone: () {
          if (!done.isCompleted) done.complete(null);
        },
        cancelOnError: false,
      );
      return await done.future;
    } catch (_) {
      return null;
    } finally {
      timer.cancel();
      await sub?.cancel();
    }
  }

  /// 本次核对的全部壳：主壳在前，换壳目标（若不同）在后。
  static List<String> _shellsOf(ActionKey action) {
    final String root = action.sessionId.trim();
    final String? handoff = action.handoffSessionId?.trim();
    return <String>[
      root,
      if (handoff != null && handoff.isNotEmpty && handoff != root) handoff,
    ];
  }

  /// 任一壳为真即为真；全部为假才是假；出现过未知而没有真则保留未知。
  static bool? _anyOf(List<bool?> values) {
    bool? result = false;
    for (final bool? value in values) {
      if (value == true) return true;
      if (value == null) result = null;
    }
    return result;
  }

  /// 空闲类判据必须每个壳都成立才算成立。
  static bool? _allOf(List<bool?> values) {
    bool? result = true;
    for (final bool? value in values) {
      if (value == false) return false;
      if (value == null) result = null;
    }
    return result;
  }

  static bool? _rootRunning(SessionSnapshotEvent snapshot) {
    if (snapshot.activeAttempt != null) return true;
    for (int i = snapshot.events.length - 1; i >= 0; i--) {
      final SessionLogEvent event = snapshot.events[i];
      if (event is TurnEndedEvent) return false;
      if (event is TurnStartedEvent) return true;
    }
    return snapshot.hasMore ? null : false;
  }

  static bool? _queueEmpty(SessionProjections projections) {
    final Object? raw = projections.values['inbox'];
    if (raw is! Map) return null;
    final Object? nextTurn = raw['next-turn'];
    final Object? nextStep = raw['next-step'];
    if (nextTurn is! List || nextStep is! List) return null;
    return nextTurn.isEmpty && nextStep.isEmpty;
  }

  static bool? _toolsRunning(SessionSnapshotEvent snapshot, bool? rootRunning) {
    if (rootRunning == false) return false;
    if (rootRunning != true) return null;
    final Set<String> open = <String>{};
    for (final SessionLogEvent event in snapshot.events) {
      if (event is ToolCallEvent) {
        open.add(event.callId);
      } else if (event is ToolResultEvent && event.callId.isNotEmpty) {
        open.remove(event.callId);
      }
    }
    if (open.isNotEmpty) return true;
    return snapshot.hasMore ? null : false;
  }

  Future<
    ({bool? running, List<String> activeIds, List<String> verifiedActiveIds})
  >
  _childrenState(List<SessionSnapshotEvent> snapshots, ActionKey action) async {
    final List<SubagentCatalogEntry> catalog = <SubagentCatalogEntry>[
      for (final SessionSnapshotEvent snapshot in snapshots)
        if (snapshot.projections.values['subagentCatalog'] is List)
          ...SubagentCatalogEntry.listFrom(
            snapshot.projections.values['subagentCatalog'],
          ),
    ];
    final bool hasCatalog = snapshots.every(
      (SessionSnapshotEvent snapshot) =>
          snapshot.projections.values['subagentCatalog'] is List,
    );
    final List<String> catalogActive = <String>[
      for (final SubagentCatalogEntry entry in catalog)
        if (entry.running == true) entry.id,
    ];
    // 目录只列直接子会话。直接子全空闲时深层孙会话仍可能在跑，所以非空目录
    // 一律要再查一次血缘；只有「宿主明说没有任何直接子」才能直接判无子会话。
    if (hasCatalog && catalog.isEmpty) {
      return (
        running: false,
        activeIds: const <String>[],
        verifiedActiveIds: const <String>[],
      );
    }
    final listSessions = this.listSessions;
    if (listSessions == null) {
      // 目录已经点名有子会话在跑时不必再问列表；否则深层无从得知，保留未知。
      return catalogActive.isNotEmpty
          ? (
              running: true,
              activeIds: catalogActive,
              verifiedActiveIds: const <String>[],
            )
          : (
              running: null,
              activeIds: const <String>[],
              verifiedActiveIds: const <String>[],
            );
    }
    try {
      final List<SessionSummary> sessions = await listSessions();
      final Set<String> roots = <String>{..._shellsOf(action)};
      final Set<String> descendants = <String>{};
      bool added = true;
      while (added) {
        added = false;
        for (final SessionSummary session in sessions) {
          final String parent = session.parentSessionId?.trim() ?? '';
          if (parent.isEmpty) continue;
          if ((roots.contains(parent) || descendants.contains(parent)) &&
              session.sessionId.isNotEmpty &&
              descendants.add(session.sessionId)) {
            added = true;
          }
        }
      }
      final List<String> verifiedActive = <String>[
        for (final SessionSummary session in sessions)
          if (descendants.contains(session.sessionId) && session.running)
            session.sessionId,
      ];
      final List<String> active = <String>[...verifiedActive];
      for (final String id in catalogActive) {
        if (!active.contains(id)) active.add(id);
      }
      if (active.isNotEmpty) {
        return (
          running: true,
          activeIds: active,
          verifiedActiveIds: verifiedActive,
        );
      }
      final bool catalogUnknown =
          hasCatalog &&
          catalog.any(
            (SubagentCatalogEntry entry) =>
                entry.running == null &&
                !sessions.any(
                  (SessionSummary session) => session.sessionId == entry.id,
                ),
          );
      // 目录非空却查不到任何血缘（列表被截断或不含这些子会话）时，深层是否
      // 还在跑无从得知：保留未知，不把「没查到」当成「没有在跑」。
      final bool lineageBlind =
          hasCatalog &&
          catalog.isNotEmpty &&
          sessions.every(
            (SessionSummary session) =>
                !roots.contains(session.sessionId) &&
                !descendants.contains(session.sessionId),
          );
      return (
        running: catalogUnknown || lineageBlind ? null : false,
        activeIds: const <String>[],
        verifiedActiveIds: const <String>[],
      );
    } catch (_) {
      return (
        running: null,
        activeIds: const <String>[],
        verifiedActiveIds: const <String>[],
      );
    }
  }
}
