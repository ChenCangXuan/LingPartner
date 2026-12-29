/// 开口期限看门狗（D46；契约 `02` §2.11.1 的 `promise_or_silence`）。
///
/// 每 [interval] 拍一次，**先承诺后兜底**：有到点承诺就投一条承诺事件并兑现，这一拍不再
/// 投兜底；没有到点承诺就对每条在途派活按「周期跟随」判到期，同拍多条合批成一条。
/// 周期跟随见裁定 2026-12-12 与契约 `02` §2.5.2、§2.12.4：阈值与宿主 `assets/host_kit/lib/progress_nudge.mjs::effectiveNudgeThresholds` 同源：
/// 以用户档位 `progressNudgeMinutes`（默认 7 分钟）为基准，按 [kCycleFollowMultipliers]
/// 依次放大并封顶 `max(base, 15)`，再叠 [kCycleFollowGrace] 宽限——默认 10 → 13 → 18。
/// 计时锚点**只认真实汇报落库时刻**（[ActiveAssignmentSnapshot.baselineAt]）；修前拿
/// 「宿主最近活动」当旁证，根会话每 30 秒前移一次就把档位清回首档，等子任务时活动冻结
/// 又立刻催一轮。现保留 [hostActivityAt] 只为兼容既有装配与单测编译，不参与任何判定。
///
/// 收到新汇报只清零倒计时并**推进**周期档位（0 → 1 → 2，绝不退回 0），健康长任务零抢跑；
/// 超过宽限仍无新汇报则转入失期巡检（首失在 0/1 档时下一档 15 分钟，随后稳定每 30 分钟；
/// 首失已在 2 档则直接 30 分钟），不终止、不发终止话术。同拍多条到期合并成**一条**带全部
/// 事实（标题、静默分钟数、子任务运行态）的条目，避免连环起轮与被收件箱单槽上限挤压；
/// 无工作线归属（`worklineId == null`）的定点提醒不再整拍闭麦，只有**显式绑定到该任务**
/// 的未到期承诺才跳过该条任务。上限与档位每拍读一次（`02` §2.12.4「改完即生效」），读
/// 失败回落默认并留 WARN；进程级常驻，[start] 幂等，页面 dispose **不** stop。
library;

import 'dart:async';
import 'dart:convert';

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/speak_promise_store.dart';
import '../data/partner_silence_limit_store.dart';
import '../data/session_history_store.dart';
import '../router/attention_inbox.dart';
import '../router/event_batch.dart';
import '../router/session_entry_json.dart';
import '../router/session_window.dart';
import '../router/speak_promise_ledger.dart';

part 'speak_deadline_cycle.dart';
part 'speak_deadline_promises.dart';

/// 沉默上限的合法区间与缺省值（裁定二：5–60 分钟，默认 15）。
const Duration kMinSilenceLimit = Duration(minutes: 5);
const Duration kMaxSilenceLimit = Duration(minutes: 60);
const Duration kDefaultSilenceLimit = Duration(minutes: 15);

/// 周期跟随的消化宽限、默认基准与放大封顶（分钟）。
const Duration kCycleFollowGrace = Duration(minutes: 3);
const int kCycleFollowDefaultBaseMinutes = 7;
const int kCycleFollowBackoffCapMinutes = 15;

/// 用户档位的合法区间（分钟）。
const int kCycleFollowMinBaseMinutes = 3;
const int kCycleFollowMaxBaseMinutes = 30;

/// 与宿主同源的倍率表（第 0/1/2 档依次放大）。
const List<double> kCycleFollowMultipliers = <double>[1.0, 10 / 7, 15 / 7];

/// 失期巡检两档：首档 15 分钟，稳态 30 分钟（不终止）。
const Duration kOverdueMissedFirstStep = Duration(minutes: 15);
const Duration kOverdueMissedSteadyStep = Duration(minutes: 30);

/// 轮询周期缺省值（裁定 2026-12-12 收紧到 15 秒）。
const Duration kDefaultWatchInterval = Duration(seconds: 15);

/// 承诺到点 + 周期跟随超时兜底看门狗。
class SpeakDeadlineWatch {
  SpeakDeadlineWatch({
    required this.inbox,
    SpeakPromiseLedger? promises,
    DateTime Function()? clock,
    Duration interval = kDefaultWatchInterval,
    Duration silenceLimit = kDefaultSilenceLimit,
    this.silenceLimitReader,
    this.progressNudgeMinutesReader,
    this.lastSpokeAt,
    this.hasWorkingLine,
    this.activeAssignmentsReader,
    this.isRemoteHostOnline,
    this.hostActivityAt,
    this.sessionId = defaultSessionId,
    this._personaKey,
    this._personaKeyReader,
  }) :
       promises = promises ?? SpeakPromiseLedger.instance,
       interval = interval < const Duration(seconds: 1)
           ? const Duration(seconds: 1)
           : interval,
       // 上限必须校验（裁定二）：配到 0 会让每一拍都叫，配到一天等于没有兜底。
       silenceLimit = _checkedSilenceLimit(silenceLimit),
       _clock = clock ?? DateTime.now,
       // 计时起点取构造时刻：否则基线会漂到「启动后第一拍」，白等一拍。
       _startedAt = (clock ?? DateTime.now)();

  /// 主对话会话 id（与 `PartnerSessionIds.mainConversation` 同值）。这里写字面量而不
  /// import `lib/router/session_ids.dart`：本文件已经有三处 router 依赖，会话 id 再引一次
  /// 会让「谁是主对话」出现第四个来源。值由测试对拍。
  static const String defaultSessionId = 'partner-main';
  final AttentionInbox inbox;
  final SpeakPromiseLedger promises;
  final Duration interval;

  /// 距上次开口多久算「该兜底了」。**只接受 5–60 分钟**；注入 reader 时只在没读到时生效。
  final Duration silenceLimit;

  /// 每拍读一次的用户上限（D66）。返回 null 表示「这一拍没读到」。
  final Future<Duration?> Function()? silenceLimitReader;

  /// 每拍读一次的用户轻推档位（分钟），读不到回落默认基线。与宿主 `progress_nudge.mjs`
  /// 读同一个偏好键，两边阈值才会同步缩放；抄一份数字进来就会与宿主错位抢跑。
  final Future<int?> Function()? progressNudgeMinutesReader;

  /// 读「上次开口时刻」（null = 还没开口过或读不到）与「有没有在跑的工作线」。
  final Future<DateTime?> Function()? lastSpokeAt;
  final Future<bool> Function()? hasWorkingLine;

  /// 读取当前所有在途任务快照（注入后启用周期跟随超时兜底）。
  final Future<List<ActiveAssignmentSnapshot>> Function()?
  activeAssignmentsReader;

  /// 判断远程宿主当前是否在线；离线时自动停止并清空远程任务超时状态。
  final bool Function()? isRemoteHostOnline;

  /// **兼容保留，不参与任何判定**：修前它把「宿主最近活动」当计时旁证，根会话每 30 秒
  /// 一次活动就把档位清回首档，等待子任务时活动冻结又立刻催一轮。
  final DateTime? Function(String sessionId)? hostActivityAt;
  final String sessionId;

  /// 当前伙伴归属。装配读取器后每拍取最新值，切伙伴不会停在首次甲。
  String? _personaKey;
  String? Function()? _personaKeyReader;
  String? get personaKey => _personaKeyReader?.call() ?? _personaKey;
  final DateTime Function() _clock;

  /// 进程级共享实例（两个装配点各调一次 [ensureStarted]，谁先到谁建）。
  static SpeakDeadlineWatch? _shared;

  /// 进程级共享实例（只读；未装配时为 null）。
  static SpeakDeadlineWatch? get shared => _shared;

  /// 装配并启动进程级共享实例。**幂等**（同 `ReportInboxFeed.ensureStarted`）：两条链各建
  /// 一个会让同一段失期被叫两次，承诺到点也会被第一只兑现、第二只扑空。页面 dispose 不 stop。
  static SpeakDeadlineWatch ensureStarted({
    required AttentionInbox inbox,
    SpeakPromiseLedger? promises,
    Future<DateTime?> Function()? lastSpokeAt,
    Future<bool> Function()? hasWorkingLine,
    Future<List<ActiveAssignmentSnapshot>> Function()? activeAssignmentsReader,
    bool Function()? isRemoteHostOnline,
    DateTime? Function(String sessionId)? hostActivityAt,
    DateTime Function()? clock,
    Duration interval = kDefaultWatchInterval,
    Duration silenceLimit = kDefaultSilenceLimit,
    Future<Duration?> Function()? silenceLimitReader,
    Future<int?> Function()? progressNudgeMinutesReader,
    String sessionId = defaultSessionId,
    String? personaKey,
    String? Function()? personaKeyReader,
  }) {
    final SpeakDeadlineWatch? existing = _shared;
    if (existing != null) {
      existing._updatePersonaBinding(
        personaKey: personaKey,
        personaKeyReader: personaKeyReader,
      );
      existing.start();
      return existing;
    }
    return _shared = SpeakDeadlineWatch(
      inbox: inbox,
      promises: promises,
      lastSpokeAt: lastSpokeAt,
      hasWorkingLine: hasWorkingLine,
      activeAssignmentsReader: activeAssignmentsReader,
      isRemoteHostOnline: isRemoteHostOnline,
      clock: clock,
      interval: interval,
      silenceLimit: silenceLimit,
      silenceLimitReader: silenceLimitReader,
      progressNudgeMinutesReader: progressNudgeMinutesReader,
      hostActivityAt: hostActivityAt,
      sessionId: sessionId,
      personaKey: personaKey,
      personaKeyReader: personaKeyReader,
    )..start();
  }

  /// 停掉并丢弃共享实例（测试隔离与重连用；**页面 dispose 不调用**）。
  static void resetShared() {
    _shared?.stop();
    _shared = null;
  }
  Timer? _timer;
  bool _ticking = false;

  /// 没有历史可依据时的计时起点（构造时刻，在初始化列表里算好）。
  final DateTime _startedAt;
  String? _lastSilenceId;
  bool _sawZeroWorking = false;
  DateTime? _resumedWorkingAt;
  int _lastWorkingCount = 0;

  /// 每条在途任务的周期跟随状态（键为任务 id）。
  final Map<String, _AssignmentCycleState> _cycleStates =
      <String, _AssignmentCycleState>{};
  final Map<String, String> _sessionIdByAssignment = <String, String>{};
  final Map<String, _PromiseRetryState> _promiseRetries =
      <String, _PromiseRetryState>{};
  int _snapshotRevision = 0;
  int _ticks = 0;
  int _promisesDelivered = 0;
  int _promisesOffered = 0;
  int _skippedPromiseRetry = 0;
  int _silencesDelivered = 0;
  int _overdueWakesDelivered = 0;
  int _overdueTimersClearedCount = 0;
  int _cancelledByArrivalCount = 0;
  int _skippedNoWorkingLine = 0;
  int _skippedNotDue = 0;
  int _skippedPromisePending = 0;
  bool get isRunning => _timer != null;
  int get tickCount => _ticks;
  int get promisesDelivered => _promisesDelivered;
  int get promisesOffered => _promisesOffered;
  int get silencesDelivered => _silencesDelivered;
  int get overdueWakesDelivered => _overdueWakesDelivered;
  int get overdueTimersClearedCount => _overdueTimersClearedCount;
  int get lastWorkingCount => _lastWorkingCount;

  /// 因「收到真实新汇报」而取消的待触发超时次数（零抢跑的观测点）。
  int get cancelledByArrivalCount => _cancelledByArrivalCount;

  /// 在途周期跟随状态条数。
  int get pendingOverdueTimerCount => _cycleStates.length;

  /// 立即清空所有待触发的超时状态（一键急停、全部任务结案、`working == 0` 或全部进入
  /// 等用户状态时调用），并重置沉默起算防误报标记。
  void cancelAllPendingOverdueTimers() {
    _snapshotRevision++;
    _cycleStates.clear();
    _sessionIdByAssignment.clear();
    inbox.recheckPending();
    _lastSilenceId = null;
    _lastWorkingCount = 0;
    _sawZeroWorking = true;
    _resumedWorkingAt = null;
    _overdueTimersClearedCount++;
  }

  /// 撤销单条任务或根会话的陈旧超时状态（用户已在掌控面/远控面/电脑端处置时调用）。
  void cancelOverdueForTarget(String assignmentOrSessionId) {
    final String key = assignmentOrSessionId.trim();
    if (key.isEmpty) return;
    _snapshotRevision++;
    final Set<String> toRemove = <String>{key};
    for (final MapEntry<String, String> entry
        in _sessionIdByAssignment.entries) {
      if (entry.value == key) toRemove.add(entry.key);
    }
    bool removedAny = false;
    for (final String id in toRemove) {
      if (_cycleStates.remove(id) != null) removedAny = true;
      _sessionIdByAssignment.remove(id);
    }
    inbox.recheckPending();
    if (removedAny) _overdueTimersClearedCount++;
  }

  /// 没有在途工作线可判时统一收尾：清空待触发状态并计一次跳过。
  int _abortNoWork() {
    cancelAllPendingOverdueTimers();
    _skippedNoWorkingLine++;
    return 0;
  }

  /// 启动。**幂等**：重复调用不会造出第二个 Timer。
  void start() {
    _timer ??= Timer.periodic(interval, (Timer _) {
      unawaited(tick());
    });
  }

  /// 停止（测试隔离 / 重连前显式重置用）。页面 dispose **不调用它**。
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// 跑一拍。返回本拍投进收件箱的条数（0 或 1）。公开是为了让测试与诊断面板能确定性
  /// 推一拍，不必等 Timer。
  Future<int> tick() async {
    if (_ticking) return 0;
    _ticking = true;
    _ticks++;
    try {
      final DateTime now = _clock();

      // ---- 1. 承诺为先 ----
      final List<SpeakPromise> due = await promises.due(now);
      if (due.isNotEmpty) {
        final int offered = await _offerDuePromises(due, now);
        // 承诺到点这一拍**不投兜底**：两件事同时发生时应先说承诺的那句。
        return offered;
      }
      final Future<List<ActiveAssignmentSnapshot>> Function()? activeReader =
          activeAssignmentsReader;
      if (activeReader != null) {
        return await _tickAssignments(now, activeReader);
      }

      // ---- 2. 经典沉默兜底（未注入在途任务读口时的老路径） ----
      //
      // 这条路没有任务级归属，只能整拍等：已有许诺还没到期就投兜底，等于同一件事
      // 叫两次（契约 `02` §2.12.4「以承诺为先」）。
      if (await promises.pendingCount > 0) {
        _skippedPromisePending++;
        return 0;
      }
      return await _tickClassicSilence(now);
    } finally {
      _ticking = false;
    }
  }

  /// 锁屏动作触发的即时补投，与定时看门狗共用同一份去重和退避状态。
  Future<int> offerDuePromisesNow() async {
    final DateTime now = _clock();
    final List<SpeakPromise> due = await promises.due(now);
    if (due.isEmpty) return 0;
    return _offerDuePromises(due, now);
  }

  /// 收到工作线事件要撤回失效项，即使这一轮刚好先处理预约提醒也不会留下旧催促。
  Future<void> refreshPendingAssignments() async {
    final reader = activeAssignmentsReader;
    if (reader == null || (_cycleStates.isEmpty && !_ticking)) return;
    final revision = ++_snapshotRevision;
    try {
      final active = await reader();
      if (revision == _snapshotRevision) _syncAssignments(active);
    } catch (error) {
      AppLogger.instance.w(
        '刷新待处理提醒失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
  }

  List<ActiveAssignmentSnapshot> _syncAssignments(
    List<ActiveAssignmentSnapshot> active,
  ) {
    final bool remoteOnline = isRemoteHostOnline?.call() ?? true;
    final tracked = {for (final a in active) if (!a.waitingUser) a.id: a};
    if (tracked.isEmpty) {
      _abortNoWork();
      return const [];
    }
    _cycleStates.removeWhere((id, _) => !tracked.containsKey(id));
    _sessionIdByAssignment.removeWhere((id, _) => !tracked.containsKey(id));
    final actionable = <ActiveAssignmentSnapshot>[];
    for (final a in tracked.values) {
      final sid = a.sessionId?.trim();
      final ready = a.kind == 'local' || (remoteOnline &&
          (a.runningConfirmed || a.verifyWaitingChild != null));
      if (ready) actionable.add(a);
      if (_cycleStates.containsKey(a.id)) {
        final state = _stateOf(a);
        // 保留复查时刻，防止断线一拍后从首次超时重新开始；延后中的旧条目则永久失效。
        if (!ready || _sessionIdByAssignment[a.id] != sid) {
          state.invalidatedThrough = state.wakeSeq;
        }
      }
      if (sid != null && sid.isNotEmpty) {
        _sessionIdByAssignment[a.id] = sid;
      } else {
        _sessionIdByAssignment.remove(a.id);
      }
    }
    _lastWorkingCount = actionable.length;
    inbox.recheckPending();
    return actionable;
  }

  /// 周期跟随超时兜底（注入 [activeAssignmentsReader] 后的主路径）。与经典沉默兜底的关键
  /// 差别：这里**不因「还有未到期承诺」整拍早退**，只跳过显式绑定到该条任务的承诺。
  Future<int> _tickAssignments(
    DateTime now,
    Future<List<ActiveAssignmentSnapshot>> Function() reader,
  ) async {
    // 任何超时判定前必须严格校验存在在途推进中的工作线（working > 0），
    // working == 0 时立即清零待触发状态，杜绝空载误报。
    final revision = _snapshotRevision;
    final workingCheck = hasWorkingLine;
    if (workingCheck != null && !await workingCheck()) {
      return revision == _snapshotRevision ? _abortNoWork() : 0;
    }
    final active = await reader();
    if (revision != _snapshotRevision) return 0;
    final actionable = _syncAssignments(active);
    if (actionable.isEmpty) return 0;
    final int baseMinutes = await _resolveProgressNudgeMinutes();
    final pending = <String>{
      for (final entry in inbox.pendingItems.whereType<_OverdueNotice>())
        for (final part in entry.parts) part.id,
    };
    bool checkedChild = false;
    final List<_DueAssignment> dueItems = <_DueAssignment>[];
    for (final ActiveAssignmentSnapshot item in actionable) {
      if (pending.contains(item.id)) continue;
      // 只跳过**显式绑定到这条任务**的未到期承诺；无归属的定点提醒不屏蔽兜底。
      if ((await promises.pendingFor(item.id)).isNotEmpty) {
        _skippedPromisePending++;
        continue;
      }
      if (revision != _snapshotRevision) return 0;
      final _AssignmentCycleState state = _stateOf(item);
      final _AssignmentThreshold threshold = _thresholdOf(state, baseMinutes);
      final Duration elapsed = now.difference(threshold.reference);
      if (elapsed < threshold.wait) {
        _skippedNotDue++;
        continue;
      }
      final verify = item.verifyWaitingChild;
      if (!item.runningConfirmed && verify != null) {
        // 每拍至多核实一条，失败不催、按原周期限频，不另开轮询。
        if (checkedChild || (state.nextChildCheck?.isAfter(now) ?? false)) continue;
        checkedChild = true;
        state.nextChildCheck = now.add(threshold.wait);
        try {
          if (!await verify().timeout(const Duration(seconds: 2))) continue;
        } on Object {
          continue;
        }
        if (revision != _snapshotRevision) return 0;
      }
      dueItems.add((
        item: item,
        state: state,
        wait: threshold.wait,
        elapsed: elapsed,
        baseMinutes: baseMinutes,
      ));
    }
    if (dueItems.isEmpty || revision != _snapshotRevision) return 0;
    dueItems.removeWhere((d) => !_canDeliver(d.item));
    return dueItems.isEmpty ? 0 : _deliverDue(_clock(), dueItems);
  }

  /// 取（必要时新建 / 推进）一条任务的周期跟随状态。
  _AssignmentCycleState _stateOf(ActiveAssignmentSnapshot item) {
    final _AssignmentCycleState? existing = _cycleStates[item.id];
    if (existing == null) {
      // 首见：已汇报过的从第 1 档起算（宿主那边也拉长过一轮），没汇报过的从第 0 档。
      final _AssignmentCycleState created = _AssignmentCycleState(
        lastReportAt: item.baselineAt,
        cycleStage: item.hasReported ? 1 : 0,
        progressSignature: item.progressSignature,
      );
      _cycleStates[item.id] = created;
      return created;
    }
    final bool substantive = item.progressSignature != null
        ? existing.progressSignature != item.progressSignature
        : item.baselineAt.isAfter(existing.lastReportAt);
    if (substantive) {
      // 只有实质变化才清零倒计时、清掉失期记录并推进档位（绝不退回 0）。
      // 心跳、读目录、重复报告与同一计划换说法都不改变签名。
      existing.progressSignature = item.progressSignature;
      existing.lastReportAt = item.baselineAt;
      existing.cycleStage = (existing.cycleStage + 1)
          .clamp(0, kCycleFollowMultipliers.length - 1)
          .toInt();
      existing.missedCount = 0;
      existing.nextChildCheck = null;
      existing.lastOverdueWakeAt = null;
      _cancelledByArrivalCount++;
      AppLogger.instance.d(
        '汇报到达取消超时兜底 assignment=${item.id} '
        'cycleStage=${existing.cycleStage} missed=0 decision=cancelledByArrival',
        tag: LogTag.router,
      );
    }
    return existing;
  }

  /// 一条任务本拍适用的参考时刻与阈值。
  _AssignmentThreshold _thresholdOf(_AssignmentCycleState state, int base) {

    if (state.missedCount == 0) {
      // 还没失期：按「最近一次汇报 + 周期跟随阈值」判。
      return (
        reference: state.lastReportAt,
        wait: cycleFollowThresholdFor(
          baseMinutes: base,
          cycleStage: state.cycleStage,
        ),
      );
    }
    // 已经失期：按「上次唤醒 + 失期巡检档」判，与汇报时刻解耦。
    return (
      reference: state.lastOverdueWakeAt ?? state.lastReportAt,
      wait: missedOverdueStepFor(
        cycleStage: state.cycleStage,
        missedCount: state.missedCount,
      ),
    );
  }

  bool _canDeliver(ActiveAssignmentSnapshot item) =>
      (item.kind == 'local' || (isRemoteHostOnline?.call() ?? true)) &&
      (item.stillActive?.call() ?? true);

  _ReminderPart _partOf(_DueAssignment d, DateTime at) {
    final item = d.item;
    final sid = item.sessionId?.trim();
    final session = sid == null || sid.isEmpty ? '' : ' 会话=$sid';
    final baseline = d.state.lastReportAt;
    final elapsed = at.difference(baseline).inMinutes;
    final basis = item.hasReported ? '距最近收到汇报' : '自创建尚未收到汇报，已过';
    final last = d.state.lastOverdueWakeAt;
    final check = last == null
        ? '本次提醒阈值 ${d.wait.inMinutes} 分钟'
        : '距上次提醒 ${at.difference(last).inMinutes} 分钟，复查间隔 ${d.wait.inMinutes} 分钟';
    final title = item.title.trim().replaceAll(RegExp(r'[\r\n]+'), ' ');
    final label = title.isEmpty ? '' : '「$title」';
    final nextSeq = d.state.wakeSeq + 1;
    return (
      id: item.id,
      body: '${_kindLabelOf(item)}$label 工作线=${item.id}$session，'
          '$basis $elapsed 分钟（$check）${_subagentHintOf(item)}。',
      stillDue: () =>
          identical(_cycleStates[item.id], d.state) &&
          d.state.wakeSeq == nextSeq &&
          d.state.invalidatedThrough < nextSeq &&
          d.state.lastReportAt == baseline &&
          _sessionIdByAssignment[item.id] == (sid == '' ? null : sid) &&
          _canDeliver(item),
    );
  }

  /// 同拍只投一条，分项记录真实收报时长和提醒间隔；跨日再取也不改时间。
  int _deliverDue(DateTime now, List<_DueAssignment> dueItems) {
    final first = dueItems.first;
    final id = dueItems.length == 1
        ? 'overdue:${first.item.id}:c${first.state.cycleStage}'
          ':m${first.state.missedCount}:$_overdueWakesDelivered'
        : 'overdue:batch:${now.millisecondsSinceEpoch}:${dueItems.length}';
    final accepted = inbox.offer(_OverdueNotice(
      id, now, [for (final d in dueItems) _partOf(d, now)],
    ));
    if (!accepted) return 0;
    for (final _DueAssignment d in dueItems) {
      d.state.missedCount++;
      d.state.wakeSeq++;
      d.state.lastOverdueWakeAt = now;
      _overdueWakesDelivered++;
      AppLogger.instance.i(
        '超时兜底唤醒 assignment=${d.item.id} cycleStage=${d.state.cycleStage} '
        'session=${d.item.sessionId ?? '-'} arrivedAt=${now.toUtc().toIso8601String()} '
        'missed=${d.state.missedCount} elapsedMin=${d.elapsed.inMinutes} '
        'sinceReportMin=${now.difference(d.state.lastReportAt).inMinutes} '
        'thresholdMin=${d.wait.inMinutes} baseNudgeMin=${d.baseMinutes} '
        'subagents=${d.item.runningSubagentCount} decision=fired',
        tag: LogTag.router,
      );
    }
    _silencesDelivered++;
    return 1;
  }
  String _kindLabelOf(ActiveAssignmentSnapshot item) =>
      item.kind == 'local' ? '本机任务' : '远程任务';

  /// 子任务事实提示：运行中优先报数量，其次报等待态；都没有就不写。
  String _subagentHintOf(ActiveAssignmentSnapshot item) {
    if (item.runningSubagentCount > 0) {
      return '（当前有 ${item.runningSubagentCount} 个子任务在运行）';
    }
    if (item.waitingChildren) return '（当前正在等待子任务）';
    return '';
  }

  /// 经典沉默兜底（没有在途任务读口时的老路径，判据与注入前逐字一致）。
  Future<int> _tickClassicSilence(DateTime now) async {
    final Future<bool> Function()? working = hasWorkingLine;
    if (working == null || !await working()) return _abortNoWork();
    if (_sawZeroWorking) {
      _sawZeroWorking = false;
      _resumedWorkingAt = now;
    }
    _lastWorkingCount = 1;
    final Future<DateTime?> Function()? reader = lastSpokeAt;
    DateTime? last;
    if (reader != null) {
      try {
        last = await reader();
      } catch (error) {
        // 读不到就当没有基线（用构造时刻），不让一次读库失败关掉兜底。
        AppLogger.instance.w(
          '上次开口时刻读取失败 type=${error.runtimeType}',
          tag: LogTag.router,
        );
        last = null;
      }
    }
    DateTime baseline = last ?? _startedAt;
    final DateTime? resumedAt = _resumedWorkingAt;
    if (resumedAt != null && baseline.isBefore(resumedAt)) {
      baseline = resumedAt;
    }
    // 每拍读一次用户上限（D66）：改完即生效。
    final Duration limit = await _resolveLimit();
    if (now.difference(baseline) < limit) {
      _skippedNotDue++;
      return 0;
    }
    final String id = 'silence:${baseline.millisecondsSinceEpoch}';
    if (id == _lastSilenceId) {
      _skippedNotDue++;
      return 0;
    }
    final int minutes = now.difference(baseline).inMinutes;
    final bool accepted = inbox.offerText(
      id: id,
      kind: AttentionKind.promiseOrSilence,
      text: '沉默 $minutes 分钟：工作线仍在跑，该开口说一句了',
      arrivedAt: now,
    );
    if (!accepted) return 0;
    _lastSilenceId = id;
    _silencesDelivered++;
    return 1;
  }

  /// 诊断导出（不含正文以外的内部结构）。
  List<String> dumpForDiagnostics() => <String>[
    'ticks=$_ticks promises=$_promisesDelivered offered=$_promisesOffered '
        'silences=$_silencesDelivered '
        'overdue=$_overdueWakesDelivered cancelledByArrival=$_cancelledByArrivalCount',
    'skippedNoWorkingLine=$_skippedNoWorkingLine skippedNotDue=$_skippedNotDue '
        'skippedPromisePending=$_skippedPromisePending '
        'skippedPromiseRetry=$_skippedPromiseRetry',
    'lastSilence=${_lastSilenceId ?? '-'}',
    'promises: ${promises.dumpForDiagnostics().length} 条',
  ];

  /// 结构化诊断快照（面板与排障用；键名稳定，值都是可打印标量）。
  Map<String, Object?> diagnosticSnapshot() => <String, Object?>{
    'ticks': _ticks,
    'promisesDelivered': _promisesDelivered,
    'promisesOffered': _promisesOffered,
    'promisesPendingRetry': _promiseRetries.length,
    'silencesDelivered': _silencesDelivered,
    'overdueWakesDelivered': _overdueWakesDelivered,
    'cancelledByArrival': _cancelledByArrivalCount,
    'overdueTimersCleared': _overdueTimersClearedCount,
    'skipped': <int>[_skippedNoWorkingLine, _skippedNotDue, _skippedPromisePending],
    'workingCount': _lastWorkingCount,
    'assignments': <Map<String, Object?>>[
      for (final MapEntry<String, _AssignmentCycleState> e
          in _cycleStates.entries)
        <String, Object?>{
          'id': e.key,
          'cycleStage': e.value.cycleStage,
          'missedCount': e.value.missedCount,
          'wakeSeq': e.value.wakeSeq,
          'lastReportAt': e.value.lastReportAt.toIso8601String(),
          'lastOverdueWakeAt': e.value.lastOverdueWakeAt?.toIso8601String(),
        },
    ],
  };


  /// 本拍生效的轻推档位（分钟）：读到 null 或抛异常回落默认基线并留 WARN；越界值（含 0
  /// 关闭）交给 [cycleFollowThresholdFor] 统一回落默认基线。
  Future<int> _resolveProgressNudgeMinutes() async {
    final Future<int?> Function()? reader = progressNudgeMinutesReader;
    if (reader == null) return kCycleFollowDefaultBaseMinutes;
    try {
      final int? minutes = await reader();
      return minutes ?? kCycleFollowDefaultBaseMinutes;
    } catch (error) {
      AppLogger.instance.w(
        '进度轻推档位读取失败，按默认 $kCycleFollowDefaultBaseMinutes 分钟兜底 '
        'type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return kCycleFollowDefaultBaseMinutes;
    }
  }

  /// 本拍生效的沉默上限：读到合法值用它，读到 null 用 [silenceLimit]，越界或抛异常回落
  /// [kDefaultSilenceLimit] 并留 WARN。
  Future<Duration> _resolveLimit() async {
    final Future<Duration?> Function()? reader = silenceLimitReader;
    if (reader == null) return silenceLimit;
    Duration? value;
    try {
      value = await reader();
    } catch (error) {
      // 读偏好失败不该让兜底停摆：用默认值继续叫，并留一条可归因的 WARN。
      AppLogger.instance.w(
        '沉默上限读取失败，按默认兜底 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return kDefaultSilenceLimit;
    }
    if (value == null) return silenceLimit;
    if (value < kMinSilenceLimit || value > kMaxSilenceLimit) {
      AppLogger.instance.w(
        '沉默上限越界，按默认 15 分钟兜底 '
        'seconds=${value.inSeconds} 允许区间=300–3600',
        tag: LogTag.router,
      );
      return kDefaultSilenceLimit;
    }
    return value;
  }
  static Duration _checkedSilenceLimit(Duration value) {
    if (value < kMinSilenceLimit || value > kMaxSilenceLimit) {
      throw ArgumentError.value(
        value,
        'silenceLimit',
        '沉默上限只接受 5–60 分钟（裁定二）',
      );
    }
    return value;
  }
}

/// 构造「每拍读一次用户偏好」的沉默上限读取器（D66；**两个装配点共用**）。两处入口都调
/// [SpeakDeadlineWatch.ensureStarted]，而它**幂等**——谁先起谁锁定构造参数，放一个函数里
/// 两处口径只能一样，否则页面先起的设备会**永久**留在旧口径上。
Future<Duration?> Function() silenceLimitReaderFromPrefs({
  Duration Function()? fallback,
  PartnerSilenceLimitStore? store,
}) {
  final PartnerSilenceLimitStore reader = store ?? PartnerSilenceLimitStore();
  final Duration Function() orDefault =
      fallback ?? () => kDefaultSilenceLimit;
  return () async {
    final int? minutes = await reader.readMinutes();
    return minutes == null ? orDefault() : Duration(minutes: minutes);
  };
}

/// 从会话历史里读「上次开口时刻」：partner 行里 `kind == 'assistant'` 且正文非空的最大
/// `updated_at`（近似：写入与说出口在正常路径上同一次写库）。读不到返回 null，不抛。
Future<DateTime?> lastSpokenAtFromHistory(
  PartnerSessionHistoryStore store, {
  String sessionId = SpeakDeadlineWatch.defaultSessionId,
}) async {
  try {
    final List<PartnerHistoryRowSnapshot> rows = await store
        .payloadsWithUpdatedAtOf(sessionId);
    DateTime? latest;
    for (final PartnerHistoryRowSnapshot row in rows) {
      final SessionEntry? entry = decodeSessionEntry(row.payload);
      if (entry == null) continue;
      if (entry.kind != SessionEntryKind.assistant) continue;
      if (entry.text.trim().isEmpty) continue;
      if (latest == null || row.updatedAt.isAfter(latest)) {
        latest = row.updatedAt;
      }
    }
    return latest;
  } catch (error) {
    AppLogger.instance.w(
      '会话历史读取失败（上次开口时刻） type=${error.runtimeType}',
      tag: LogTag.router,
    );
    return null;
  }
}
