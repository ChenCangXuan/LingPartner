/// 网络变化与回前台的合并事件流（契约 07 §7.4.1、§7.4.2）。
///
/// 这一层只做一件事：把「网络类型变了」和「App 回到前台」汇成一条
/// `Stream<void>`。**它不重连、不探活**——怎么用这条流是
/// `RemoteSessionPort` 的事：那里才持有 `DshClient`，而取 client 的路径
/// 全仓只能有一条（契约 01 §1.2.1）。
///
/// 三条语义照抄上游 `dsh-go` 的 `network_watch.dart`，理由逐条记在下面：
/// 1. **首个事件只建基线**：`onConnectivityChanged` 订阅后会立刻补发当前状态，
///    那不是「变化」。拿它当 kick 会让每次建连都白探一次，也让
///    「回前台探活」与「网络变化探活」的计数无法分辨。
/// 2. **`none` 不触发**：断网时探活必然失败，只会把状态机往 `failed` 推；
///    而网络恢复时还会再来一次真变化，届时再探才对（§7.4.2 原文即
///    「网络类型变化且不为 `none`」）。
/// 3. **插件缺失退化为只认回前台**：`connectivity_plus` 在桌面与测试环境
///    没有平台实现，抛异常不能把整条流带死——回前台那一路仍然有效（§7.4.1）。
///
/// 事件流是 `broadcast` 的：没有监听者时不做任何订阅，最后一个监听者取消后
/// 退订并丢弃基线，下次重新监听时第一个事件重新被当作基线。
library;

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, VoidCallback;

/// 回前台信号的接缝。
///
/// 抽出接口不是为了多一层抽象，而是因为 `AppLifecycleListener` 一旦构造就
/// 绑死 `WidgetsBinding`：测试里要能手动「回一次前台」，就不能让被测代码
/// 自己去 new 它。
abstract class ResumeSource {
  /// 订阅回前台，返回退订函数。
  void Function() subscribe(VoidCallback onResume);
}

/// 默认实现：`AppLifecycleListener(onResume:)`。
///
/// 构造失败（没有 `WidgetsBinding`）时退化为「永不回前台」，
/// 而不是让整条 kick 流建不起来——网络变化那一路不该被它拖死。
class LifecycleResumeSource implements ResumeSource {
  const LifecycleResumeSource();

  @override
  void Function() subscribe(VoidCallback onResume) {
    AppLifecycleListener? listener;
    try {
      listener = AppLifecycleListener(onResume: onResume);
    } on Object {
      return () {};
    }
    final AppLifecycleListener created = listener;
    return created.dispose;
  }
}

/// 网络变化 + 回前台的合并事件流（契约 07 §7.4）。
///
/// 流本身不带载荷，收到一个事件就是「该立刻看一次链路了」。订阅方是
/// `RemoteSessionPort`（它持有 `DshClient`），别处不要重复订阅。
class RemoteNetworkKicks {
  RemoteNetworkKicks({
    Stream<List<ConnectivityResult>> Function()? connectivityChanges,
    ResumeSource resumeSource = const LifecycleResumeSource(),
  }) : _connectivityChanges = connectivityChanges ?? _systemConnectivityChanges,
       _resumeSource = resumeSource {
    _kicks = StreamController<void>.broadcast(onListen: _start, onCancel: _stop);
  }

  /// 平台网络变化流。默认取 `Connectivity().onConnectivityChanged`。
  final Stream<List<ConnectivityResult>> Function() _connectivityChanges;

  /// 回前台信号源。
  final ResumeSource _resumeSource;

  late final StreamController<void> _kicks;
  StreamSubscription<List<ConnectivityResult>>? _connectivity;
  void Function()? _unsubscribeResume;

  /// 上一次网络状态。`null` = 还没建立基线，下一个事件不触发。
  List<ConnectivityResult>? _last;

  /// 合并后的事件流。可重复取，多个监听者共享同一份订阅。
  Stream<void> networkKicks() => _kicks.stream;

  /// 是否已订阅平台（诊断与测试用）。
  bool get isListening => _connectivity != null || _unsubscribeResume != null;

  /// 退订平台并关闭流。关闭后再取 [networkKicks] 得到一条已结束的流。
  Future<void> close() async {
    await _stop();
    if (!_kicks.isClosed) await _kicks.close();
  }

  void _start() {
    _last = null;
    try {
      _connectivity = _connectivityChanges().listen(
        _onConnectivity,
        onError: (Object _) {},
      );
    } on Object {
      // 插件缺失或平台不支持：退化为只认回前台（§7.4.1）。
      _connectivity = null;
    }
    try {
      _unsubscribeResume = _resumeSource.subscribe(_emit);
    } on Object {
      _unsubscribeResume = null;
    }
  }

  Future<void> _stop() async {
    final StreamSubscription<List<ConnectivityResult>>? connectivity = _connectivity;
    _connectivity = null;
    final void Function()? unsubscribe = _unsubscribeResume;
    _unsubscribeResume = null;
    _last = null;
    await connectivity?.cancel();
    unsubscribe?.call();
  }

  void _onConnectivity(List<ConnectivityResult> results) {
    final List<ConnectivityResult>? previous = _last;
    _last = results;
    // 首个事件只建基线：订阅瞬间补发的是当前状态，不是变化。
    if (previous == null) return;
    if (results.contains(ConnectivityResult.none)) return;
    _emit();
  }

  void _emit() {
    if (_kicks.isClosed) return;
    _kicks.add(null);
  }
}

/// 默认网络变化源。`Connectivity` 是单例，重复取不会多建一条 EventChannel。
Stream<List<ConnectivityResult>> _systemConnectivityChanges() => Connectivity().onConnectivityChanged;
