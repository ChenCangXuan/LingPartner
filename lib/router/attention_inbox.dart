/// 注意力收件箱（D45；契约 `02` §2.11.1 / §2.11.3）。
///
/// ## 它补的是什么
///
/// 修前 Router 只从观察段收件箱取条目：`conversation_runner.dart` 的
/// `_attentionItems()` 逐个翻 `ObservationSegmentInbox.drain()`。于是
/// 「Worker 报告到了」「提醒到点了」「用户答完了」这些事件**没有任何入口**
/// 能进上下文——报告回收跑完只写库，Router 永远不知道。
///
/// 本类是这些来源的**唯一投递口**：谁想让 Router 下一轮看见一件事，就往这里
/// [offer] 一条 [AttentionItem]。取走由 `conversation_runner.dart` 负责，
/// 与观察段合并后一起进 `AttentionBatcher.build`（**不另开批处理通道**）。
///
/// ## 为什么不是第二条队列
///
/// `test/router/outreach_queue_gate_test.dart` 的 V22-b 断言「全仓只有一个
/// 把条目攒起来再一次性消费的类」。本类命中该正则，因此必须被**逐条登记**进
/// 那张豁免表，并写清理由：它只产 `AttentionItem`，产出的每一条都仍须经
/// `AttentionBatcher` 才进上下文。这里刻意**不**提供任何投递能力
/// （不写 `sendBubble` / `sendNotification` / `AttentionBatcher`），
/// 与观察段收件箱受同一条约束。
///
/// ## 为什么容量是 100 而不是 200
///
/// 契约 §2.11.2 的单来源候选池上限是 100，那是**按 kind 分池**的（由
/// `AttentionBatcher.build` 第 1 步执行）。本类是**跨 kind 的混合队列**，
/// 两者不是同一个量。这里取 100 是为了与 `ObservationSegmentInbox` 对齐
/// （两个队列容量口径一致，排障时不必换算），而不是声称它就是契约的池上限。
///
/// ## 为什么 `requeue` 不做去重
///
/// [drain] 之后条目就离开队列；一轮里被 `AttentionBatcher` 判为 deferred 的
/// 条目必须能回到队首等下轮，否则「超限不丢只延后」当场失效。而它们的 id 早在
/// 第一次 [offer] 时就进了 `_seen`——若 `requeue` 也过去重，退回来的条目
/// 会被静默吞掉，等于用去重换一次静默丢弃。所以 `_seen` **只对 [offer] 生效**。
///
/// ## 为什么要有 revoke
///
/// 宿主撤销提问或审批后，此前投进来的旧提醒必须能撤回，否则伙伴会被已经
/// 作废的提问二次唤醒——那种「明明不用答了又被叫起来」的体验比漏提醒更糟。
library;

import 'event_batch.dart';

/// 只有会随外部状态失效的条目实现；保留原到达时间和去重键，空值表示整条撤回。
abstract interface class RecheckableAttentionItem {
  AttentionItem? recheck();
}

/// 跨来源的注意力收件箱。
class AttentionInbox {
  AttentionInbox({
    int capacity = defaultCapacity,
    int drainLimit = defaultDrainLimit,
    DateTime Function()? clock,
    this.watermarkGuard,
  }) : capacity = capacity < 1 ? 1 : capacity,
       drainLimit = drainLimit < 1 ? 1 : drainLimit,
       _clock = clock ?? DateTime.now;

  /// 进程内唯一实例（装配层投递、Runner 取用）。
  static final AttentionInbox instance = AttentionInbox();

  /// 进程级水位线拦截钩子（由 `MissionControlSyncCoordinator` 注入，
  /// 用于在离线/乱序回放时拦截 `seq <= watermark` 的陈旧报告与异常提醒）。
  static bool Function(AttentionItem item)? globalWatermarkGuard;

  /// 实例级水位线拦截钩子（测试可覆盖；为空时回退 [globalWatermarkGuard]）。
  final bool Function(AttentionItem item)? watermarkGuard;

  /// 进程内缓冲上限（见文件头「为什么容量是 100」）。
  static const int defaultCapacity = 100;

  /// 单次 drain 上限 = 立即层上限 + 摘要层上限。
  ///
  /// **它就是 `BatchLimits.immediateLimit + BatchLimits.digestLimit`（20 + 20）**。
  /// 本文件在 `lib/router` 内，可以直接读常量，不必像观察段收件箱那样抄数值。
  static const int defaultDrainLimit = 40;

  /// 记住多少个历史去重键（与观察段收件箱同口径：容量的 5 倍）。
  static const int maxRememberedKeys = defaultCapacity * 5;

  final int capacity;
  final int drainLimit;
  final DateTime Function() _clock;

  final List<AttentionItem> _pending = <AttentionItem>[];

  /// 已投递过的条目 id（有界，见 [maxRememberedKeys]）。
  final Set<String> _seen = <String>{};

  int _dropped = 0;
  int _rejectedDuplicate = 0;

  /// 当前排队条数。
  int get length => _pending.length;

  /// 对指定人格可见的排队条数：带人格的条目只给本人，无人格旧条目仍兼容。
  int lengthFor(String personaKey) =>
      _pending.where((AttentionItem item) => _visibleTo(item, personaKey)).length;

  /// 因容量满被丢掉的条数（**丢弃必须可数**）。
  int get dropped => _dropped;

  /// 因 id 重复被拒的条数（幂等投递的观测量）。
  int get rejectedDuplicate => _rejectedDuplicate;

  /// 队列里有没有「立即」层条目（契约 `02` §2.12.1）。
  ///
  /// 起轮前用它分级：只剩「随下一次」类（进度报告 / 观察片段 / 系统健康）时
  /// **不许叫醒伙伴**——那些是它下次自己开口时一并说明的内容，投一条就弹一次
  /// 等于拿摘要类事件当门铃。判据先看 [AttentionKind.lane]，再看条目的
  /// [AttentionItem.urgent]：「进度报告踩到拐点」这种加急条目仍走摘要层
  /// （改层就是改上限），但它是「该开口了」的信号，与终态同权。
  /// 层仍只认 kind，本类**不自造第二套映射表**（两套映射迟早会各说各话）。
  bool get hasImmediate => _pending.any(
    (AttentionItem item) =>
        item.kind.lane == AttentionLane.immediate || item.urgent,
  );

  bool hasImmediateFor(String personaKey) => _pending.any(
    (AttentionItem item) =>
        _visibleTo(item, personaKey) &&
        (item.kind.lane == AttentionLane.immediate || item.urgent),
  );

  /// 立即层排队条数（诊断用）。
  ///
  /// 有了它，排障时能分辨两件不同的事：队列里有货但**没人找它**（全是摘要类），
  /// 与队列里有货且**有人找但不该叫醒**（判据落在 kind 上，不是条数上）。
  ///
  /// **口径只按 lane**（不含 [AttentionItem.urgent]）：它是「这一层排了多少条」
  /// 的诊断数，加急条目本来就在摘要层排队，算进来会让这个数对不上层上限。
  int get immediateCount =>
      _pending.where((AttentionItem item) => item.kind.lane == AttentionLane.immediate).length;

  /// 还没被消费的条目（只读快照，按到达顺序）。
  ///
  /// 给取证口子读：一条提醒从投进来到被 Router 取走之间，原文只存在于这个队列里
  /// （不落库、不进会话历史、不打日志）。**完全不改队列**：不 drain、不 requeue、
  /// 不碰去重与容量，返回的是不可变拷贝——读它不会让下一轮少一条。
  List<AttentionItem> get pendingItems =>
      List<AttentionItem>.unmodifiable(_pending);

  List<AttentionItem> pendingItemsFor(String personaKey) =>
      List<AttentionItem>.unmodifiable(
        _pending.where((AttentionItem item) => _visibleTo(item, personaKey)),
      );

  /// 投一条进来。**返回是否被接收**。
  ///
  /// 同一 id 重复投递直接拒（幂等）：`answered-<eventId>` 这类键的意义就是
  /// 「同一个作答只叫醒一次」。
  bool offer(AttentionItem item) {
    if (item.isLegacyWatchdogWindow) return false;
    final String key = _keyOf(item);
    if (_seen.contains(key)) {
      _rejectedDuplicate++;
      return false;
    }
    final bool Function(AttentionItem item)? guard =
        watermarkGuard ?? globalWatermarkGuard;
    if (guard != null && guard(item)) {
      _rememberKey(key);
      return false;
    }
    while (_pending.length >= capacity) {
      _evictAt(0);
      _dropped++;
    }
    _pending.add(item);
    _rememberKey(key);
    return true;
  }

  static String _keyOf(AttentionItem item) {
    return _keyFor(item.id, item.reportHostId, item.personaKey);
  }

  static String _keyFor(String id, String? hostId, String? personaKey) {
    final String host = hostId?.trim() ?? '';
    final String persona = personaKey?.trim() ?? '';
    if (persona.isEmpty) return id;
    return '$host\u0000$persona\u0000$id';
  }

  /// 释放一条已消费但尚未完成交付的去重键，供下一次有间隔的重试使用。
  ///
  /// 只动去重历史，不撤回仍在队列中的条目；仍在排队时调用不会让同号重复入队。
  bool forget(String id, {String? reportHostId, String? personaKey}) {
    return _seen.remove(_keyFor(id, reportHostId, personaKey));
  }

  static bool _visibleTo(AttentionItem item, String personaKey) {
    final String owner = item.personaKey?.trim() ?? '';
    return owner.isEmpty || owner == personaKey;
  }

  /// 便捷投递：给调用方省一次 [AttentionItem] 构造。
  bool offerText({
    required String id,
    required AttentionKind kind,
    required String text,
    String? reportState,
    DateTime? arrivedAt,
    bool urgent = false,
  }) => offer(
    AttentionItem(
      id: id,
      kind: kind,
      text: text,
      arrivedAt: arrivedAt ?? _clock(),
      reportState: reportState,
      urgent: urgent,
    ),
  );

  /// 撤回同一 id 的全部条目，返回撤掉的条数。
  ///
  /// 不清掉 [_seen] 的话，宿主改主意后重新投递的同 id 会被幂等规则第二次
  /// 拒掉，伙伴就再也看不到那条新提问。
  int revoke(String id, {String? reportHostId, String? personaKey}) {
    final int before = _pending.length;
    final String host = reportHostId?.trim() ?? '';
    final String persona = personaKey?.trim() ?? '';
    final List<String> removed = <String>[];
    _pending.removeWhere((AttentionItem item) {
      final bool matched =
          item.id == id &&
          (reportHostId == null ||
              (item.reportHostId?.trim() ?? '') == host) &&
          (personaKey == null || (item.personaKey?.trim() ?? '') == persona);
      if (matched) removed.add(_keyOf(item));
      return matched;
    });
    for (final String key in removed) {
      _seen.remove(key);
    }
    return before - _pending.length;
  }

  /// 按条件批量撤回过期或已处置条目（如 `MissionAck` 水位线前移时撤销陈旧提醒）。
  ///
  /// 默认保留 `_seen` 幂等键，防止同条陈旧提醒被重复回灌。
  int revokeWhere(
    bool Function(AttentionItem item) test, {
    bool clearSeen = false,
  }) {
    final int before = _pending.length;
    final List<String> removedKeys = <String>[];
    _pending.removeWhere((AttentionItem item) {
      final bool matched = test(item);
      if (matched) removedKeys.add(_keyOf(item));
      return matched;
    });
    if (clearSeen) {
      for (final String key in removedKeys) {
        _seen.remove(key);
      }
    }
    return before - _pending.length;
  }

  void _rememberKey(String key) {
    _seen.add(key);
    while (_seen.length > maxRememberedKeys) {
      _seen.remove(_seen.first);
    }
  }

  /// 只在原位置更新可失效条目，不能拿走、重排其它来源或重置去重历史。
  void recheckPending() {
    for (int i = _pending.length - 1; i >= 0; i--) {
      final AttentionItem item = _pending[i];
      if (item.isLegacyWatchdogWindow) {
        _pending.removeAt(i);
        continue;
      }
      if (item is! RecheckableAttentionItem) continue;
      final AttentionItem? current = (item as RecheckableAttentionItem).recheck();
      if (current == null) {
        _pending.removeAt(i);
      } else {
        _pending[i] = current;
      }
    }
  }

  /// 取走至多 [drainLimit] 条，其余**留在队列**（§2.11.3 不丢弃只延后）。
  List<AttentionItem> drain() {
    recheckPending();
    if (_pending.isEmpty) return const <AttentionItem>[];
    final int n = _pending.length < drainLimit ? _pending.length : drainLimit;
    final List<AttentionItem> taken = _pending.sublist(0, n);
    _pending.removeRange(0, n);
    return taken;
  }

  /// 只取当前人格可见的条目，其他人格条目原地保留。
  List<AttentionItem> drainFor(String personaKey) {
    recheckPending();
    if (_pending.isEmpty) return const <AttentionItem>[];
    final List<AttentionItem> taken = <AttentionItem>[];
    for (int i = 0; i < _pending.length && taken.length < drainLimit;) {
      final AttentionItem item = _pending[i];
      if (!_visibleTo(item, personaKey)) {
        i++;
        continue;
      }
      taken.add(item);
      _pending.removeAt(i);
    }
    return taken;
  }

  /// 把本轮没进上下文的条目放回**队首**（下一轮先取到它们）。
  ///
  /// **不经去重**（见文件头）：这些 id 早在 [offer] 时进了 `_seen`。
  /// 入参按到达顺序给出，插队首后保持原序。
  void requeue(Iterable<AttentionItem> items) {
    final List<AttentionItem> list = List<AttentionItem>.of(items);
    if (list.isEmpty) return;
    _pending.insertAll(0, list);
    // 取出到延后回队之间可能隔着一整轮模型请求，旧提醒不能死而复生。
    recheckPending();
    while (_pending.length > capacity) {
      _evictAt(_pending.length - 1);
      _dropped++;
    }
  }

  /// 被挤掉的持久报告仍留在数据库待投；释放内存去重键，后续拍才能再投。
  void _evictAt(int index) {
    final AttentionItem removed = _pending.removeAt(index);
    if (removed.hasDeliverySettlement) {
      _seen.remove(_keyOf(removed));
    }
  }

  /// 诊断导出：队列里剩余条目的「类型 + 正文」。
  ///
  /// 只导出 `AttentionItem.text`，因此不会带出帧 id、报告正文以外的内部结构。
  List<String> dumpForDiagnostics() => <String>[
    for (final AttentionItem item in _pending) '${item.kind.wire}: ${item.text}',
  ];

  /// 清空（测试隔离用）。
  void clear() {
    _pending.clear();
    _seen.clear();
    _dropped = 0;
    _rejectedDuplicate = 0;
  }
}
