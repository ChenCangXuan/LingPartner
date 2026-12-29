/// 远端流租约账本（v1.7 W1 并发流预算）。
///
/// 一台宿主同时只允许有限条活动流。账本只做配额与身份去重，不排队：
/// 满额即返回 null，由调用方决定退避还是降级。
///
/// 额度恒等式：事件槽与跟随槽分区，互不串用。
/// 跟随额度由前台保留区与后台保留区相加推导，不另写死总数。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'remote_traffic_meter.dart';

enum StreamPurpose { events, sessionFollow, workspaceFollow, jobFollow, observe, probe }

enum StreamPriority { foreground, observe, background }

enum StreamLeaseSlot { events, foreground, background }

/// 一条租约的身份键。代际是键的一部分，旧代租约不得跨代复用。
class StreamLeaseKey {
  const StreamLeaseKey(this.generation, this.purpose, this.sessionId, this.endpoint);

  final int generation;
  final StreamPurpose purpose;
  final String sessionId;
  final String endpoint;

  @override
  bool operator ==(Object other) =>
      other is StreamLeaseKey &&
      other.generation == generation &&
      other.purpose == purpose &&
      other.sessionId == sessionId &&
      other.endpoint == endpoint;

  @override
  int get hashCode => Object.hash(generation, purpose, sessionId, endpoint);
}

/// 一条活动流的租约。引用归零即由账本移出表，调用方负责 cancel 订阅。
class StreamLease {
  StreamLease(this.key, this.priority, this.slot, this.lastUsedAt)
    : refs = 1,
      foregroundRefs = priority == StreamPriority.foreground ? 1 : 0;

  final StreamLeaseKey key;
  final StreamPriority priority;

  /// 这条租约此刻记在哪个分区。前台持有者全部退出后会被降到后台分区，
  /// 否则观察器替用户「看着」的会话会一直占着前台保留位。
  StreamLeaseSlot slot;
  int refs;
  DateTime lastUsedAt;

  /// 其中有多少份引用来自前台持有者（端口为打开中的会话开的流）。
  ///
  /// 观察器复用同一把租约时只加 [refs] 不加这个计数：它随时可以放手，
  /// 不该让租约赖在前台分区里。
  int foregroundRefs;

  /// 自有订阅句柄（端口自己申请租约时写入；账本回收时一并取消）。
  StreamSubscription<Object?>? subscription;

  /// 复用租约的附加订阅：同一把租约被多个调用方复用时，各自挂自己的句柄。
  ///
  /// 只有 [subscription] 一个字段时，复用方会互相覆写，代际回收只能取消到最后
  /// 写入的那一条，另一条流在旧连接上一直挂着（回收后仍占远端额度）。
  /// 这里按列表收，回收时逐条取消。
  final List<StreamSubscription<Object?>> _attachments =
      <StreamSubscription<Object?>>[];

  /// 代际回收标记：待回收的租约不再接受 retain。
  bool recycling = false;

  /// 账本注入的归零回调（调用方自行 cancel，账本不持有订阅生命周期）。
  void Function(StreamLease)? _onZero;

  /// 租约失效回调：代际回收、额度回收或引用归零时逐条通知。
  ///
  /// 订阅被账本直接取消时不会触发调用方的 onDone，界面会停在「已连接」的假象里；
  /// 调用方挂这个回调把状态拉回「连接被重建」，并清掉自己手里的死订阅。
  final List<void Function(StreamLease)> _goneListeners =
      <void Function(StreamLease)>[];

  /// 挂一个失效回调（同一租约可挂多个调用方）。
  void addGoneListener(void Function(StreamLease) listener) {
    if (!_goneListeners.contains(listener)) _goneListeners.add(listener);
  }

  void removeGoneListener(void Function(StreamLease) listener) {
    _goneListeners.remove(listener);
  }

  void _notifyGone() {
    for (final void Function(StreamLease) listener
        in List<void Function(StreamLease)>.of(_goneListeners)) {
      listener(this);
    }
  }

  /// 本租约名下全部附加订阅（只读快照）。
  List<StreamSubscription<Object?>> get attachedSubscriptions =>
      List<StreamSubscription<Object?>>.unmodifiable(_attachments);

  /// 复用同一把租约时挂上自己的订阅句柄。
  void attachSubscription(StreamSubscription<Object?> sub) {
    if (!_attachments.contains(sub)) _attachments.add(sub);
  }

  /// 自己的订阅结束时摘掉句柄（不影响同租约上的其它订阅）。
  bool detachSubscription(StreamSubscription<Object?> sub) =>
      _attachments.remove(sub);

  /// 再加一份引用。[foreground] 为 true 表示这份引用来自前台持有者。
  ///
  /// 租约到期（[recycling]）后不再加引用：此时它已经被移出账本，加上的引用
  /// 永远不会有人来削，调用方也就永远收不到流结束的信号。
  void retain({bool foreground = false}) {
    if (recycling) return;
    refs++;
    if (foreground) foregroundRefs++;
    lastUsedAt = DateTime.now();
  }

  /// 返回 true 表示已归零并移出账本，调用方需 cancel 订阅。
  bool release({bool foreground = false}) {
    if (recycling || refs <= 0) return false;
    refs--;
    if (foreground && foregroundRefs > 0) foregroundRefs--;
    lastUsedAt = DateTime.now();
    if (refs != 0) return false;
    _onZero?.call(this);
    _notifyGone();
    return true;
  }
}

/// 进程级单例账本。端口与观察器必须共享同一实例，额度才不会各算各的。
class StreamLeaseLedger {
  StreamLeaseLedger({
    void Function(String streamId)? onStreamOpened,
    void Function(String streamId)? onStreamClosed,
  }) :
       // ignore: prefer_initializing_formals
       _onStreamOpened = onStreamOpened,
       // ignore: prefer_initializing_formals
       _onStreamClosed = onStreamClosed;

  static StreamLeaseLedger shared = StreamLeaseLedger(
    onStreamOpened: RemoteTrafficMeter.instance.openStream,
    onStreamClosed: RemoteTrafficMeter.instance.closeStream,
  );

  @visibleForTesting
  static void resetShared() {
    shared.clear();
    shared = StreamLeaseLedger(
      onStreamOpened: RemoteTrafficMeter.instance.openStream,
      onStreamClosed: RemoteTrafficMeter.instance.closeStream,
    );
  }

  final void Function(String streamId)? _onStreamOpened;
  final void Function(String streamId)? _onStreamClosed;

  static String _meterStreamId(StreamLeaseKey key) =>
      '${key.generation}:${key.purpose.name}:${key.sessionId}:${key.endpoint}';

  /// 宿主活动流默认总 ceiling。
  static const int kHostStreamCeiling = 16;

  /// 能力协商下发并发流上限（不得超过契约上限 32）。
  static const int kNegotiatedStreamCeilingCap = 32;

  /// 事件流独占槽。
  static const int kEventStreamReserve = 1;

  /// 前台跟随保留区（A4 收口：16 = 1 + 4 + 11）。
  static const int kForegroundReserve = 4;

  /// 后台跟随保留区（A4 收口：16 = 1 + 4 + 11）。
  static const int kBackgroundFollowQuota = 11;

  /// 跟随额度由两个保留区相加推导，禁止写死总数。
  static int get kFollowQuota => kForegroundReserve + kBackgroundFollowQuota;

  int _effectiveStreamCeiling = kHostStreamCeiling;

  /// 当前生效的单连接活动流上限（默认 16，经能力协商在 [16, 32] 区间动态生效）。
  int get effectiveStreamCeiling => _effectiveStreamCeiling;

  /// 当前生效的跟随流总配额（扣除独占事件流槽，默认等于 [kFollowQuota]）。
  int get effectiveFollowQuota => _effectiveStreamCeiling - kEventStreamReserve;

  /// 当前生效的后台跟随配额（默认 11；协商提升上限后余量扩展后台并可供前台按需借用）。
  int get effectiveBackgroundFollowQuota =>
      effectiveFollowQuota - kForegroundReserve;

  /// 消费宿主 `partnerCapabilities.limits.maxStreams` 协商上限（钳制到 `[16, 32]`）。
  void applyNegotiatedLimits({required int maxStreams}) {
    final int clamped = maxStreams < kHostStreamCeiling
        ? kHostStreamCeiling
        : (maxStreams > kNegotiatedStreamCeilingCap
            ? kNegotiatedStreamCeilingCap
            : maxStreams);
    _effectiveStreamCeiling = clamped;
  }

  /// 恢复默认流预算（16 = 1 + 4 + 11）。
  void resetNegotiatedLimits() {
    _effectiveStreamCeiling = kHostStreamCeiling;
  }

  final Map<StreamLeaseKey, StreamLease> _leases =
      <StreamLeaseKey, StreamLease>{};

  /// 已经回收过的代际：之后同代申请一律拒绝。
  final Set<int> _retiredGenerations = <int>{};

  int _highestGeneration = -1;
  int _skipCount = 0;
  Map<String, Object?>? _lastSkip;

  int _count(int generation, StreamLeaseSlot slot) => _leases.values
      .where((StreamLease lease) =>
          lease.key.generation == generation && lease.slot == slot)
      .length;

  /// 这一代已用掉的跟随流额度（前台 + 后台，事件流不算）。
  int _followUsed(int generation) =>
      _count(generation, StreamLeaseSlot.foreground) +
      _count(generation, StreamLeaseSlot.background);

  /// 当前代还能开几条后台跟随流：只数后台槽，前台占用不压缩后台额度。
  ///
  /// 契约 07 §7.11.3 要求「前台只从 kForegroundReserve 取、后台只从
  /// kBackgroundFollowQuota 取」。若这里把前台占用也算进来，观察器就会因为
  /// 用户打开了几个会话而少开几条观察流，前台自己又拿不到释放出来的额度，
  /// 两个分区互相挤压。
  int observeSlots(int generation) {
    final int backgroundUsed = _count(generation, StreamLeaseSlot.background);
    final int foregroundUsed = _count(generation, StreamLeaseSlot.foreground);
    // 后台额度与跟随流总量余量取小：前者保证后台只吃自己那一份，
    // 后者保证前台借走的余量不会被后台再吃一遍（总量恒不超 effectiveFollowQuota）。
    final int byQuota = effectiveBackgroundFollowQuota - backgroundUsed;
    final int byCeiling =
        effectiveFollowQuota - foregroundUsed - backgroundUsed;
    final int left = byQuota < byCeiling ? byQuota : byCeiling;
    return left <= 0 ? 0 : left;
  }

  /// 前台这一代最多能同时开几条：保留区四条，加上后台当下没用掉的余量。
  ///
  /// 保留区是**下限**不是上限。后台空着时前台可以借用那部分额度，因为跟随流
  /// 总量（kFollowQuota）本来就共享，闲置着也不会有人用；后台满额时前台恰好
  /// 只剩四条保留位，这正是契约 07 §7.11.3 要的分区保证——观察器再怎么占，
  /// 也压不掉用户点开会话所需的前台保留位。
  ///
  /// 借用不会顶破总量：[observeSlots] 会把前台已借用的额度从后台额度里扣掉，
  /// 两条公式合起来恒有「前台 + 后台 <= kFollowQuota」。
  int foregroundCapacity(int generation) {
    final int backgroundUsed = _count(generation, StreamLeaseSlot.background);
    final int slack = effectiveBackgroundFollowQuota - backgroundUsed;
    return kForegroundReserve + (slack > 0 ? slack : 0);
  }

  /// 某代某个分区是否已经满额（重试等待据此判断「要不要等」）。
  ///
  /// 两个分区各算各的：前台只看 [kForegroundReserve]，后台只看
  /// [effectiveBackgroundFollowQuota]。观察器持满后台不会让前台少一条，反过来也一样。
  bool isSlotFull(int generation, StreamLeaseSlot slot) {
    switch (slot) {
      case StreamLeaseSlot.events:
        return _count(generation, StreamLeaseSlot.events) >= kEventStreamReserve;
      case StreamLeaseSlot.foreground:
        return _count(generation, StreamLeaseSlot.foreground) >=
            foregroundCapacity(generation);
      case StreamLeaseSlot.background:
        return _count(generation, StreamLeaseSlot.background) >=
            effectiveBackgroundFollowQuota;
    }
  }

  /// 前台额度不足时先回收后台租约（契约 07 §7.11.3）。
  ///
  /// 只回收**观察用途**的后台租约：观察器下一拍会自己重建，代价是少看几个
  /// 会话的一条事件；而其它后台用途（工作区/任务跟随）由业务自己持有，
  /// 账本替它关掉等于把它的流抽走。回收成功的条数由返回值给出。
  int reclaimBackgroundForForeground(int generation, {int wanted = 1}) {
    if (wanted <= 0) return 0;
    final List<StreamLease> candidates = _leases.values
        .where((StreamLease lease) =>
            lease.key.generation == generation &&
            lease.slot == StreamLeaseSlot.background &&
            lease.key.purpose == StreamPurpose.observe &&
            !lease.recycling)
        .toList(growable: false)
      ..sort((StreamLease a, StreamLease b) =>
          a.lastUsedAt.compareTo(b.lastUsedAt));
    int reclaimed = 0;
    for (final StreamLease lease in candidates) {
      if (reclaimed >= wanted) break;
      // 只回收「只有观察器自己持有」的租约。被前台会话共享着的那把不能动：
      // 削掉它的引用不腾地方，却会让前台流在观察器下次放手时被连带收掉
      // （用户正看着的会话突然断流），比少回收一条更糟。
      if (lease.refs != 1) continue;
      if (lease.release()) reclaimed++;
    }
    return reclaimed;
  }

  /// 申请一条租约。同 key 只增引用，不占新槽；满额返回 null，不排队。
  ///
  /// [reclaimBackground] 为 true 时，前台额度不足会先回收一条观察用后台租约
  /// 再重试一次（契约 07 §7.11.3 的「先回收后台、不动其它前台」）。
  StreamLease? acquire(
    StreamLeaseKey key, {
    required StreamPriority priority,
    bool reclaimBackground = false,
  }) {
    final StreamLease? existing = _leases[key];
    // 事件槽是独占资源：同代重复申请直接拒绝，不参与引用计数复用。
    if (key.purpose == StreamPurpose.events && existing != null) {
      return null;
    }
    if (existing != null) {
      if (priority == StreamPriority.foreground) {
        return retainAsForeground(existing, reclaimBackground: reclaimBackground);
      }
      existing.retain();
      return existing;
    }
    if (_retiredGenerations.contains(key.generation) ||
        (_highestGeneration >= 0 && key.generation < _highestGeneration)) {
      return null;
    }
    if (key.generation > _highestGeneration) {
      _highestGeneration = key.generation;
    }

    final StreamPurpose purpose = key.purpose;
    StreamLeaseSlot slot;
    if (purpose == StreamPurpose.events) {
      slot = StreamLeaseSlot.events;
    } else if (priority == StreamPriority.foreground) {
      slot = StreamLeaseSlot.foreground;
    } else {
      slot = StreamLeaseSlot.background;
    }

    if (slot == StreamLeaseSlot.events) {
      if (_count(key.generation, StreamLeaseSlot.events) >=
          kEventStreamReserve) {
        return null;
      }
    } else if (slot == StreamLeaseSlot.foreground) {
      if (isSlotFull(key.generation, StreamLeaseSlot.foreground)) {
        if (!reclaimBackground) return null;
        // 契约 07 §7.11.3：前台额度不足时先回收后台租约，不动其它前台租约。
        // 回收掉一条后台观察租约，后台余量就多一条，前台容量随之 +1。
        if (reclaimBackgroundForForeground(key.generation) <= 0) return null;
        if (isSlotFull(key.generation, StreamLeaseSlot.foreground)) {
          return null;
        }
      }
    } else if (isSlotFull(key.generation, StreamLeaseSlot.background) ||
        _followUsed(key.generation) >= effectiveFollowQuota) {
      // 后台除了自己那份保留额度，还要看跟随流总量：前台借用过余量后，
      // 后台不能再把同一份额度吃一遍，否则总量会顶破 effectiveFollowQuota。
      return null;
    }

    final StreamLease lease = StreamLease(key, priority, slot, DateTime.now());
    lease._onZero = _dropZeroRefLease;
    _leases[key] = lease;
    _onStreamOpened?.call(_meterStreamId(key));
    return lease;
  }

  /// 事件流专用入口：落 events 槽，不占跟随额度。
  StreamLease? acquireEventStream(
    int generation, {
    String endpoint = r'$events',
  }) {
    return acquire(
      StreamLeaseKey(generation, StreamPurpose.events, '', endpoint),
      priority: StreamPriority.background,
    );
  }

  /// 把一条已存在的租约按「前台持有」再加一份引用。
  ///
  /// 这条会话此前可能只被观察器看着（记在后台分区）。用户真的打开它时，
  /// 租约必须改记到前台分区：否则观察器一放手，用户正看着的流就被连带收掉；
  /// 反过来观察器也不会因此白占前台保留位（它退出后由
  /// [demoteForegroundIfUnused] 降回后台）。
  ///
  /// 前台分区满时按 [reclaimBackground] 先回收一条观察用后台租约；
  /// 仍满返回 null，由调用方决定是等一个空位还是给用户提示。
  StreamLease? retainAsForeground(
    StreamLease lease, {
    bool reclaimBackground = false,
  }) {
    if (lease.recycling) return null;
    if (lease.slot == StreamLeaseSlot.events) return null;
    final int generation = lease.key.generation;
    if (lease.slot != StreamLeaseSlot.foreground) {
      // 从后台分区升至前台不增加总跟随流数（后台 -1、前台 +1），仅在非后台槽时检查余量。
      if (lease.slot != StreamLeaseSlot.background &&
          isSlotFull(generation, StreamLeaseSlot.foreground)) {
        if (!reclaimBackground) return null;
        if (reclaimBackgroundForForeground(generation) <= 0) return null;
        if (isSlotFull(generation, StreamLeaseSlot.foreground)) return null;
      }
      lease.slot = StreamLeaseSlot.foreground;
    }
    lease.retain(foreground: true);
    return lease;
  }

  /// 申请被拒时记一次诊断计数；不写会话正文与路径。
  void recordSkip(int generation, String sessionId, int slots) {
    _skipCount++;
    _lastSkip = <String, Object?>{
      'generation': generation,
      'sessionId': sessionId,
      'slots': slots,
      'leased': totalLeased(generation),
      'backoffMs': _skipBackoffMs(slots),
    };
  }

  int get skipCount => _skipCount;

  Map<String, Object?>? get lastSkip => _lastSkip;

  static int _skipBackoffMs(int slots) {
    if (slots <= 0) return 0;
    final int ms = 100 * slots;
    return ms > 5000 ? 5000 : ms;
  }

  void _dropZeroRefLease(StreamLease lease) {
    if (_leases[lease.key] == lease) {
      _leases.remove(lease.key);
      _onStreamClosed?.call(_meterStreamId(lease.key));
    }
  }

  /// 前台持有者全部退出后，把还活着的租约降回后台分区。
  ///
  /// 观察器会复用「用户正打开的那个会话」的租约一起看日志；用户关掉会话后
  /// 租约只剩观察器一份引用。此时若继续记在前台分区，观察器等于拿用户的
  /// 前台保留位在后台看日志，用户下次点开会话就没位置了。
  void demoteForegroundIfUnused(int generation) {
    for (final StreamLease lease in _leases.values) {
      if (lease.key.generation != generation) continue;
      if (lease.slot != StreamLeaseSlot.foreground) continue;
      if (lease.foregroundRefs > 0) continue;
      lease.slot = StreamLeaseSlot.background;
    }
  }

  /// 回收一代：逐条取消订阅并移出表，等待全部取消完成后才返回。
  Future<void> recycleGeneration(int generation) async {
    _retiredGenerations.add(generation);
    final List<StreamLease> victims = _leases.values
        .where((StreamLease lease) => lease.key.generation == generation)
        .toList(growable: false);
    final List<Future<void>> pending = <Future<void>>[];
    for (final StreamLease lease in victims) {
      lease.recycling = true;
      _leases.remove(lease.key);
      _onStreamClosed?.call(_meterStreamId(lease.key));
      lease._notifyGone();
      final StreamSubscription<Object?>? sub = lease.subscription;
      lease.subscription = null;
      if (sub != null) pending.add(_safeCancel(sub));
      pending.addAll(_cancelAttachments(lease));
    }
    if (pending.isNotEmpty) {
      await Future.wait(pending);
    }
  }

  /// 取消租约名下的附加订阅并清空列表（自有订阅由调用点单独处理）。
  List<Future<void>> _cancelAttachments(StreamLease lease) {
    final List<StreamSubscription<Object?>> subs =
        List<StreamSubscription<Object?>>.of(lease.attachedSubscriptions);
    if (subs.isEmpty) return const <Future<void>>[];
    for (final StreamSubscription<Object?> sub in subs) {
      lease.detachSubscription(sub);
    }
    return <Future<void>>[
      for (final StreamSubscription<Object?> sub in subs) _safeCancel(sub),
    ];
  }

  static Future<void> _safeCancel(StreamSubscription<Object?> sub) async {
    try {
      await sub.cancel();
    } on Object {
      // 取消失败不阻塞代际回收；订阅本身马上就要被丢弃。
    }
  }

  /// 全清：取消所有订阅并清空账本与退役代际集合。
  void clear() {
    final List<StreamLease> all = _leases.values.toList(growable: false);
    _leases.clear();
    _retiredGenerations.clear();
    _highestGeneration = -1;
    resetNegotiatedLimits();
    for (final StreamLease lease in all) {
      lease.recycling = true;
      _onStreamClosed?.call(_meterStreamId(lease.key));
      lease._notifyGone();
      final StreamSubscription<Object?>? sub = lease.subscription;
      lease.subscription = null;
      if (sub != null) unawaited(_safeCancel(sub));
      for (final Future<void> cancel in _cancelAttachments(lease)) {
        unawaited(cancel);
      }
    }
  }

  // ---- 只读诊断口 ----

  int leasedCount(int generation, StreamLeaseSlot slot) =>
      _count(generation, slot);

  int totalLeased(int generation) =>
      _count(generation, StreamLeaseSlot.events) +
      _count(generation, StreamLeaseSlot.foreground) +
      _count(generation, StreamLeaseSlot.background);

  List<StreamLease> leasesOf(int generation) => _leases.values
      .where((StreamLease lease) => lease.key.generation == generation)
      .toList(growable: false);

  /// 按租约键查在册租约（端口据此复用同一会话已开着的流，避免重复占槽）。
  StreamLease? leaseOf(StreamLeaseKey key) => _leases[key];

  bool get hasEventLease =>
      _leases.values.any((StreamLease lease) => lease.slot == StreamLeaseSlot.events);

  bool hasEventLeaseOf(int generation) => _leases.values.any(
        (StreamLease lease) =>
            lease.key.generation == generation &&
            lease.slot == StreamLeaseSlot.events,
      );
}
