/// 管家接管的运行时装配：把在场三态、静止窗口与轴二判据拼成一个进程级入口。
///
/// ## 为什么需要一个进程级单例
///
/// 手机上「谁在开车」只有一份事实，但收件箱回收链有两个装配点（轻量层与完整
/// 对话页），另有一个空闲核查在刷看板。三处各建一份在场表，会出现「收件箱说
/// 人在场、看板说已接管」这种自相矛盾的局面，也会让静止窗被重复开两次。
/// 所以本类按进程只建一份，两个装配点取同一个实例。
///
/// ## 它不做什么
///
/// - 不读盘、不发通知、不碰收件箱：那三件事分属设置存储、通知中心与注意力
///   收件箱，各自由装配点调。这里只回答「这一条该走哪个出口」。
/// - 不订阅任何事件总线：信号由装配点递进来，单测因此不需要造总线。
library;

import 'steward_decision.dart';
import 'steward_presence.dart';
import 'steward_settings.dart';
import 'steward_window.dart';

/// 进程级管家判据入口。
class StewardGate {
  StewardGate({
    DateTime Function()? clock,
    StewardTimerScheduler? scheduler,
    StewardSettings initialSettings = StewardSettings.defaults,
  }) : _clock = clock ?? DateTime.now,
       _settings = initialSettings {
    _window = StewardWindow(
      clock: _clock,
      scheduler: scheduler,
      onSilenceElapsed: _onWindowElapsed,
    );
  }

  /// 进程级实例（两个装配点共用；测试用 [resetForTesting] 隔离）。
  static StewardGate? instance;

  /// 取进程级实例，没有就按生产口径建一份。
  static StewardGate ensure({
    DateTime Function()? clock,
    StewardSettings initialSettings = StewardSettings.defaults,
  }) {
    return instance ??= StewardGate(
      clock: clock,
      initialSettings: initialSettings,
    );
  }

  /// 拆掉进程级实例（测试隔离与停机用）。
  static void resetForTesting() {
    instance?.dispose();
    instance = null;
  }

  final DateTime Function() _clock;
  late final StewardWindow _window;

  StewardSettings _settings;

  /// 每条会话当前的在场态。表里没有 = 从没被人工碰过，按 A 态起步（宁可不打扰）。
  final Map<String, StewardPresence> _presence = <String, StewardPresence>{};

  /// 每条会话最后一次人工活动的时刻（发消息 / 敲字 / 批审批）。
  final Map<String, DateTime> _lastHumanActivityAt = <String, DateTime>{};

  /// 出口计数（进诊断快照用，不记正文）。
  final Map<String, int> counters = <String, int>{};

  StewardSettings get settings => _settings;

  /// 设置页改完立刻推一份进来，免得到下一拍才生效。
  void applySettings(StewardSettings next) {
    _settings = next;
  }

  /// 当前在场态（会先按静止窗推一次；到点没被定时器叫醒也照样认）。
  StewardPresence presenceOf(String sessionId) => _presenceFor(sessionId);

  /// 这条会话还在待静默集合里等吗（诊断与测试用）。
  bool isAwaitingSilence(String sessionId) => _window.isArmed(sessionId);

  /// 待静默集合里还有几条（诊断与测试用）。
  int get pendingSilenceCount => _window.pendingCount;

  /// 用户在电脑桌面或手机远控页发出一条正式消息。
  void noteHumanMessage(String sessionId) {
    _noteHumanActivity(sessionId, StewardSignal.humanMessage);
    // 新消息本身就是「已经发了」，静默窗作废：撤掉集合项，等下一轮收尾再开。
    _window.cancel(sessionId);
  }

  /// 输入框编辑信号（本波只有手机本机来源）。
  void noteComposerTyping(String sessionId) {
    _noteHumanActivity(sessionId, StewardSignal.composerTyping);
    // 编辑只顺延，不撤窗：他还在写，说明这一轮的话还没说完。
    _window.postpone(sessionId, at: _clock(), window: _settings.silenceWindow);
  }

  /// 用户亲自批了审批或答了提问。
  void noteApprovalAnswered(String sessionId) {
    _noteHumanActivity(sessionId, StewardSignal.approvalAnswered);
    _window.cancel(sessionId);
  }

  /// 用户主动点停止：永久叫停，直到他再说一句。
  void noteHumanAborted(String sessionId) {
    final String id = _clean(sessionId);
    if (id.isEmpty) return;
    _presence[id] = StewardPresenceRule.next(
      _presenceOf(id),
      StewardSignal.humanAborted,
    );
    _lastHumanActivityAt[id] = _clock();
    _window.cancel(id);
  }

  /// 本轮已收尾（或挂起待答/卡点）：把这条会话排进待静默集合。
  ///
  /// 已经在 C 态的会话不重复开窗：它本来就在等下一次人工动作。
  void noteTurnSettled(String sessionId) {
    final String id = _clean(sessionId);
    if (id.isEmpty) return;
    final StewardPresence current = _presenceOf(id);
    if (current == StewardPresence.humanAborted) return;
    // 已经在管家态的会话不必再开窗：它本来就在等下一次人工动作。
    if (current == StewardPresence.partnerSteward) return;
    // 已经开着窗就不再重新计时：收尾事件会被回收链与看板各报一次，每报一次
    // 都把到点时刻往后推，这个窗就永远到不了点。
    if (_window.isArmed(id)) return;
    final DateTime now = _clock();
    _presence[id] = StewardPresenceRule.next(
      _presenceOf(id),
      StewardSignal.turnSettled,
    );
    _window.arm(
      id,
      lastHumanActivityAt: _lastHumanActivityAt[id] ?? now,
      settledAt: now,
      window: _settings.silenceWindow,
    );
  }

  /// 给定事件类别与风险档，返回唯一出口。
  StewardDecision decide({
    required String sessionId,
    required StewardEventClass eventClass,
    StewardRisk risk = StewardRisk.low,
    bool planChanged = false,
  }) {
    final StewardPresence presence = _presenceFor(_clean(sessionId));
    final StewardDecision decision = StewardDecisionRule.decide(
      StewardDecisionInput(
        presence: presence,
        eventClass: eventClass,
        risk: risk,
        summarizeHostTasks: _settings.summarizeHostTasks,
        planChanged: planChanged,
      ),
    );
    counters.update(decision.wire, (int v) => v + 1, ifAbsent: () => 1);
    counters.update(
      'presence_${presence.wire}',
      (int v) => v + 1,
      ifAbsent: () => 1,
    );
    return decision;
  }

  /// 忘掉一条会话的全部状态（会话被删、归档或换电脑时用）。
  void forget(String sessionId) {
    final String id = _clean(sessionId);
    if (id.isEmpty) return;
    _presence.remove(id);
    _lastHumanActivityAt.remove(id);
    _window.cancel(id);
  }

  /// 清空全部状态（停机与测试隔离用）。
  void reset() {
    _presence.clear();
    _lastHumanActivityAt.clear();
    counters.clear();
    _window.clear();
  }

  void dispose() => reset();

  void _noteHumanActivity(String sessionId, StewardSignal signal) {
    final String id = _clean(sessionId);
    if (id.isEmpty) return;
    _presence[id] = StewardPresenceRule.next(_presenceOf(id), signal);
    _lastHumanActivityAt[id] = _clock();
  }

  StewardPresence _presenceOf(String id) =>
      _presence[id] ?? StewardPresence.humanActive;

  /// 取在场态，顺带把「已经静止满窗但定时器还没排到」的那一步补上。
  StewardPresence _presenceFor(String id) {
    final StewardPresence current = _presenceOf(id);
    if (current == StewardPresence.humanAborted) return current;
    if (!_window.isElapsed(id)) return current;
    return _promote(id);
  }

  StewardPresence _promote(String id) {
    final StewardPresence next = StewardPresenceRule.next(
      _presenceOf(id),
      StewardSignal.silenceElapsed,
    );
    _presence[id] = next;
    // 结论已取走，集合项到此结束：集合空下来就一个定时器都不剩。
    _window.cancel(id);
    return next;
  }

  void _onWindowElapsed(String sessionId) {
    if (_presenceOf(sessionId) == StewardPresence.humanAborted) {
      _window.cancel(sessionId);
      return;
    }
    _promote(sessionId);
  }

  String _clean(String sessionId) => sessionId.trim();
}
