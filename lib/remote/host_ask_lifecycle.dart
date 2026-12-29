/// 宿主提问生命周期的协调层（契约 `02` §2.5.9；W4 P0）。
///
/// **为什么单独一层**：桥只认宿主事件与作答回投，通知与提醒的消费方需要
/// 卡片快照与终态事件两条流，而不是反过来让桥认识通知服务。本文件
/// 因此不引路由层，也不碰收件箱的条目类型：那些是装配层的事，
/// 协调层只递事实。
library;

import 'dart:async';

import 'host_ask_bridge.dart' show HostAskBridge, HostAskEntry;

/// 一条提问最终的去向。
enum HostAskLifecycleKind {
  /// 宿主撤回、别处答了，或轮次被取消。
  cancelled('cancelled'),

  /// 伙伴在手机上答了并已回投成功。
  answered('answered');

  const HostAskLifecycleKind(this.wire);

  final String wire;
}

/// 终态是谁促成的。
///
/// 消费方靠它区分「别处答完了，别再叫醒伙伴」与「伙伴刚答完，可以清掉通知」，
/// 两条都叫 answered，但不该走同一条后续动作。
enum HostAskSource {
  /// 伙伴在手机上作答。
  local('local'),

  /// 宿主推来的事件。
  host('host');

  const HostAskSource(this.wire);

  final String wire;
}

/// 一条终态事实（不可变，按值比较，便于测试断言）。
final class HostAskLifecycleEvent {
  const HostAskLifecycleEvent({
    required this.eventId,
    required this.sessionId,
    required this.kind,
    required this.source,
    this.reason,
  });

  /// 与待答卡片同源的幂等键。
  final String eventId;

  /// 这条提问属于哪个会话。
  final String sessionId;

  final HostAskLifecycleKind kind;
  final HostAskSource source;

  /// 宿主给的补充原因（本地作答没有原因）。
  final String? reason;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HostAskLifecycleEvent &&
          other.eventId == eventId &&
          other.sessionId == sessionId &&
          other.kind == kind &&
          other.source == source &&
          other.reason == reason;

  @override
  int get hashCode => Object.hash(eventId, sessionId, kind, source, reason);
}

/// 把桥的卡片流与终态流收敛成进程内可订阅的两条广播流。
///
/// 生产用 [instance]；测试用可独立实例化的构造函数，避免共享单例互相污染。
final class HostAskCoordination {
  HostAskCoordination() {
    _entriesController = StreamController<List<HostAskEntry>>.broadcast(
      onListen: _pushCurrent,
    );
    _lifecycleController = StreamController<HostAskLifecycleEvent>.broadcast();
  }

  /// 生产默认单例。
  static final HostAskCoordination instance = HostAskCoordination();

  late final StreamController<List<HostAskEntry>> _entriesController;
  late final StreamController<HostAskLifecycleEvent> _lifecycleController;

  List<HostAskEntry> _current = const <HostAskEntry>[];
  HostAskBridge? _activeBridge;

  /// 同一桥只订一次：重复订阅会让一帧变更被转发出两次。
  final Map<HostAskBridge, StreamSubscription<List<HostAskEntry>>>
  _subscriptions = <HostAskBridge, StreamSubscription<List<HostAskEntry>>>{};

  /// 当前待答快照（广播，晚订阅者立即收到当前快照）。
  Stream<List<HostAskEntry>> get entries => _entriesController.stream;

  /// 终态事件流（广播，只推订阅之后发生的事件）。
  Stream<HostAskLifecycleEvent> get lifecycle => _lifecycleController.stream;

  /// 当前卡片快照（只读）。
  List<HostAskEntry> get currentEntries =>
      List<HostAskEntry>.unmodifiable(_current);

  /// 接上一座桥：先订阅再推快照，避免订阅与推快照之间漏掉一帧变更。
  void registerBridge(HostAskBridge bridge) {
    if (identical(_activeBridge, bridge) &&
        _subscriptions.containsKey(bridge)) {
      return;
    }
    final HostAskBridge? previous = _activeBridge;
    if (previous != null && !identical(previous, bridge)) {
      _subscriptions.remove(previous)?.cancel();
    }
    _activeBridge = bridge;
    _subscriptions[bridge] = bridge.changes.listen((List<HostAskEntry> next) {
      if (!identical(_activeBridge, bridge)) return;
      _current = List<HostAskEntry>.unmodifiable(next);
      _pushCurrent();
    });
    _current = List<HostAskEntry>.unmodifiable(bridge.entries);
    _pushCurrent();
  }

  /// 摘掉一座桥（宿主连接重建时旧桥作废）。
  void unregisterBridge(HostAskBridge bridge) {
    _subscriptions.remove(bridge)?.cancel();
    if (!identical(_activeBridge, bridge)) return;
    _activeBridge = null;
    _current = const <HostAskEntry>[];
    _pushCurrent();
  }

  /// 广播一条终态事实。
  void emit(HostAskLifecycleEvent event) {
    if (_lifecycleController.isClosed) return;
    _lifecycleController.add(event);
  }

  /// 测试收尾用：取消全部订阅并关闭两条流；生产不调。
  void dispose() {
    for (final StreamSubscription<List<HostAskEntry>> subscription
        in _subscriptions.values) {
      subscription.cancel();
    }
    _subscriptions.clear();
    _activeBridge = null;
    _current = const <HostAskEntry>[];
    if (!_entriesController.isClosed) _entriesController.close();
    if (!_lifecycleController.isClosed) _lifecycleController.close();
  }

  void _pushCurrent() {
    if (_entriesController.isClosed) return;
    _entriesController.add(List<HostAskEntry>.unmodifiable(_current));
  }
}
