/// 宿主链路健康桥（D65；契约 `02` §2.12.1「系统健康的生产者是壳侧链路桥」）。
///
/// ## 它补的是什么
///
/// 链路断掉这件事只有壳层知道：`RemoteSessionPort.stateChanges` 进 `failed` 时，
/// 上游留下一条给排障用的英文诊断，而伙伴（模型那一侧）看不到这条流。
/// 于是「宿主连不上」在它那里是一片空白——用户问「你在干嘛」时它照样说在等你，
/// 这就是契约 §2.12.1 说的「远程不可达不许伪装 `working`」的壳侧缺口。
///
/// 本桥把 `failed` 翻译成一条 [AttentionKind.systemHealth]（摘要层），
/// 伙伴下次开口时一并说明。**它不叫醒伙伴**：摘要层本来就该等下一次，
/// `lib/present/attention_turn_trigger.dart::tick()` 的分级门会挡住它。
///
/// ## 为什么 `lib/present` 可以 import `lib/remote`
///
/// `scripts/check_layering.py` 只禁两件事：`lib/observe/**` 不许 import
/// `lib/present/**`，`lib/data/**` 不许 import `lib/present/**` 与 `lib/app/**`。
/// `lib/present/**` → `lib/remote/**` 不在禁令里（present 本来就是装配层的下游，
/// 它读 remote 的**状态流**，不碰传输实现）。本文件是全仓第一处这么写的文件：
/// 若后续要把这层依赖收紧，请先改 `check_layering.py` 再改这里，**不要**反向在
/// remote 层造一个「健康事件」出口——那会让 remote 反过来依赖 Router 的事件类型。
///
/// ## 为什么一次故障只投一条、恢复不投
///
/// 链路的重试会把 `failed` 反复推进来（每次重连失败一次）。每条都投就是把同一个
/// 坏消息刷成十遍，而「已经好了」不需要说：恢复之后下一次真实事件自己会证明链路
/// 可用，补一条「已经好了」纯属噪音。故本桥只挡 `_reportedThisFailure`：
/// 进入 `failed` 说一次，收到任何非 `failed` 状态复位，下一次故障再投一条。
///
/// ## 为什么正文里不带英文、错误码与路径
///
/// 这条正文会进模型上下文，再进入它的话术。上游的 `message` / `code` 是给排障的
/// 人看的（`RPC_TIMEOUT`、`eof`、状态码），混进去就成了伙伴嘴里的黑话：用户看不懂，
/// 模型还可能照着念。故正文只按 [HostLinkErrorKind] 分七档说人话，细节留在
/// `AppLogger`（也只记类型，不记原文）。
library;

import 'dart:async';

import '../core/logging/app_logger.dart';
import '../remote/host_link.dart';
import '../router/attention_inbox.dart';
import '../router/event_batch.dart';

/// 把一次链路故障翻译成给伙伴看的一句话（纯中文，不含错误码与路径）。
///
/// 七档对 [HostLinkErrorKind] 一一对应；`null`（壳层拿不到 lastError）与
/// [HostLinkErrorKind.other] 共用一个兜底句——这两种情况下真正该知道的
/// 「连不上」是同一件事，分得再细也只是把内部差异漏给用户。
String describeHostLinkFailure(HostLinkErrorKind? kind) {
  switch (kind) {
    case HostLinkErrorKind.notConfigured:
      return '还没配电脑，伙伴现在只能在本机干活';
    case HostLinkErrorKind.unreachable:
      return '连不上电脑了，正在重试';
    case HostLinkErrorKind.authRequired:
      return '电脑那边要重新授权才能连';
    case HostLinkErrorKind.hostOffline:
      return '电脑没在跑，等它起来';
    case HostLinkErrorKind.identityMismatch:
      return '电脑身份对不上，连不了';
    case HostLinkErrorKind.incompatible:
      return '电脑端版本对不上，连不了';
    case HostLinkErrorKind.other:
    case null:
      return '电脑连接断了';
  }
}

/// 链路故障条目的统一后缀。
///
/// 写死一句「这一条不打断你」的原因：伙伴看到一条系统健康事件时容易顺势开口
/// 汇报，而这正是本桥要避免的（摘要类不许当门铃）。把规则写在正文里，
/// 让它在组话术时看得见。
const String kHostLinkFailureSuffix = '（这一条不打断你，下次开口时一并说明）';

/// 链路状态 → 收件箱的翻译器。
class HostLinkHealthBridge {
  HostLinkHealthBridge({
    required this.inbox,
    required this.states,
    this.lastErrorOf,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// 进程级在任链路桥（v1.3-W4 断连起点真值：仅在 `start()` 挂上、`stop()` 摘掉）。
  static HostLinkHealthBridge? _shared;
  static HostLinkHealthBridge? get shared => _shared;

  /// 条目投这里（生产用 `AttentionInbox.instance`）。
  final AttentionInbox inbox;

  /// 上游状态流（生产用 `RemoteSessionPort.stateChanges`）。
  final Stream<HostLinkState> states;

  /// 读「最近一次失败的原因」；null 表示壳层没有这个能力。
  final HostLinkError? Function()? lastErrorOf;

  final DateTime Function() _clock;

  StreamSubscription<HostLinkState>? _subscription;

  /// 这一次故障是否已经说过了（进入 failed 置位，任何非 failed 状态复位）。
  bool _reportedThisFailure = false;

  bool _connected = false;
  bool _everConnected = false;
  DateTime? _lastDisconnectedAt;

  int _reported = 0;

  /// 上一次故障条目用掉的毫秒戳（保证两次故障的 id 不同）。
  int _lastFailureStamp = 0;

  /// 累计投出几条（诊断与用例读数）。
  int get reported => _reported;

  /// 是否已订阅（幂等形态的观测点）。
  bool get isStarted => _subscription != null;

  /// 当前链路是否处于 `connected`。
  bool get isConnected => _connected;

  /// 本轮断连起点（进入异常断线时记录，回到 `connected` 后由消费方清零）。
  DateTime? get lastDisconnectedAt => _lastDisconnectedAt;

  /// 消费完重连简报后立即清掉断连起点，保证一个重连周期只开一次窗。
  void clearDisconnectedAt() {
    _lastDisconnectedAt = null;
  }

  /// 开始订阅。**幂等**：重复调用不会造出第二条订阅。
  void start() {
    _shared = this;
    _subscription ??= states.listen(
      _onState,
      onError: (Object error) {
        // 状态流出错不等于链路故障：不投条目，只留类型。
        AppLogger.instance.w(
          '链路健康桥收流失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
          tag: LogTag.router,
        );
      },
    );
  }

  /// 停止订阅（重装 port 前必须调，否则两个桥会同时订阅两代 port 的流）。
  Future<void> stop() async {
    if (identical(_shared, this)) _shared = null;
    final StreamSubscription<HostLinkState>? sub = _subscription;
    _subscription = null;
    await sub?.cancel();
  }

  /// 清计数与挡板（测试隔离用）。
  void resetForTest() {
    _reportedThisFailure = false;
    _connected = false;
    _everConnected = false;
    _lastDisconnectedAt = null;
    _reported = 0;
    _lastFailureStamp = 0;
  }

  void _onState(HostLinkState state) {
    if (state == HostLinkState.connected) {
      _connected = true;
      _everConnected = true;
      _reportedThisFailure = false;
      return;
    }
    _connected = false;
    if (state == HostLinkState.failed ||
        state == HostLinkState.reconnecting ||
        _everConnected) {
      _lastDisconnectedAt ??= _clock();
    }
    if (state != HostLinkState.failed) {
      // 任何非 failed 状态都算「这一轮故障过去了」：下一次 failed 再说一次。
      _reportedThisFailure = false;
      return;
    }
    if (_reportedThisFailure) return;
    _reportedThisFailure = true;

    final DateTime at = DateTime.now();
    final String text =
        '${describeHostLinkFailure(lastErrorOf?.call()?.kind)}$kHostLinkFailureSuffix';
    final bool accepted = inbox.offerText(
      id: 'host-link-failed:${_stampFor(at)}',
      kind: AttentionKind.systemHealth,
      text: text,
      arrivedAt: at,
    );
    if (accepted) _reported++;
  }

  /// 故障条目的时间戳：正常就是进入 failed 的毫秒数。
  ///
  /// 同一毫秒里连进两次 `failed`（重连抖动）时顺延 1 毫秒：否则两条会共用
  /// 一个 id 被收件箱去重吞掉，读数就成了「两次故障只说了一次」。
  int _stampFor(DateTime at) {
    final int ms = at.millisecondsSinceEpoch;
    final int stamp = ms > _lastFailureStamp ? ms : _lastFailureStamp + 1;
    _lastFailureStamp = stamp;
    return stamp;
  }
}
