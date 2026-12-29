import 'dart:async';

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/worker_assignment_store.dart';
import '../data/partner_control_prefs_store.dart';
import '../remote/host_ask_bridge.dart';
import '../router/attention_inbox.dart';
import '../router/event_batch.dart';
/// 审批/提问的「按轨道拉注意力」层（契约 `06` §6.4.7）。
///
/// 两条轨道：
/// - 轨道 A: 伙伴创建的工作线会话，0 秒立推;
/// - 轨道 B: 其余会话（用户自开、无工作线行）按档位等待。
///
/// 档位允许档位 60/180/300/600 秒, 默认 60; 不再有「0 = 立即投」或「0 = 关闭」。
/// 答复即撤销、子会话拼主会话标题前缀、同一 eventId 幂等; 前台防打扰由外部回调判定。
/// 同会话 10 秒内的多张卡合并一次提醒, 合并只影响提醒次数, 不改变逐条待答计数。
class HostAskDebounce {
  HostAskDebounce({
    required this.mirrorStore,
    AttentionInbox? inbox,
    DateTime Function()? clock,
    int Function()? debounceSeconds,
    HostAskTimerFactory? timerFactory,
    this.isUserForeground,
  }) : _inbox = inbox ?? AttentionInbox.instance,
       _clock = clock ?? DateTime.now,
       // 命名形参不能以下划线开头，只能这样接。
       // ignore: prefer_initializing_formals
       _debounceSeconds = debounceSeconds,
       _timerFactory = timerFactory ?? _defaultTimerFactory;

  /// 镜像与工作线只读入口（判轨道 A、取标题与父会话）。
  final HostSessionMirrorStore mirrorStore;

  final AttentionInbox _inbox;
  final DateTime Function() _clock;

  /// 每次现读（契约 `08`：改完立即生效、不缓存）。
  final int Function()? _debounceSeconds;

  final HostAskTimerFactory _timerFactory;

  /// 人此刻是否正盯着这条会话的远控页（只暂缓这一条会话）。
  ///
  /// 无状态、现读：由调用方注入远控在场的比对，本层不认识那个类。
  /// null 即「一律当作没人看着」。
  final bool Function(String sessionId)? isUserForeground;

  StreamSubscription<List<HostAskEntry>>? _sub;

  int _generation = 0;

  /// 每个 eventId 的最新状态（`changes` 是整表快照，这里存最近一次）。
  final Map<String, HostAskStatus> _status = <String, HostAskStatus>{};

  /// 每个 eventId 的最新条目（到点时要用它取 summary 与 sessionId）。
  final Map<String, HostAskEntry> _entries = <String, HostAskEntry>{};

  /// 在飞的防抖计时器。
  final Map<String, Timer> _timers = <String, Timer>{};

  /// 已投递过的 eventId（同一条请求只拉一次注意力）。
  final Set<String> _fired = <String>{};

  /// 最近一次整表快照（离页重扫用；页面销毁或解绑时清空）。
  List<HostAskEntry> _lastEntries = const <HostAskEntry>[];

  /// 按会话统计的待答条数（`list_all_sessions` 的 pendingAsksCount 来源）。
  final Map<String, int> _pendingBySession = <String, int>{};

  bool get isListening => _sub != null;

  /// 接上审批桥。重复调用先摘旧的（换 client 时随 rebind 一起换）。
  void bind(Stream<List<HostAskEntry>> changes) {
    unbind();
    _sub = changes.listen(
      _onEntries,
      onError: (Object error, StackTrace _) {
        AppLogger.instance.w(
          '审批防抖: 审批桥事件流错误 ${AppLogger.summarizeError(error)}',
          tag: LogTag.worker,
        );
      },
    );
  }

  /// 摘掉订阅并清掉所有计时器（dispose 前必调，否则计时器会在页面销毁后开火）。
  void unbind() {
    _generation++;
    unawaited(_sub?.cancel());
    _sub = null;
    for (final Timer timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _fired.clear();
    _status.clear();
    _entries.clear();
    _lastEntries = const <HostAskEntry>[];
    _pendingBySession.clear();
    HostAskPendingCounter.shared.clear();
  }

  /// 终态：摘订阅 + 清计时器。
  void dispose() => unbind();

  /// 某会话当前待答条数（没观测到就是 0）。
  int pendingAsksCountOf(String sessionId) => _pendingBySession[sessionId] ?? 0;

  void _onEntries(List<HostAskEntry> entries) {
    _lastEntries = List<HostAskEntry>.unmodifiable(entries);
    final Map<String, int> counts = <String, int>{};
    final Set<String> present = <String>{};

    for (final HostAskEntry entry in entries) {
      final String eventId = entry.request.eventId;
      if (eventId.isEmpty) continue;
      present.add(eventId);
      _status[eventId] = entry.status;
      _entries[eventId] = entry;

      if (!entry.isPending) {
        // 已答 / 已过期：撤销计时，绝不补投。
        _timers.remove(eventId)?.cancel();
        continue;
      }

      final String sessionId = entry.request.sessionId;
      if (sessionId.isNotEmpty) {
        counts[sessionId] = (counts[sessionId] ?? 0) + 1;
      }

      if (_fired.contains(eventId) || _timers.containsKey(eventId)) continue;
      unawaited(_scheduleFor(eventId, entry));
    }

    // 整表快照里彻底消失的请求：计时器一并清掉（不投，因为没证据说它还悬着）。
    for (final String eventId in _timers.keys.toList()) {
      if (!present.contains(eventId)) {
        _timers.remove(eventId)?.cancel();
      }
    }
    for (final String eventId in _status.keys.toList()) {
      if (!present.contains(eventId)) _status.remove(eventId);
    }
    for (final String eventId in _entries.keys.toList()) {
      if (!present.contains(eventId)) _entries.remove(eventId);
    }
    // 撤销后同一 eventId 被重投是全新的一条：必须放开投递去重键。
    _fired.removeWhere((String eventId) => !present.contains(eventId));

    _pendingBySession
      ..clear()
      ..addAll(counts);
    HostAskPendingCounter.shared.updateAll(counts);
  }

  /// 人切离远控页时调用：按最近快照重扫悬决项，已超阈值且切离后不再前台的立刻补推。
  ///
  /// 不能只重放 [`_onEntries`]：在飞的计时器会让重放直接早退。这里显式撤计时、
  /// 重判前台与窗值，按剩余时间重挂或立即投递。
  void rescanPending() {
    for (final HostAskEntry entry in List<HostAskEntry>.of(_lastEntries)) {
      final String eventId = entry.request.eventId;
      if (eventId.isEmpty || _status[eventId] != HostAskStatus.pending) continue;
      if (_fired.contains(eventId)) continue;
      final HostAskEntry? current = _entryOf(eventId);
      if (current == null || !current.isPending) continue;
      final String sessionId = current.request.sessionId;
      if (sessionId.isEmpty) continue;

      // 离页/重连即补推：先撤掉暂缓用的计时器，已超阈值的立刻 0 秒穿透立推，
      // 尚未超时的按轨道或剩余秒数重挂。
      _timers.remove(eventId)?.cancel();
      if (_status[eventId] != HostAskStatus.pending) continue;
      if (_fired.contains(eventId) || _timers.containsKey(eventId)) continue;
      final Duration remaining = _remainingFor(current);
      if (remaining <= Duration.zero) {
        unawaited(_fire(eventId));
      } else {
        unawaited(_scheduleWithRemaining(eventId, current, remaining));
      }
    }
  }

  Future<void> _scheduleWithRemaining(
    String eventId,
    HostAskEntry entry,
    Duration remaining,
  ) async {
    final int generation = _generation;
    final bool fast = await _isFastLane(entry.request.sessionId);
    if (generation != _generation) return;
    if (_status[eventId] != HostAskStatus.pending) return;
    if (_fired.contains(eventId) || _timers.containsKey(eventId)) return;
    if (_entryOf(eventId) == null) return;
    if (fast) {
      unawaited(_fire(eventId));
      return;
    }
    final int secs = (remaining.inMilliseconds / 1000).ceil();
    _armTimer(eventId, secs < 1 ? 1 : secs);
  }

  /// 按服务端原始创建时刻与阈值重算剩余等待；负或零即表示已超时，应当立刻穿透。
  Duration _remainingFor(HostAskEntry entry) {
    final Duration threshold = Duration(seconds: _effectiveSeconds());
    final Duration rawElapsed = _clock().difference(entry.request.receivedAt);
    final Duration elapsed = rawElapsed.isNegative ? Duration.zero : rawElapsed;
    return threshold - elapsed;
  }

  /// 轨道判定：异步读行之后必须再次确认这一条仍可投递，防止等待期间被答复或重绑。
  Future<void> _scheduleFor(String eventId, HostAskEntry entry) async {
    final int generation = _generation;
    final bool fast = await _isFastLane(entry.request.sessionId);
    if (generation != _generation) return;
    if (_status[eventId] != HostAskStatus.pending) return;
    if (_fired.contains(eventId) || _timers.containsKey(eventId)) return;
    if (_entryOf(eventId) == null) return;
    if (fast) {
      unawaited(_fire(eventId));
      return;
    }
    final Duration remaining = _remainingFor(entry);
    if (remaining <= Duration.zero) {
      unawaited(_fire(eventId));
      return;
    }
    final int secs = (remaining.inMilliseconds / 1000).ceil();
    _armTimer(eventId, secs < 1 ? 1 : secs);
  }

  /// 轨道 A 的整行与血缘判定：自身或其祖先根会话（含换壳链）绑定伙伴派活行即 0 秒立推。
  Future<bool> _isFastLane(String sessionId) async {
    final String start = sessionId.trim();
    if (start.isEmpty) return false;
    final WorkerAssignmentStore assignments = WorkerAssignmentStore(
      db: mirrorStore.db,
      clock: _clock,
    );
    final List<String> queue = <String>[start];
    final Set<String> visited = <String>{start};
    int hops = 0;
    try {
      while (queue.isNotEmpty && hops <= 8) {
        final String current = queue.removeAt(0);
        hops++;
        final WorkerAssignmentRow? direct = await mirrorStore.rowOf(current);
        if (direct != null) return true;
        final WorkerAssignmentRow? matched =
            await assignments.findBySessionOrHandedOff(current);
        if (matched != null) return true;

        final HostSessionMirrorRow? mirror =
            await mirrorStore.mirrorOf(current);
        if (mirror == null) continue;
        for (final String? candidate in <String?>[
          mirror.dispatchedParentId,
          mirror.rootSessionId,
          mirror.handedOffToSessionId,
        ]) {
          final String next = (candidate ?? '').trim();
          if (next.isNotEmpty && visited.add(next)) {
            queue.add(next);
          }
        }
      }
    } catch (error) {
      AppLogger.instance.w(
        '审批防抖: 读工作归属失败，按默认档处理 '
        '${AppLogger.summarizeError(error)}',
        tag: LogTag.worker,
      );
      return false;
    }
    return false;
  }

  /// 档位取值：允许值之外与小于 1 的值兜底为默认档并记一条 W 日志（不含正文）。
  int _effectiveSeconds({bool clamp = false}) {
    final int raw = _debounceSeconds?.call() ??
        kPartnerHostAskDebounceDefaultSeconds;
    if (raw <= 0 || !kPartnerHostAskDebounceChoices.contains(raw)) {
      AppLogger.instance.w(
        '审批防抖: 档位 $raw 不在允许档位，按 $kPartnerHostAskDebounceDefaultSeconds 秒处理',
        tag: LogTag.worker,
      );
      return kPartnerHostAskDebounceDefaultSeconds;
    }
    // 前台让路与离页重扫的重挂窗最少 1 秒，避免 0 秒空转。
    return clamp && raw < 1 ? 1 : raw;
  }

  void _armTimer(String eventId, int seconds) {
    if (_timers.containsKey(eventId)) return;
    _timers[eventId] = _timerFactory(
      Duration(seconds: seconds < 1 ? 1 : seconds),
      () => unawaited(_fire(eventId)),
    );
  }

  Future<void> _fire(String eventId) async {
    _timers.remove(eventId)?.cancel();
    if (_status[eventId] != HostAskStatus.pending) return;
    if (_fired.contains(eventId)) return;

    final HostAskEntry? anchorEntry = _entryOf(eventId);
    if (anchorEntry == null) return;
    final String sessionId = anchorEntry.request.sessionId;
    if (sessionId.isEmpty) return;

    // await 期间可能已被答复：所有轨道都要从这里再确认一次 pending。
    if (_status[eventId] != HostAskStatus.pending) return;

    if (isUserForeground?.call(sessionId) ?? false) {
      // 人正盯着这一条会话: 原位就看得见, 不投也不烧掉, 挂回计时器等人离开。
      _armTimer(eventId, _effectiveSeconds(clamp: true));
      AppLogger.instance.i(
        '审批防抖: 会话 $sessionId 正被远控页看着，先不拉注意力',
        tag: LogTag.worker,
      );
      return;
    }

    // 同会话 10 秒窗内的多张卡只叫一次人; 待答条数仍逐条统计。
    final List<HostAskEntry> merged = _entries.values
        .where((HostAskEntry e) {
          if (e.request.sessionId != sessionId) return false;
          if (_status[e.request.eventId] != HostAskStatus.pending) return false;
          if (_fired.contains(e.request.eventId)) return false;
          final Duration delta = e.request.receivedAt
              .difference(anchorEntry.request.receivedAt)
              .abs();
          return delta <= const Duration(seconds: 10);
        })
        .toList()
      ..sort((HostAskEntry a, HostAskEntry b) {
        final int byTime = a.request.receivedAt.compareTo(b.request.receivedAt);
        return byTime != 0
            ? byTime
            : a.request.eventId.compareTo(b.request.eventId);
      });
    if (merged.isEmpty) return;

    final HostAskEntry first = merged.first;
    final String firstId = first.request.eventId;
    // 写 _fired 之前再确认这些条目仍是 pending, 避免把已答的卡一起烧掉。
    for (final HostAskEntry e in merged) {
      if (_status[e.request.eventId] != HostAskStatus.pending) return;
    }

    final String firstText = await _textFor(first);
    if (_status[firstId] != HostAskStatus.pending) return;
    final int extra = merged.length - 1;
    final String text = extra > 0 ? '$firstText（另有 $extra 条）' : firstText;
    final bool offered = _inbox.offerText(
      id: 'ask-$firstId',
      kind: AttentionKind.approvalRequest,
      text: text,
      arrivedAt: _clock(),
    );
    for (final HostAskEntry e in merged) {
      final String id = e.request.eventId;
      if (_status[id] != HostAskStatus.pending) continue;
      _fired.add(id);
      _timers.remove(id)?.cancel();
    }
    if (!offered) {
      AppLogger.instance.i(
        '审批防抖: ask-$firstId 已在收件箱，不重复投',
        tag: LogTag.worker,
      );
    }
  }

  HostAskEntry? _entryOf(String eventId) => _entries[eventId];

  /// 文案: 顶层会话直说标题; 子会话点明来自哪个主会话(契约 `02` §2.8.6 软协同)。
  Future<String> _textFor(HostAskEntry entry) async {
    final String sessionId = entry.request.sessionId;
    final String summary = entry.request.summary;
    String title = '';
    String? parentId;
    try {
      final HostSessionMirrorRow? mirror =
          await mirrorStore.mirrorOf(sessionId);
      title = (mirror?.title ?? '').trim();
      parentId = mirror?.dispatchedParentId;
    } catch (error) {
      // 镜像读失败不影响提醒本身: 用 id 前缀兜底, 不编标题。
      AppLogger.instance.w(
        '审批防抖: 读镜像失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.worker,
      );
    }
    final String self = title.isEmpty ? _shortId(sessionId) : title;

    final String? parent = (parentId ?? '').trim().isEmpty ? null : parentId;
    if (parent == null) {
      return '会话《$self》需要你处理：$summary';
    }
    String parentTitle = '';
    try {
      parentTitle = ((await mirrorStore.mirrorOf(parent))?.title ?? '').trim();
    } catch (_) {
      parentTitle = '';
    }
    final String host = parentTitle.isEmpty ? _shortId(parent) : parentTitle;
    return '来自主会话《$host》的子任务《$self》需要你处理：$summary';
  }

  static String _shortId(String id) =>
      id.length <= 8 ? id : id.substring(0, 8);

  static Timer _defaultTimerFactory(Duration duration, void Function() action) =>
      Timer(duration, action);
}

/// 计时器工厂（测试注入用，生产即 `Timer`）。
typedef HostAskTimerFactory =
    Timer Function(Duration duration, void Function() action);

/// 进程级「当前悬着的审批/提问条数」快照。
///
/// 唯一写入方是 [HostAskDebounce]（每次收到 `HostAskBridge.changes` 整表时刷新）；
/// 唯一读方是 `list_all_sessions` 的 `pendingAsksCount` 键（经
/// `HostSessionViewAdapter`）。同步 getter 是硬要求: 工具面不许 await,
/// 也不许为了这一列去开 RPC。没接上审批桥时读数为 0。
class HostAskPendingCounter {
  HostAskPendingCounter._();

  static final HostAskPendingCounter shared = HostAskPendingCounter._();

  final Map<String, int> _counts = <String, int>{};

  /// 所有会话的待答总数; 保留给旧调用方兼容, 不作为每会话事实来源。
  int get value => _counts.values.fold<int>(0, (int sum, int v) => sum + v);

  /// 某会话自身的待答条数（没观测到就是 0）。
  int valueOf(String sessionId) => _counts[sessionId] ?? 0;

  /// 测试用: 回到初值。
  void clear() => _counts.clear();

  /// 兼容旧写入口: 没有 sessionId 的全局值不进入 per-session 真源。
  @Deprecated('用 updateAll(Map<String,int>) 维护真 per-session 计数')
  void update(int pending) {
    if (pending <= 0) clear();
  }

  /// 用整表快照替换每个会话自身的计数; 负数夹到 0。
  void updateAll(Map<String, int> counts) {
    _counts
      ..clear()
      ..addEntries(counts.entries.map(
        (MapEntry<String, int> e) => MapEntry<String, int>(
          e.key,
          e.value < 0 ? 0 : e.value,
        ),
      ));
  }
}
