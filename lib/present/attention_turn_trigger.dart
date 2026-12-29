/// 收件箱 → 起一轮的触发点（M5c-3 裁定四，2026-11-16）。
///
/// ## 它补的是什么
///
/// 修前 `AttentionInbox` 里投进去的条目（承诺到点、沉默兜底、报告终态、
/// 作答回投）**只会等用户下一次说话才被取走**：`PartnerConversationRunner.send`
/// 全库只有三个调用点，全部由用户动作驱动。于是契约 `02` §2.12.4
/// 「收到就必须开口一次」在生产不成立——收件箱有货，没人叫它开口。
///
/// 本类每 [interval] 拍一次：收件箱非空且没有正在跑的一轮 → 调 [onWake]
/// 起一轮。**它不 drain、不消费条目**：条目由 runner 在 turn 开始时
/// `_attentionItems()` 自己取走，这里只看长度。
///
/// ## tick 顺序（裁定四写死，不许调换）
///
/// 1. 重入保护：上一拍还没跑完就返回（避免同一批条目起两轮）；
/// 2. 收件箱为空 → [skippedEmpty]++ 返回（不碰条目）；
/// 3. 只剩「随下一次」类条目 → [skippedDigestOnly]++ 返回（**不许叫醒**，
///    契约 `02` §2.12.1「随下一次自己不许叫醒」——条目留队，等它下次开口）；
/// 4. [isBusy] 为真 → [skippedBusy]++ 返回（**不 drain，条目留队**）；
/// 5. 调 [onWake]，[fired]++；
/// 6. 失败（[onWake] 抛）→ [failures]++，按 2 的幂退避
///    （`interval × 2^n`，上限 60 秒）；成功或 [poke] 时退避清零。
///
/// ## 只叫起，不消费（S-10）
///
/// 触发器**从不 drain 收件箱**：它只读 [AttentionInbox.length] 与
/// [AttentionInbox.hasImmediate]，条目由会话运行器在 turn 开始时取走。
/// 这条分工是硬约束——两处都 drain，条目就会被吞在没人读上下文的那一侧，
/// 用户看不到、模型也不知道，表现为「有报告但没人说话」。
///
/// [onWake] 的语义是「起一轮系统轮」：由装配层以系统发声方式起轮、并显式
/// 打开静默许可（见 `02` §2.12.1 静默许可一节）。**静默轮不是失败**：
/// 它照常算 [fired]，不进退避、不记 [failures]；触发器自身也不重入
/// （见 tick 顺序第 1 条），静默轮跑多久都不会叠出第二轮。
///
/// ## 为什么「空」与「只有随下一次」分开计数
///
/// 两件事看起来都是「这一拍没起轮」，含义却相反：空是**没人找它**，
/// 只有摘要类是**有人找但不该叫醒**。合并成一个计数器，诊断串里就只剩
/// 「没起轮」，再也分不清该不该去查投递方。故各记各的，dump 里都出现。
///
/// ## 为什么不放 lib/router
///
/// `lib/router/tools/` 下不许出现 `Timer` / `Future.delayed`
/// （`scripts/check_layering.py` 的工具面禁令）；放 `lib/ui` 又只有对话页能用，
/// 轻量层（`lib/main.dart` 的 `_handleLightweightSubmit`）也要。故落 `lib/present`。
///
/// ## 并发安全
///
/// 靠 runner 自己的 `_tail` 串行队列，不靠 `SessionRegistry.beginTurn`
/// （后者只记当前 dispatcher，不拦并发）。[isBusy] 是**软**保护，用来避免
/// 「用户正在说话时被插一轮」，不是并发闸门。
library;

import 'dart:async';

import '../core/logging/app_logger.dart';
import '../router/attention_inbox.dart';
import '../router/event_batch.dart' show AttentionItem, AttentionKind;

/// 触发点的轮询周期缺省值（裁定四）。
const Duration kDefaultTurnTriggerInterval = Duration(seconds: 2);

/// 失败退避的上限（裁定四）。
const Duration kMaxTurnTriggerBackoff = Duration(seconds: 60);

/// 打字活动静默观察窗口：近 3 秒内有击键即视作正在输入。
const Duration kDefaultTypingQuietWindow = Duration(seconds: 3);

/// 非紧急后台唤醒的打字礼让延迟（落在 3–5 秒礼让区间）。
const Duration kDefaultTypingYieldDelay = Duration(seconds: 4);

/// 收件箱非空时起一轮。
class AttentionTurnTrigger {
  AttentionTurnTrigger({
    required this.inbox,
    required this.onWake,
    this.isBusy,
    this.hasUrgentObservation,
    this.personaKeyOf,
    this.lastTypingAt,
    this.typingQuietWindow = kDefaultTypingQuietWindow,
    this.typingYieldDelay = kDefaultTypingYieldDelay,
    DateTime Function()? clock,
    Duration interval = kDefaultTurnTriggerInterval,
  }) : interval = interval < const Duration(seconds: 1)
           ? const Duration(seconds: 1)
           : interval,
       _clock = clock ?? DateTime.now;

  /// 看的那个收件箱（生产用 `AttentionInbox.instance`）。
  final AttentionInbox inbox;

  /// 起一轮。**由装配层注入**：它要拿到 `PartnerConversationRunner`，
  /// 而 runner 的持有者只有对话页与轻量层。
  ///
  /// 可被 [rebind] 换掉：两个装配点都要用同一条链，而「现在该由谁起轮」
  /// 随页面开关变化。
  Future<void> Function() onWake;

  /// 「现在有正在跑的一轮吗」。为 null 时视为永远不忙。
  Future<bool> Function()? isBusy;

  /// 是否存在紧急观察偏离候选（仅当有紧急偏离时允许跳过 `hasImmediate` 闸门）。
  bool Function()? hasUrgentObservation;

  /// 当前 Runner 所属人格。为空时保持旧的全量判断。
  String? Function()? personaKeyOf;

  /// 读取最近一次聊天输入框击键时刻；为空时读取进程级 [noteUserTyping] 记录。
  DateTime? Function()? lastTypingAt;

  /// 距上次击键小于此窗口时触发非紧急后台唤醒礼让。
  final Duration typingQuietWindow;

  /// 非紧急后台唤醒礼让延迟时长（默认 4 秒，落在 3–5 秒区间）。
  final Duration typingYieldDelay;

  final Duration interval;
  final DateTime Function() _clock;

  /// 进程级最近一次输入框击键时刻（供所有聊天输入框上报，打字礼让读取）。
  static DateTime? _sharedLastTypingAt;

  /// 上报一次用户在聊天输入框的击键活动。
  static void noteUserTyping([DateTime? at]) {
    _sharedLastTypingAt = at ?? DateTime.now();
  }

  /// 仅供测试清理进程级击键时间戳。
  static void resetTypingActivityForTesting() {
    _sharedLastTypingAt = null;
  }

  static DateTime? _readSharedLastTypingAt() => _sharedLastTypingAt;

  /// 进程级共享实例（两个装配点各调一次 [ensureStarted]，谁先到谁建）。
  static AttentionTurnTrigger? _shared;

  /// 进程级共享实例（只读；未装配时为 null）。
  static AttentionTurnTrigger? get shared => _shared;

  /// 装配并启动进程级共享实例。**幂等**。
  ///
  /// 两处（对话页、轻量层）只能有一条：两条会各自读同一个收件箱长度，
  /// 同一批条目被叫两轮（收件箱按 id 去重能挡住重复投递，但回复会多一次）。
  /// ## 为什么后到的装配点要能改写回调
  ///
  /// 收件箱只有一条链（进程级），但「谁起这一轮」有两个候选：完整对话页
  /// 与轻量层。先到的那个建链，后到的若只能 `start()` 而不改写回调，
  /// 就会出现「用户在对话页里，链却仍指向轻量层」——而轻量层此时没有
  /// runner（用户没用过原生输入），判忙恒真，兜底永远不响。
  /// 故每次装配都 [rebind] 一次：最后装配的那个点负责起轮。
  static AttentionTurnTrigger ensureStarted({
    required AttentionInbox inbox,
    required Future<void> Function() onWake,
    Future<bool> Function()? isBusy,
    bool Function()? hasUrgentObservation,
    String? Function()? personaKeyOf,
    DateTime Function()? clock,
    Duration interval = kDefaultTurnTriggerInterval,
  }) {
    final AttentionTurnTrigger? existing = _shared;
    if (existing != null) {
      existing.rebind(
        onWake: onWake,
        isBusy: isBusy,
        hasUrgentObservation: hasUrgentObservation,
        personaKeyOf: personaKeyOf,
      );
      existing.start();
      return existing;
    }
    return _shared = AttentionTurnTrigger(
      inbox: inbox,
      onWake: onWake,
      isBusy: isBusy,
      hasUrgentObservation: hasUrgentObservation,
      personaKeyOf: personaKeyOf,
      clock: clock,
      interval: interval,
    )..start();
  }

  /// 停掉并丢弃共享实例（测试隔离与重连用；**页面 dispose 不调用**，裁定 C9）。
  static void resetShared() {
    _shared?.stop();
    _shared = null;
    _sharedLastTypingAt = null;
  }

  Timer? _timer;
  bool _ticking = false;

  int _ticks = 0;
  int _fired = 0;
  int _skippedEmpty = 0;
  int _skippedDigestOnly = 0;
  int _skippedTyping = 0;
  int _skippedBusy = 0;
  int _skippedBackoff = 0;
  int _failures = 0;

  /// 连续失败次数（成功或 [poke] 清零）。
  int _consecutiveFailures = 0;

  /// 退避到期时刻；null 表示当前不受退避限制。
  DateTime? _nextAllowedAt;

  /// 打字礼让截止时刻；null 表示当前未在礼让。
  DateTime? _typingYieldUntil;

  bool get isRunning => _timer != null;
  int get tickCount => _ticks;

  /// 累计起了几轮。
  int get fired => _fired;

  /// 累计因收件箱为空跳过的拍数。
  int get skippedEmpty => _skippedEmpty;

  /// 累计因「队列里只有随下一次类条目」跳过的拍数（契约 `02` §2.12.1）。
  int get skippedDigestOnly => _skippedDigestOnly;

  /// 累计因「用户近 3 秒内正在打字」对非紧急后台唤醒礼让的拍数。
  int get skippedTyping => _skippedTyping;

  /// 累计因有轮在跑跳过的拍数。
  int get skippedBusy => _skippedBusy;

  /// 累计因退避跳过的拍数。
  int get skippedBackoff => _skippedBackoff;

  /// 累计失败次数。
  int get failures => _failures;

  /// 当前退避间隔（没在退避时为 [Duration.zero]）。
  Duration get backoff {
    if (_consecutiveFailures == 0) return Duration.zero;
    final int factor = 1 << (_consecutiveFailures - 1).clamp(0, 6);
    final Duration raw = interval * factor;
    return raw > kMaxTurnTriggerBackoff ? kMaxTurnTriggerBackoff : raw;
  }

  /// 启动。**幂等**（`_timer ??=`）：页面重复 initState 不会造出第二个 Timer。
  void start() {
    _timer ??= Timer.periodic(interval, (Timer _) {
      unawaited(tick());
    });
  }

  /// 停止（测试隔离 / 重连前显式重置用）。页面 dispose **不调用**。
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// 换掉「谁起轮」：页面开关时把链指向当前活着的那个装配点。
  ///
  /// 不清计数器、不停定时器：这是同一条链换了执行者，不是重开一条。
  void rebind({
    required Future<void> Function() onWake,
    Future<bool> Function()? isBusy,
    bool Function()? hasUrgentObservation,
    String? Function()? personaKeyOf,
  }) {
    this.onWake = onWake;
    this.isBusy = isBusy;
    if (hasUrgentObservation != null) {
      this.hasUrgentObservation = hasUrgentObservation;
    }
    if (personaKeyOf != null) {
      this.personaKeyOf = personaKeyOf;
    }
  }

  /// 投递之后即时叫一次（不等下一拍），并清掉退避。
  ///
  /// 为什么要清退避：退避是「模型那边连着失败」的自我保护，而投递是一条
  /// **新事件**——它可能正是失败的原因消失的证据（例如宿主刚回来）。
  Future<void> poke() async {
    _consecutiveFailures = 0;
    _nextAllowedAt = null;
    await tick();
  }

  /// 跑一拍。返回本拍是否真的起了一轮。
  Future<bool> tick() async {
    if (_ticking) return false;
    _ticking = true;
    _ticks++;
    try {
      final DateTime now = _clock();
      final DateTime? allowedAt = _nextAllowedAt;
      if (allowedAt != null && now.isBefore(allowedAt)) {
        _skippedBackoff++;
        return false;
      }
      final bool urgentObs = hasUrgentObservation?.call() ?? false;
      final String? personaKey = personaKeyOf?.call();
      final int pendingLength = personaKey == null
          ? inbox.length
          : inbox.lengthFor(personaKey);
      // 1. 空队列：不碰条目，也不叫它开口（紧急偏离除外）。
      if (pendingLength == 0 && !urgentObs) {
        _skippedEmpty++;
        return false;
      }
      // 2. 只剩随下一次类：投了摘要不等于有人找，照样不叫醒（紧急偏离除外）。
      //    条目留队，等它下次自己开口时一并说明（02 §2.12.1）。
      final bool hasImmediate = personaKey == null
          ? inbox.hasImmediate
          : inbox.hasImmediateFor(personaKey);
      if (!hasImmediate && !urgentObs) {
        _skippedDigestOnly++;
        return false;
      }
      // 2b. 打字礼让：用户近 3 秒内有击键时，对非紧急后台唤醒延迟 3–5 秒礼让，
      //     避免打断输入并便于合并到同一轮自然接话；审批/提醒/承诺/紧急项不礼让。
      if (!_hasUrgentPending(urgentObs, personaKey)) {
        final DateTime? typedAt = (lastTypingAt ?? _readSharedLastTypingAt)();
        if (typedAt != null) {
          final Duration sinceTyping = now.difference(typedAt);
          if (!sinceTyping.isNegative && sinceTyping < typingQuietWindow) {
            final DateTime candidateUntil = typedAt.add(typingYieldDelay);
            if (_typingYieldUntil == null ||
                candidateUntil.isAfter(_typingYieldUntil!)) {
              _typingYieldUntil = candidateUntil;
            }
            _skippedTyping++;
            return false;
          }
        }
        final DateTime? yieldUntil = _typingYieldUntil;
        if (yieldUntil != null && now.isBefore(yieldUntil)) {
          _skippedTyping++;
          return false;
        }
        _typingYieldUntil = null;
      } else {
        _typingYieldUntil = null;
      }
      // 3. 有轮在跑：条目留队，等这一轮结束。
      final Future<bool> Function()? busy = isBusy;
      if (busy != null) {
        bool running = false;
        try {
          running = await busy();
        } catch (error) {
          // 判不出忙不忙时按「忙」处理：宁可晚一轮，也不插队。
          AppLogger.instance.w(
            '起轮前判忙失败 type=${error.runtimeType}',
            tag: LogTag.router,
          );
          running = true;
        }
        if (running) {
          _skippedBusy++;
          return false;
        }
      }
      // 4. 起一轮。
      try {
        await onWake();
      } catch (error) {
        _failures++;
        _consecutiveFailures++;
        _nextAllowedAt = now.add(backoff);
        AppLogger.instance.w(
          '收件箱起轮失败 连续=$_consecutiveFailures '
          '退避=${backoff.inSeconds}s type=${error.runtimeType}',
          tag: LogTag.router,
        );
        return false;
      }
      _fired++;
      _consecutiveFailures = 0;
      _nextAllowedAt = null;
      return true;
    } finally {
      _ticking = false;
    }
  }

  bool _hasUrgentPending(bool urgentObs, String? personaKey) {
    if (urgentObs) return true;
    final Iterable<AttentionItem> pending = personaKey == null
        ? inbox.pendingItems
        : inbox.pendingItemsFor(personaKey);
    for (final AttentionItem item in pending) {
      if (item.urgent ||
          item.kind == AttentionKind.approvalRequest ||
          item.kind == AttentionKind.reminderDue ||
          item.kind == AttentionKind.promiseOrSilence) {
        return true;
      }
    }
    return false;
  }

  /// 诊断导出。
  List<String> dumpForDiagnostics() => <String>[
    'ticks=$_ticks fired=$_fired skippedEmpty=$_skippedEmpty '
        'skippedDigestOnly=$_skippedDigestOnly '
        'skippedTyping=$_skippedTyping '
        'skippedBusy=$_skippedBusy skippedBackoff=$_skippedBackoff '
        'failures=$_failures',
  ];
}
