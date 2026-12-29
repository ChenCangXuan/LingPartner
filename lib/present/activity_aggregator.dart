/// 事件聚合：把一连串 [ActivitySignal] 收成一个 [AggregatedActivity]（SPEC §1.3）。
///
/// ## 这一层只做聚合
///
/// | 做 | 不做 |
/// |---|---|
/// | 十情景优先级判定（§1.3.2） | 不决定播哪个动作（§2 调度器的事） |
/// | 三个防抖（§1.3.3） | 不持有素材、不读 pack |
/// | 调 `StatusCopy.compose` 出文字 | 不自起 1Hz 定时器（§1.3.5：产生者是 PresenceCoordinator） |
///
/// ## 两条出口，两种语义（SPEC G6）
///
/// - `aggregated` 流：**只在情景变了时**产出。调度器订阅它，把「情景变了」
///   当成一次边界来消费。
/// - [latestNotifier]：**每次都更新**。UI 直接读它拿 `statusText`，文字可以
///   在一秒里变三次而动作一次都不换（`working` 连续跑三个工具就是这种形态）。
///
/// 把两者合并成一个流，订阅方就得自己再判一次「这次是文字变还是动作该变」——
/// SPEC §1.3.3 明写不要这样。
///
/// ## 「同级不换」比的是相邻两次重算
///
/// `_latest` 是「上一次算出来的值」，不是「流上最后一条 emit 的值」。中间若被
/// 一次同情景重算夹住，再回到原情景时依然算「没变」——emit 一次就是给调度器
/// 一次「可能要换动作」的错觉。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'activity_signal.dart';
import 'status_copy.dart';

/// 文字生产者的形状。
///
/// `StatusCopy` 是 `abstract final class`（只有静态方法），不能当实例注入，
/// 所以这里用函数类型：生产装配传 `StatusCopy.compose`，测试可换成记录器
/// 或固定串——**聚合器不自己拼字符串**（SPEC §1.4 末段）。
typedef StatusCopyComposer = String? Function(StatusFacts facts);

/// 聚合器：信号进，情景 + 文字出。
class ActivityAggregator {
  ActivityAggregator({
    required this.clock,
    required this.copy,
    this.window = const Duration(milliseconds: 300),
    this.focusStickiness = const Duration(seconds: 3),
    this.drowsyAfter = const Duration(seconds: 90),
    this.completedWindow = const Duration(seconds: 8),
  }) : _lastActivityAt = clock();

  /// 时间源。只在「多久没动」「完成余晖过没过」这类判定里用；
  /// 信号自带 [ActivitySignal.at]，聚合器不覆盖它。
  final DateTime Function() clock;

  /// 文字生产者（SPEC §1.3.9）。默认 `StatusCopy.compose`。
  final StatusCopyComposer copy;

  /// 聚合窗口：`add()` 只入缓冲，到点才重算（§1.3.3）。
  final Duration window;

  /// 焦点粘滞：候选焦点要连续保持这么久才真的换（§1.3.3）。
  final Duration focusStickiness;

  /// 多久没活动算困（§1.3.2 第 9 档）。
  final Duration drowsyAfter;

  /// 完成余晖窗口（§1.3.2 第 8 档）。**8s 这个数只存在于这一处**
  /// （SPEC §3.4.4：调度器里出现第二个 8 会让庆祝动作被提前打断）。
  final Duration completedWindow;

  /// `sessionError` 的影响窗口（§1.3.2 第 1 档「近 30s」）。
  ///
  /// 这是 SPEC 表格里写明的判据参数，不是「兜底时长」：没有它，一次
  /// `sessionError` 会让 `error` 情景永久锁死，直到用户重启应用。
  static const Duration errorWindow = Duration(seconds: 30);

  AggregatedActivity _latest = AggregatedActivity.initial;

  final ValueNotifier<AggregatedActivity> _notifier =
      ValueNotifier<AggregatedActivity>(AggregatedActivity.initial);

  final StreamController<AggregatedActivity> _controller =
      StreamController<AggregatedActivity>.broadcast();

  /// 当前聚合结果（可能是刚算出来但还没 emit 的）。
  AggregatedActivity get latest => _latest;

  /// 文字的唯一出口（§1.4）。
  ValueListenable<AggregatedActivity> get latestNotifier => _notifier;

  /// **只在情景变了**时产出。broadcast：调度器一个订阅，诊断可另订一个。
  Stream<AggregatedActivity> get aggregated => _controller.stream;

  // ---------------------------------------------------------------------------
  // 事实模型（信号被打平后的形状）
  // ---------------------------------------------------------------------------

  /// 正在跑的工具调用。键 = `workerId#callId`——`callId` 是配对判据
  /// （SPEC §1.2：工具在跑的唯一判据不是 `reportState`）。
  final Set<String> _runningCalls = <String>{};

  /// 没有 `callId` 的调用只能按 Worker 计次（上游偶发缺字段，不能因此永远忙）。
  final Map<String, int> _unnamedCalls = <String, int>{};

  /// 身份键 → 「它自己报了正在干活」（`workerSnapshot` / `sessionStatus`）。
  final Set<String> _reporterBusy = <String>{};

  /// Worker → 最近一次产生工具调用的时刻（焦点排序输入，§3.3.5 规则 1）。
  final Map<String, DateTime> _lastToolCallAt = <String, DateTime>{};

  /// Worker → 最近一次拿到的工具名（焦点 Worker 的短语来源）。
  final Map<String, String> _toolNameOf = <String, String>{};

  /// Worker → 会话 id（焦点并列时的确定性排序键，§3.3.5 规则 2）。
  final Map<String, String?> _sessionOf = <String, String?>{};

  /// 身份键 → 最近一次出错时刻（`workerSnapshot(errorCode)` / `sessionError`）。
  final Map<String, DateTime> _errorAt = <String, DateTime>{};

  int _pendingApprovals = 0;
  int _pendingQuestions = 0;

  bool _voiceCaptureActive = false;

  bool _routerStarted = false;
  bool _routerSettled = false;
  int _routerDeltaChars = 0;

  DateTime? _lastCompletionAt;

  DateTime _lastActivityAt;

  String? _focusWorkerId;
  String? _pendingFocusWorkerId;
  DateTime? _pendingFocusSince;

  /// 去重键（`(sessionId, seq, kind)`）。
  ///
  /// 上限 4096：重连 resync 会重放一段旧 seq，键不可能无限有效；超限整体清空
  /// 比留一个只增不减的集合更安全（清空只意味着可能多放一小段重复，
  /// 而只增的下场是长会话内存爬升）。
  final Set<String> _seen = <String>{};

  /// 300ms 窗口里攒着的信号。**不是队列**（SPEC H1）：只做批量搬运，
  /// 不取出重排、不按优先级插队。
  final List<ActivitySignal> _buffer = <ActivitySignal>[];

  Timer? _windowTimer;

  bool _disposed = false;

  // ---------------------------------------------------------------------------
  // 入口
  // ---------------------------------------------------------------------------

  /// 普通信号：进 300ms 窗口（§1.3.3「聚合窗口」）。
  void add(ActivitySignal signal) {
    if (_disposed) return;
    if (!_admit(signal)) return;
    _buffer.add(signal);
    _windowTimer ??= Timer(window, _onWindowElapsed);
  }

  /// 重大信号：**旁路窗口**，立即重算、立即 emit（§1.3.4）。
  ///
  /// 只跳过「等窗口」，**不跳过「同级不换」**：结果与当前情景相同就仍然不 emit。
  void addUrgent(ActivitySignal signal) {
    if (_disposed) return;
    if (!_admit(signal)) return;
    _flushBuffer();
    _apply(signal);
    _publish(clock());
  }

  /// 按 §1.3.4 的旁路表自动分流。
  ///
  /// 装配点只需要 `emit: aggregator.submit`，不必自己记「哪五个 kind 要急」——
  /// 那张表写在聚合器里（唯一定义处），接错一条就会被
  /// `activity_aggregator_test.dart` 的旁路用例打红。
  ///
  /// `idleTick` 直接进 [onIdleTick]：它是**时钟**不是事件，过 300ms 窗口只会让
  /// 「满 90s」变成「满 90.3s」，白白把时间窗变成不可断言的小数。
  void submit(ActivitySignal signal) {
    if (signal.kind == ActivitySignalKind.idleTick) {
      onIdleTick(signal.at);
      return;
    }
    if (isUrgent(signal)) {
      addUrgent(signal);
    } else {
      add(signal);
    }
  }

  /// 是否属于 §1.3.4 的五个重大信号。
  ///
  /// 五个：`approvalAsked`、`questionAsked`、`sessionError`
  /// （含 `reportState == 'failed'`）、`routerTurnSettled(errorCode: null)`、
  /// `workerSessionGone`。
  static bool isUrgent(ActivitySignal signal) {
    switch (signal.kind) {
      case ActivitySignalKind.approvalAsked:
      case ActivitySignalKind.questionAsked:
      case ActivitySignalKind.sessionError:
      case ActivitySignalKind.workerSessionGone:
        return true;
      case ActivitySignalKind.workerSnapshot:
        return signal.reportState == 'failed';
      case ActivitySignalKind.routerTurnSettled:
        return signal.errorCode == null;
      default:
        return false;
    }
  }

  /// 1Hz 心跳（产生者：`PresenceCoordinator`，§1.3.5）。
  ///
  /// **它不是活动**：不改 `_lastActivityAt`，否则 `drowsy` 永远不会来。
  /// 它只做两件事——推进 `completed` 的 8s 到期、推进 `drowsy` 的 90s 计时。
  void onIdleTick(DateTime now) {
    if (_disposed) return;
    _publish(now);
  }

  /// 停表 + 关流。不 cancel 会让销毁后的聚合器继续吃信号。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _windowTimer?.cancel();
    _windowTimer = null;
    _buffer.clear();
    unawaited(_controller.close());
    _notifier.dispose();
  }

  bool _admit(ActivitySignal signal) {
    final String? key = _dedupeKeyOf(signal);
    if (key == null) return true;
    if (_seen.contains(key)) return false;
    if (_seen.length >= 4096) _seen.clear();
    _seen.add(key);
    return true;
  }

  /// 去重键：先用 [ActivitySignal.dedupeKey]（`(sessionId, seq, kind)`，
  /// SPEC §1.2 的原始口径）；会话 id 缺席时退到 `(workerId, seq, kind)`。
  ///
  /// 为什么要有这条退路：审批 / 提问这类信号的转译入口只带 `workerId`
  /// （它们来自会话级事件，`workerId` 才是稳定标识），若严格照 §1.2 的键，
  /// `dedupeKey` 恒为 `null` = **永不去重**，一次重连 resync 就会把
  /// 「待处置审批数」翻倍，用户看到两条其实不存在的待办。
  /// 退路只在主键不可用时生效，不改变 §1.2 的语义。
  String? _dedupeKeyOf(ActivitySignal signal) {
    final String? primary = signal.dedupeKey;
    if (primary != null) return primary;
    final String? worker = signal.workerId;
    final int? seq = signal.seq;
    if (worker == null || seq == null) return null;
    return '$worker#$seq#${signal.kind.name}';
  }

  void _onWindowElapsed() {
    _windowTimer = null;
    _flushBuffer();
    _publish(clock());
  }

  void _flushBuffer() {
    _windowTimer?.cancel();
    _windowTimer = null;
    for (final ActivitySignal signal in _buffer) {
      _apply(signal);
    }
    _buffer.clear();
  }

  // ---------------------------------------------------------------------------
  // 信号 → 事实
  // ---------------------------------------------------------------------------

  void _apply(ActivitySignal s) {
    switch (s.kind) {
      case ActivitySignalKind.workerToolCall:
        final String? worker = s.workerId;
        if (worker != null) {
          if (s.callId == null) {
            _unnamedCalls[worker] = (_unnamedCalls[worker] ?? 0) + 1;
          } else {
            _runningCalls.add(_callKey(worker, s.callId!));
          }
          _lastToolCallAt[worker] = s.at;
          if (s.toolName != null) _toolNameOf[worker] = s.toolName!;
          _sessionOf[worker] = s.sessionId ?? _sessionOf[worker];
        }
        _touch(s.at);

      case ActivitySignalKind.workerToolResult:
        final String? worker = s.workerId;
        if (worker != null) {
          if (s.callId == null) {
            final int left = (_unnamedCalls[worker] ?? 0) - 1;
            if (left > 0) {
              _unnamedCalls[worker] = left;
            } else {
              _unnamedCalls.remove(worker);
            }
          } else {
            _runningCalls.remove(_callKey(worker, s.callId!));
          }
          // `isError` 由 tap 翻成 `errorCode`：结果失败 = 该 Worker 出错。
          if (s.errorCode != null) _errorAt[_identity(s)] = s.at;
        }
        _touch(s.at);

      case ActivitySignalKind.workerTurnStarted:
      case ActivitySignalKind.workerTurnEnded:
        _touch(s.at);

      case ActivitySignalKind.workerSnapshot:
        final String id = _identity(s);
        if (s.errorCode != null) {
          _errorAt[id] = s.at;
        } else {
          // 快照没有错误 = 上一次错误已过去（重连 resync 会带一份权威基线）。
          // 但只允许「更新的快照」清掉旧的错误，避免乱序事件把新错误抹掉。
          final DateTime? existing = _errorAt[id];
          if (existing != null && !s.at.isBefore(existing)) _errorAt.remove(id);
        }
        final String? state = s.reportState;
        if (state == 'working' || state == 'progress') {
          _reporterBusy.add(id);
        } else if (state != null) {
          _reporterBusy.remove(id);
        }
        if (state == 'failed') _errorAt[id] = s.at;
        if (state == 'completed') _lastCompletionAt = s.at;
        _touch(s.at);

      case ActivitySignalKind.workerSessionGone:
        // 订阅表变了：忙态可能整档消失（§1.3.4 第 5 行）。
        final String worker = s.workerId ?? _identity(s);
        final String id = _identity(s);
        _reporterBusy.remove(id);
        _errorAt.remove(id);
        _unnamedCalls.remove(worker);
        _runningCalls.removeWhere((String k) => k.startsWith('$worker#'));
        _lastToolCallAt.remove(worker);
        _toolNameOf.remove(worker);
        _sessionOf.remove(worker);
        _touch(s.at);

      case ActivitySignalKind.approvalAsked:
        // 计数而不是集合：`approvalAsked` 可能没有 seq，拿不到稳定键时
        // 宁可「多计一次」也不要「因为缺键而漏掉一次等审批」——
        // 漏掉一次就是用户该动手却没人告诉他。
        _pendingApprovals++;
        _touch(s.at);

      case ActivitySignalKind.approvalClosed:
        if (_pendingApprovals > 0) _pendingApprovals--;
        _touch(s.at);

      case ActivitySignalKind.questionAsked:
        _pendingQuestions++;
        _touch(s.at);

      case ActivitySignalKind.questionClosed:
        if (_pendingQuestions > 0) _pendingQuestions--;
        _touch(s.at);

      case ActivitySignalKind.sessionError:
        _errorAt[_identity(s)] = s.at;
        _touch(s.at);

      case ActivitySignalKind.sessionStatus:
        final String id = _identity(s);
        if (s.flag == true) {
          _reporterBusy.add(id);
        } else {
          _reporterBusy.remove(id);
        }
        _touch(s.at);

      case ActivitySignalKind.sessionAdded:
      case ActivitySignalKind.sessionActivity:
      case ActivitySignalKind.hostReady:
        _touch(s.at);

      case ActivitySignalKind.routerTurnStarted:
        _routerStarted = true;
        _routerSettled = false;
        _routerDeltaChars = 0;
        _touch(s.at);

      case ActivitySignalKind.routerDelta:
        _routerStarted = true;
        _routerSettled = false;
        // 「说过话」按段数算：一段 0 字符的增量也证明 Router 开始出字了。
        _routerDeltaChars += (s.deltaChars ?? 0) > 0 ? s.deltaChars! : 1;
        _touch(s.at);

      case ActivitySignalKind.routerTurnSettled:
        _routerSettled = true;
        if (s.errorCode == null) _lastCompletionAt = s.at;
        _touch(s.at);

      case ActivitySignalKind.voiceCaptureChanged:
        _voiceCaptureActive = s.flag ?? false;
        _touch(s.at);

      case ActivitySignalKind.idleTick:
        // 时钟不是活动：见 [onIdleTick]。
        break;

      case ActivitySignalKind.engineAvailability:
      case ActivitySignalKind.userGesture:
        _touch(s.at);

      case ActivitySignalKind.emotionRequested:
        // 情绪不是「谁在干活」的事实，只算一次活动（压住 drowsy）。
        _touch(s.at);
    }
  }

  void _touch(DateTime at) {
    if (at.isAfter(_lastActivityAt)) _lastActivityAt = at;
  }

  String _callKey(String worker, String callId) => '$worker#$callId';

  /// 统一身份键：优先 Worker，其次会话，最后全局。
  ///
  /// 三条来源（`approvalAsked` 只有 workerId、`sessionError` 只有 sessionId）
  /// 必须落到同一个桶里，否则同一次失败会以两个身份各记一次。
  String _identity(ActivitySignal s) => s.workerId ?? s.sessionId ?? '__global';

  // ---------------------------------------------------------------------------
  // 事实 → 情景（十档，判定顺序即表序）
  // ---------------------------------------------------------------------------

  AggregatedActivity _compute(DateTime now) {
    _pruneErrors(now);

    final SceneId scene = _classify(now);
    final String? focus = _focusFor(scene, now);
    final int busy = _busyWorkers().length;
    final String? text = copy(
      StatusFacts(
        scene: scene,
        toolName: scene == SceneId.working && focus != null
            ? _toolNameOf[focus]
            : null,
        runningCount: busy,
      ),
    );
    return AggregatedActivity(
      sceneId: scene,
      statusText: text,
      focusWorkerId: focus,
      at: now,
    );
  }

  SceneId _classify(DateTime now) {
    // 1  error            有 Worker 出错（近 30s）
    if (_errorAt.isNotEmpty) return SceneId.error;

    // 2  waitingApproval  待处置审批 > 0
    if (_pendingApprovals > 0) return SceneId.waitingApproval;

    // 3  waitingQuestion  待处置提问 > 0
    if (_pendingQuestions > 0) return SceneId.waitingQuestion;

    // 4  working          有未配对 callId，或 Worker 自报在干活
    if (_busyWorkers().isNotEmpty) return SceneId.working;

    // 5  replying         Router 本轮已出字、尚未 settle
    if (_routerStarted && !_routerSettled && _routerDeltaChars > 0) {
      return SceneId.replying;
    }

    // 6  thinking         Router 本轮已开始、还没出字、未 settle
    if (_routerStarted && !_routerSettled) return SceneId.thinking;

    // 7  listening        语音采集中
    if (_voiceCaptureActive) return SceneId.listening;

    // 8  completed        完成余晖未过期
    final DateTime? done = _lastCompletionAt;
    if (done != null && now.difference(done) < completedWindow) {
      return SceneId.completed;
    }

    // 9  drowsy           真正无事可做且已静默够久
    if (now.difference(_lastActivityAt) >= drowsyAfter) return SceneId.drowsy;

    // 10 idle             兜底
    return SceneId.idle;
  }

  Set<String> _busyWorkers() {
    final Set<String> busy = <String>{..._reporterBusy};
    for (final String key in _runningCalls) {
      final int sep = key.indexOf('#');
      if (sep > 0) busy.add(key.substring(0, sep));
    }
    for (final String worker in _unnamedCalls.keys) {
      if ((_unnamedCalls[worker] ?? 0) > 0) busy.add(worker);
    }
    return busy;
  }

  /// 焦点只存在于 `working` 档（§1.3.2 末段），其余档恒 `null`。
  String? _focusFor(SceneId scene, DateTime now) {
    if (scene != SceneId.working) {
      _focusWorkerId = null;
      _pendingFocusWorkerId = null;
      _pendingFocusSince = null;
      return null;
    }
    final List<String> busy = _busyWorkers().toList();
    if (busy.isEmpty) return _focusWorkerId;
    busy.sort((String a, String b) {
      final bool ra = _hasRunningCall(a);
      final bool rb = _hasRunningCall(b);
      if (ra != rb) return ra ? -1 : 1;
      final DateTime ta =
          _lastToolCallAt[a] ?? DateTime.fromMillisecondsSinceEpoch(0);
      final DateTime tb =
          _lastToolCallAt[b] ?? DateTime.fromMillisecondsSinceEpoch(0);
      final int byTime = tb.compareTo(ta);
      if (byTime != 0) return byTime;
      final int bySession = (_sessionOf[a] ?? '').compareTo(_sessionOf[b] ?? '');
      if (bySession != 0) return bySession;
      return a.compareTo(b);
    });
    final String candidate = busy.first;

    final String? current = _focusWorkerId;
    if (current == null) {
      _focusWorkerId = candidate;
      _pendingFocusWorkerId = null;
      _pendingFocusSince = null;
      return candidate;
    }
    if (candidate == current) {
      _pendingFocusWorkerId = null;
      _pendingFocusSince = null;
      return current;
    }
    if (_pendingFocusWorkerId != candidate) {
      _pendingFocusWorkerId = candidate;
      _pendingFocusSince = now;
      return current;
    }
    final DateTime? since = _pendingFocusSince;
    if (since != null && now.difference(since) >= focusStickiness) {
      _focusWorkerId = candidate;
      _pendingFocusWorkerId = null;
      _pendingFocusSince = null;
      return candidate;
    }
    return current;
  }

  bool _hasRunningCall(String worker) {
    if ((_unnamedCalls[worker] ?? 0) > 0) return true;
    final String prefix = '$worker#';
    for (final String key in _runningCalls) {
      if (key.startsWith(prefix)) return true;
    }
    return false;
  }

  void _pruneErrors(DateTime now) {
    _errorAt.removeWhere(
      (String _, DateTime at) => now.difference(at) >= errorWindow,
    );
  }

  // ---------------------------------------------------------------------------
  // 发布
  // ---------------------------------------------------------------------------

  void _publish(DateTime now) {
    final SceneId previousScene = _latest.sceneId;
    final AggregatedActivity next = _compute(now);
    _latest = next;
    if (_notifier.value != next) _notifier.value = next;

    // 同级不换（§1.3.3）：情景没变就不 emit——即使 `focusWorkerId` /
    // `statusText` 变了。文字走 `latestNotifier`，动作只认情景。
    if (next.sceneId == previousScene) return;
    if (_controller.hasListener) _controller.add(next);
  }
}
