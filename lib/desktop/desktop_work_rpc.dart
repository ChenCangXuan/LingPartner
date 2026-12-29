import 'dart:async';
import 'dart:convert';

import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/db/work_index.dart';
import '../data/db/work_store.dart';
import '../worker/work_query.dart';
import '../worker/work_service.dart';
import 'desktop_work_heading.dart';
import 'local_rpc.dart';
import 'storage_root.dart';
import 'desktop_notes_connection.dart';

/// Background owner of the desktop work board and its explicit user intents.
///
/// Every write still goes through [LocalWorkService] and the durable
/// [PartnerWorkStore] transaction with operation receipts. Window callers only
/// send the bounded work.read/watch/intent surface validated by [LocalRpcServer].
final class DesktopWork {
  DesktopWork._({
    required PartnerDatabase database,
    required WorkScope scope,
    required this.channel,
    required this.user,
    required String device,
    required DateTime Function() clock,
  }) : _scope = scope,
       _clock = clock,
       _store = PartnerWorkStore(database, scope, device),
       _index = WorkIndex(database, scope) {
    _service = LocalWorkService(_store, clock);
  }

  factory DesktopWork.open({
    required PartnerDatabase database,
    required WorkScope scope,
    required DesktopChannel channel,
    required String user,
    required String device,
    DateTime Function()? clock,
  }) => DesktopWork._(
    database: database,
    scope: scope,
    channel: channel,
    user: user,
    device: device,
    clock: clock ?? DateTime.now,
  );

  static const Duration watchWait = Duration(seconds: 7);
  static const String ownerId = 'desktop-owner';

  final WorkScope _scope;
  final DateTime Function() _clock;
  final PartnerWorkStore _store;
  final WorkIndex _index;
  final _details = WorkDetailPages();
  final DesktopChannel channel;
  final String user;
  late final LocalWorkService _service;

  final List<Completer<void>> _waiters = <Completer<void>>[];
  int _revision = 0;
  int _active = 0;
  Completer<void>? _idle;
  bool _closed = false;
  bool _pausedNewWork = false;

  void Function(String workId)? onMutation;

  void notifyChanged(String workId) {
    if (_closed) return;
    _revision++;
    _wakeWaiters();
  }

  bool get pausedNewWork => _pausedNewWork;

  void setPausedNewWork(bool paused) {
    _pausedNewWork = paused;
  }

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (caller.user != user || caller.channel != channel) {
      throw LocalRpcError.denied;
    }
    if (method != 'work.read' && method != 'work.intent') {
      throw LocalRpcError.forbidden;
    }
    _active++;
    try {
      return method == 'work.read'
          ? await _read(caller, params)
          : await _intent(params);
    } finally {
      _active--;
      if (_active == 0) {
        _idle?.complete();
        _idle = null;
      }
    }
  }

  Future<RpcValues> watchRpc(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
    Future<void> cancelled,
  ) async {
    if (caller.user != user || caller.channel != channel) {
      throw LocalRpcError.denied;
    }
    if (method != 'work.watch') throw LocalRpcError.forbidden;
    final int cursor = params['cursor'] as int;
    if (_closed || _revision != cursor) return _board(params, watch: true);
    final Completer<void> waiter = Completer<void>();
    _waiters.add(waiter);
    Timer? timer;
    void wake() {
      if (!waiter.isCompleted) waiter.complete();
    }

    timer = Timer(watchWait, wake);
    unawaited(cancelled.then((void _) => wake()));
    try {
      await waiter.future;
    } finally {
      timer.cancel();
      _waiters.remove(waiter);
    }
    return _board(params, watch: true);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _wakeWaiters();
    if (_active != 0) await (_idle ??= Completer<void>()).future;
    _details.clear();
  }

  void _wakeWaiters() {
    final List<Completer<void>> waiters = List<Completer<void>>.of(_waiters);
    _waiters.clear();
    for (final Completer<void> waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<RpcValues> _read(LocalRpcIdentity caller, RpcValues params) async {
    final workId = params['workId'] as String?;
    if (workId == null) return _board(params);
    final cursor = params['cursor'] as int? ?? 0;
    if (cursor != 0) return _details.next(caller, workId, cursor);
    final state = await _index.read((scope: _scope, workId: workId));
    if (state == null) return {'found': false};
    final detail = _detail(state, _clock());
    // 窗口以 cursor=0 请求可分段的详情。后台直接读取要保留完整业务对象。
    return _details.first(caller, detail, paged: params.containsKey('cursor'));
  }

  Future<RpcValues> _board(RpcValues params, {bool watch = false}) async {
    // 先记下本次读取的版本，避免把查询期间才发生的变更当成已送达。
    final revision = _revision;
    final now = _clock();
    final board = projectBoard(_scope, await _index.current(), now);
    final ordered = board.open.followedBy(board.history);
    final total = board.open.length + board.history.length;
    final offset = watch ? 0 : (params['cursor'] as int? ?? 0);
    final limit = (params['limit'] as int? ?? 30).clamp(1, 200);
    final items = <RpcValues>[];
    final result = <String, Object?>{
      if (watch) 'cursor': revision else 'revision': revision,
      'asOf': now.millisecondsSinceEpoch,
      'total': total,
      'people': board.people,
      'riskOnly': board.riskOnly,
      'items': items,
    };
    var remaining = workPageBudget - utf8.encode(jsonEncode(result)).length;
    final page = ordered.skip(offset).take(limit).toList();
    final originals = await _index.firstRevisions({
      for (final state in page)
        if (state.current.rev > 1) state.key.workId,
    });
    for (final state in page) {
      final row = _summary(state, now, original: originals[state.key.workId]);
      remaining -=
          utf8.encode(jsonEncode(row)).length + (items.isEmpty ? 0 : 1);
      if (remaining < 0) {
        if (items.isEmpty) throw LocalRpcError.tooLarge;
        break;
      }
      items.add(row);
    }
    final next = offset + items.length;
    // 订阅游标只代表版本。续页从 work.read 的行偏移开始。
    if (next < total) result[watch ? 'next' : 'cursor'] = next;
    return result;
  }

  // Keep the current requirement as the edit and search source. A heading
  // supplied before the original instructions stays recognizable on revisions.
  static String? _originalTopic(WorkRevision? original) {
    final text = original?.parts['work']?.textRef.trim();
    if (text == null || text.isEmpty) return null;
    final heading = desktopWorkHeading(text);
    if (heading.contains(RegExp(r'[\r\n]'))) return null;
    return heading.length <= 32 ? heading : '${_limit(heading, 31)}…';
  }

  RpcValues _summary(WorkState state, DateTime now, {WorkRevision? original}) {
    final counts = _counts(state);
    final DateTime? due = state.progress.due;
    return <String, Object?>{
      'workId': state.key.workId,
      'title': _title(state),
      'topic': ?_originalTopic(original ?? state.history.firstOrNull),
      'version': state.version,
      'rev': state.current.rev,
      'stage': state.stage.name,
      'phase': state.progress.phase.name,
      'group': groupOf(state, now).name,
      'updatedAt': state.changedAt.millisecondsSinceEpoch,
      if (due != null) 'dueAt': due.millisecondsSinceEpoch,
      'blocked': state.progress.blocked,
      'muted': state.progress.muted,
      'stopped': state.progress.frozen,
      'questions': state.progress.questions.length,
      'pendingOperations': state.progress.operations.length,
      'requirements': state.current.parts.length,
      'missing': counts.missing,
      'checking': counts.checking,
      'rejected': counts.rejected,
    };
  }

  RpcValues _detail(WorkState state, DateTime now) {
    return <String, Object?>{
      'found': true,
      ..._summary(state, now),
      'text': _textOf(state) ?? '',
      'owner': state.ownerId,
      'requirementItems': <RpcValues>[
        for (final Part part in state.current.parts.values)
          _requirement(state, part),
      ],
      'versions': <RpcValues>[
        _version(state.current, current: true),
        for (final WorkRevision revision in state.history)
          _version(revision, current: false),
      ],
    };
  }

  static ({int missing, int checking, int rejected}) _counts(WorkState state) {
    var missing = 0;
    var checking = 0;
    var rejected = 0;
    for (final Part part in state.current.parts.values) {
      final MaterialVersion? material = state.current.materials[part.id];
      final Verification? check = state.current.checks[part.id];
      if (material == null) {
        missing++;
      } else if (check == null) {
        checking++;
      } else if (!(check.passed &&
          check.materialId == material.id &&
          check.version == material.version &&
          check.checkedBy != material.producer)) {
        rejected++;
      }
    }
    return (missing: missing, checking: checking, rejected: rejected);
  }

  static RpcValues _requirement(WorkState state, Part part) {
    final MaterialVersion? material = state.current.materials[part.id];
    final Verification? check = state.current.checks[part.id];
    final String stateName = material == null
        ? 'missing'
        : check == null
        ? 'checking'
        : check.passed &&
              check.materialId == material.id &&
              check.version == material.version &&
              check.checkedBy != material.producer
        ? 'verified'
        : 'rejected';
    return <String, Object?>{
      'id': part.id,
      'text': part.textRef,
      'state': stateName,
    };
  }

  static RpcValues _version(WorkRevision revision, {required bool current}) =>
      <String, Object?>{
        'rev': revision.rev,
        'current': current,
        'parts': revision.parts.length,
      };

  static String _title(WorkState state) {
    final String? text = _titleSource(state);
    if (text == null) return _limit(state.key.workId, 120);
    final String firstLine = text.split('\n').first.trim();
    if (firstLine.isEmpty) return _limit(state.key.workId, 120);
    return _limit(firstLine, 120);
  }

  static String? _titleSource(WorkState state) {
    for (final String id in const <String>['work', 'title', 'body']) {
      final Part? part = state.current.parts[id];
      if (part != null && part.textRef.trim().isNotEmpty) {
        return part.textRef;
      }
    }
    for (final Part part in state.current.parts.values) {
      final String value = part.textRef.trim();
      if (value.isEmpty) continue;
      if (value.startsWith('kv:') ||
          value.startsWith('calc:') ||
          value.startsWith('copy:')) {
        continue;
      }
      return value;
    }
    return null;
  }

  static String? _textOf(WorkState state) {
    final Part? work = state.current.parts['work'];
    if (work != null) return work.textRef;
    return _titleSource(state);
  }

  static String _limit(String value, int max) {
    if (value.length <= max) return value;
    final last = value.codeUnitAt(max - 1);
    return value.substring(0, last >= 0xd800 && last <= 0xdbff ? max - 1 : max);
  }

  Future<RpcValues> _intent(RpcValues params) async {
    final String operationId = params['operationId'] as String;
    final String action = params['action'] as String;
    final int expected = params['expectedVersion'] as int;
    final String workId = params['workId'] as String;
    final String? text = params['text'] as String?;
    final WorkKey key = (scope: _scope, workId: workId);
    final WorkState? previous = await _store.read(key);
    final Actor actor = Actor(
      _scope,
      previous?.ownerId ?? ownerId,
      WorkRole.owner,
    );
    final int rev = previous?.current.rev ?? 0;
    final WorkChange change;
    switch (action) {
      case 'create':
        change = SetRequirements(<Part>[
          Part('work', (text == null || text.trim().isEmpty) ? workId : text),
        ]);
        break;
      case 'update':
        if (previous == null) {
          return _denied(operationId, action, workId, 'not-found', 0);
        }
        if (text == null || text.trim().isEmpty) {
          return _denied(
            operationId,
            action,
            workId,
            'missing-text',
            previous.version,
          );
        }
        change = SetRequirements(<Part>[
          Part('work', text),
        ], reopen: previous.stage == WorkStage.done);
        break;
      case 'pause':
        if (previous == null) {
          return _denied(operationId, action, workId, 'not-found', 0);
        }
        change = const WorkSignal(WorkSignalKind.pause);
        break;
      case 'resume':
        if (previous == null) {
          return _denied(operationId, action, workId, 'not-found', 0);
        }
        change = const WorkSignal(WorkSignalKind.resume);
        break;
      case 'cancel':
        if (previous == null) {
          return _denied(operationId, action, workId, 'not-found', 0);
        }
        change = const WorkSignal(WorkSignalKind.cancel);
        break;
      case 'complete':
        if (previous == null) {
          return _denied(operationId, action, workId, 'not-found', 0);
        }
        change = const CloseWork();
        break;
      case 'reopen':
        if (previous == null) {
          return _denied(operationId, action, workId, 'not-found', 0);
        }
        change = SetRequirements(<Part>[
          for (final Part part in previous.current.parts.values)
            Part(part.id, part.textRef, dependsOn: part.dependsOn),
        ], reopen: true);
        break;
      default:
        throw LocalRpcError.invalidParams;
    }
    final WorkCommand command = WorkCommand(
      key,
      operationId,
      expected,
      action == 'create' ? 0 : rev,
      'desktop/$action',
      change,
    );
    final String fingerprint = LocalWorkService.fingerprint(actor, command);
    final Mutation? prior = await _store.replay(key, operationId, fingerprint);
    if (prior != null) {
      return _mutationResult(operationId, action, workId, prior);
    }
    if (action == 'create' && previous != null) {
      return _denied(operationId, action, workId, 'exists', previous.version);
    }
    if (action == 'create' && _pausedNewWork) {
      return _denied(operationId, action, workId, 'paused', 0);
    }
    final Mutation result = await _service.apply(actor, command);
    if (result.status == MutationStatus.applied ||
        result.status == MutationStatus.pending) {
      onMutation?.call(workId);
      notifyChanged(workId);
    }
    return _mutationResult(operationId, action, workId, result);
  }

  static RpcValues _denied(
    String operationId,
    String action,
    String workId,
    String reason,
    int version,
  ) => <String, Object?>{
    'operationId': operationId,
    'action': action,
    'outcome': MutationStatus.denied.name,
    'version': version,
    'receiptId': MutationStatus.denied.name,
    'reason': reason,
    'workId': workId,
  };

  static RpcValues _mutationResult(
    String operationId,
    String action,
    String workId,
    Mutation mutation,
  ) {
    final bool success =
        mutation.status == MutationStatus.applied ||
        mutation.status == MutationStatus.duplicate;
    final String? reason = mutation.reason;
    return <String, Object?>{
      'operationId': operationId,
      'action': action,
      'outcome': mutation.status.name,
      'version': mutation.currentVersion,
      'receiptId': success ? operationId : mutation.status.name,
      if (reason != null && reason.isNotEmpty) 'reason': _limit(reason, 80),
      'workId': workId,
    };
  }
}

/// Window-side typed access to the background work board over local RPC.
extension WindowsLaunchWorkClient on DesktopNotesConnection {
  Future<RpcValues> workRead({String? workId, int? cursor, int? limit}) =>
      request('work.read', <String, Object?>{
        'workId': ?workId,
        'limit': ?limit,
        if (workId == null) 'cursor': ?cursor,
      });

  Future<RpcValues> workWatch({required int cursor, int? limit}) => request(
    'work.watch',
    <String, Object?>{'cursor': cursor, 'limit': ?limit},
  );

  Future<RpcValues> workIntent({
    required String operationId,
    required int expectedVersion,
    required String workId,
    required String action,
    String? text,
  }) => request('work.intent', <String, Object?>{
    'operationId': operationId,
    'expectedVersion': expectedVersion,
    'workId': workId,
    'action': action,
    'text': ?text,
  });
}
