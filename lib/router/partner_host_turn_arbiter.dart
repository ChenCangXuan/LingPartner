/// 电脑主脑按伙伴受理发言的跨来源仲裁器（工单 33）。
///
/// 手机与电脑可能经不同 runner 实例进入同一伙伴。这里用纯 Dart 队列做
/// 进程内仲裁：同一伙伴的主对话同时只执行一条独立发言；不同伙伴互不阻塞。
/// 同一 runner 已有用户在飞时，全双工抢占/注入继续由 `TurnScheduler` 负责，
/// 仲裁器只等待该 runner 的全部在飞发言收尾后再放行下一位来源。
library;

import 'dart:async';

/// 受理优先级：数值越大越先被取出。
enum TurnPriority {
  background,
  userMessage,
  correction;
}

/// 更正类发言的保守文字线索：调用方未显式标记时用于自动识别。
const List<String> kCorrectionCues = <String>[
  '先别',
  '改口',
  '更正',
  '撤回',
  '撤销刚才',
  '取消刚才',
  '取消上一条',
  '不要了',
  '算了',
  '停止',
  '停下',
  '说错了',
  '刚才说错',
  '改成',
  '改为',
];

/// 结构化判定一条发言的受理优先级。
TurnPriority resolveTurnPriority({
  TurnPriority? explicit,
  bool isCorrection = false,
  bool userInitiated = true,
  String text = '',
}) {
  if (explicit != null) return explicit;
  if (isCorrection) return TurnPriority.correction;
  if (!userInitiated) return TurnPriority.background;
  final String trimmed = text.trim();
  if (trimmed.isNotEmpty && kCorrectionCues.any(trimmed.contains)) {
    return TurnPriority.correction;
  }
  return TurnPriority.userMessage;
}

/// 仲裁器已关闭时拒绝排队中的工作。
class PartnerHostTurnDisposed implements Exception {
  const PartnerHostTurnDisposed(this.personaKey);

  final String personaKey;

  @override
  String toString() => 'PartnerHostTurnDisposed($personaKey)';
}

class _QueuedTurn {
  _QueuedTurn({
    required this.sequence,
    required this.priority,
    required this.owner,
    required this.invoke,
    required this.reject,
  });

  final int sequence;
  final TurnPriority priority;
  final Object? owner;
  final Future<void> Function() invoke;
  final void Function(Object error) reject;
}

class _TurnLane {
  final List<_QueuedTurn> pending = <_QueuedTurn>[];
  bool running = false;
  bool primaryDone = false;
  Object? currentOwner;
  int ownerActive = 0;
  int nextSequence = 0;
}

/// 单个伙伴的受理仲裁器。
///
/// 同一伙伴的主对话（默认会话）共享一条受理队列：
/// - 队列中尚未开始的条目按 [TurnPriority] 优先取出；同优先级按入队顺序。
/// - 已经开始的普通发言不被打断；它结束后下一个取出的必是队列中的高优先项。
/// - [schedule] 的 `owner` 表示同一 runner 重入：同一 runner 已有在飞用户轮时，
///   新发言直接交给该 runner 的 `TurnScheduler` 做全双工合并/抢占，不重复排队；
///   但仲裁闸会等这个 runner 的在飞发言全部收尾后才放行其他 runner。
/// - 伙伴的不同工作会话（`sessionId` 不同）各自一条子队列：现有同人格不同会话
///   的工作可并发，主对话仍按伙伴统一串行。
class PartnerHostTurnArbiter {
  PartnerHostTurnArbiter(this.personaKey);

  final String personaKey;

  final Map<String, _TurnLane> _lanes = <String, _TurnLane>{};
  bool _disposed = false;

  bool get isDisposed => _disposed;
  bool get isRunning => _lanes.values.any((_TurnLane lane) => lane.running);
  int get pendingCount => _lanes.values.fold<int>(
    0,
    (int total, _TurnLane lane) => total + lane.pending.length,
  );
  Object? get currentOwner {
    for (final _TurnLane lane in _lanes.values) {
      if (lane.running) return lane.currentOwner;
    }
    return null;
  }

  /// 提交一条发言的执行动作。
  ///
  /// 队列空闲且同 runner 未在飞时，直接启动 [action] 并原样返回它的 Future
  /// （不增加额外异步跳数，保持既有调用时序）。排队时返回排队结果的 Future。
  /// [onDisposed] 非空时，关闭后的排队/直调返回该兜底值而不是抛异常。
  Future<T> schedule<T>({
    required TurnPriority priority,
    required Future<T> Function() action,
    Object? owner,
    String sessionId = '',
    T Function()? onDisposed,
  }) {
    if (_disposed) {
      if (onDisposed != null) return Future<T>.value(onDisposed());
      return Future<T>.error(PartnerHostTurnDisposed(personaKey));
    }
    final _TurnLane lane = _lanes.putIfAbsent(sessionId, _TurnLane.new);
    if (lane.running && owner != null && identical(lane.currentOwner, owner)) {
      return _runReentrant(lane, action);
    }
    if (!lane.running) {
      return _startPrimary(lane, owner, action);
    }
    final Completer<T> completer = Completer<T>();
    lane.pending.add(
      _QueuedTurn(
        sequence: lane.nextSequence++,
        priority: priority,
        owner: owner,
        invoke: () async {
          try {
            final T result = await action();
            if (!completer.isCompleted) completer.complete(result);
          } catch (error, stackTrace) {
            if (!completer.isCompleted) completer.completeError(error, stackTrace);
          }
        },
        reject: (Object error) {
          if (completer.isCompleted) return;
          if (onDisposed != null) {
            completer.complete(onDisposed());
          } else {
            completer.completeError(error);
          }
        },
      ),
    );
    return completer.future;
  }

  Future<T> _startPrimary<T>(
    _TurnLane lane,
    Object? owner,
    Future<T> Function() action,
  ) {
    lane.running = true;
    lane.primaryDone = false;
    lane.currentOwner = owner;
    lane.ownerActive = 1;
    late final Future<T> result;
    try {
      result = action();
    } catch (error, stackTrace) {
      lane.primaryDone = true;
      _ownerActionFinished(lane);
      return Future<T>.error(error, stackTrace);
    }
    result.then<void>(
      (_) {
        lane.primaryDone = true;
        _ownerActionFinished(lane);
      },
      onError: (Object error, StackTrace stackTrace) {
        lane.primaryDone = true;
        _ownerActionFinished(lane);
      },
    );
    return result;
  }

  Future<T> _runReentrant<T>(
    _TurnLane lane,
    Future<T> Function() action,
  ) {
    lane.ownerActive += 1;
    late final Future<T> result;
    try {
      result = action();
    } catch (error, stackTrace) {
      _ownerActionFinished(lane);
      return Future<T>.error(error, stackTrace);
    }
    result.then<void>(
      (_) => _ownerActionFinished(lane),
      onError: (Object error, StackTrace stackTrace) =>
          _ownerActionFinished(lane),
    );
    return result;
  }

  void _ownerActionFinished(_TurnLane lane) {
    if (lane.ownerActive > 0) lane.ownerActive -= 1;
    if (lane.ownerActive == 0 && lane.primaryDone) {
      _finishLane(lane);
    }
  }

  void _finishLane(_TurnLane lane) {
    lane.running = false;
    lane.primaryDone = false;
    lane.currentOwner = null;
    lane.ownerActive = 0;
    if (_disposed) {
      _rejectPending(lane);
      return;
    }
    if (lane.pending.isNotEmpty) unawaited(_drain(lane));
  }

  Future<void> _drain(_TurnLane lane) async {
    if (lane.running || lane.pending.isEmpty || _disposed) return;
    final _QueuedTurn next = _takeNext(lane);
    lane.running = true;
    lane.primaryDone = false;
    lane.currentOwner = next.owner;
    lane.ownerActive = 1;
    await next.invoke();
    lane.primaryDone = true;
    _ownerActionFinished(lane);
  }

  _QueuedTurn _takeNext(_TurnLane lane) {
    int bestIndex = 0;
    for (int i = 1; i < lane.pending.length; i++) {
      final _QueuedTurn candidate = lane.pending[i];
      final _QueuedTurn best = lane.pending[bestIndex];
      if (candidate.priority.index > best.priority.index ||
          (candidate.priority == best.priority &&
              candidate.sequence < best.sequence)) {
        bestIndex = i;
      }
    }
    return lane.pending.removeAt(bestIndex);
  }

  void _rejectPending(_TurnLane lane) {
    if (lane.pending.isEmpty) return;
    final List<_QueuedTurn> drained = List<_QueuedTurn>.of(lane.pending);
    lane.pending.clear();
    for (final _QueuedTurn task in drained) {
      task.reject(PartnerHostTurnDisposed(personaKey));
    }
  }

  /// 关闭仲裁器：排队项立即以 [PartnerHostTurnDisposed] 失败（或走调用方兜底）；
  /// 在飞动作由调用方自行取消/收尾，收尾后不会再启动新条目。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final _TurnLane lane in _lanes.values) {
      _rejectPending(lane);
    }
  }
}

/// 进程内按 `personaKey` 共享仲裁器。
class PartnerHostTurnArbiterRegistry {
  PartnerHostTurnArbiterRegistry._();

  static final PartnerHostTurnArbiterRegistry shared =
      PartnerHostTurnArbiterRegistry._();

  final Map<String, PartnerHostTurnArbiter> _arbiters =
      <String, PartnerHostTurnArbiter>{};

  PartnerHostTurnArbiter arbiterFor(String personaKey) =>
      _arbiters.putIfAbsent(
        personaKey,
        () => PartnerHostTurnArbiter(personaKey),
      );

  Future<void> disposePersona(String personaKey) async {
    final PartnerHostTurnArbiter? arbiter = _arbiters.remove(personaKey);
    await arbiter?.dispose();
  }

  Future<void> disposeAll() async {
    final List<PartnerHostTurnArbiter> arbiters =
        List<PartnerHostTurnArbiter>.of(_arbiters.values);
    _arbiters.clear();
    for (final PartnerHostTurnArbiter arbiter in arbiters) {
      await arbiter.dispose();
    }
  }

  /// 仅测试隔离使用；调用前先 [disposeAll] 让排队项显式失败。
  void resetForTesting() {
    _arbiters.clear();
  }
}
