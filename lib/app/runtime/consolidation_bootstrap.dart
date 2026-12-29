/// 巩固调度装配的进程级句柄、前台补跑观察器与白话摘要写入（W5-1 第 3 笔 3a 从 lib/main.dart 下沉）。
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../core/logging/app_logger.dart';
import '../../data/db/worker_assignment_store.dart';
import '../../data/partner_data_layer.dart';
import '../../worker/consolidation_assembly.dart'
    show ConsolidationScheduleHandle;

import './app_runtime_container.dart';

/// 巩固调度句柄（装配成功后才有值），按人格分桶（W2-1）。
///
/// 留着它只为一件事：调试口与页面能确认调度到底起没起，而不是看日志猜。
/// 键是人格键、值是那一份调度：每个已配置人格各起各的定时器，谁也不会在
/// 用户换人之后替另一个人继续跑巩固（串数据的直接来源就是单句柄）。
final Map<String, ConsolidationScheduleHandle> consolidationScheduleHandles =
    <String, ConsolidationScheduleHandle>{};

/// App 切回前台（`AppLifecycleState.resumed`）全人格巩固补跑观察器。
///
/// Android 夜间锁屏进入 Doze 或进程长时间挂起后，进程内 `DayBoundaryTimer` 可能
/// 错失零点；切回前台时带节流与单飞保护触发全人格补跑，避免频繁切屏重复扫盘。
class ConsolidationResumeObserver with WidgetsBindingObserver {
  ConsolidationResumeObserver({
    required this.onResumed,
    this.minInterval = const Duration(minutes: 15),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Future<void> Function() onResumed;
  final Duration minInterval;
  final DateTime Function() _clock;

  DateTime? _lastTriggeredAt;
  bool _running = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    unawaited(triggerIfEligible());
  }

  /// 带最小节流间隔与单飞保护的补跑触发入口（测试可直接调用验证）。
  Future<bool> triggerIfEligible() async {
    if (_running) return false;
    final DateTime now = _clock();
    final DateTime? last = _lastTriggeredAt;
    if (last != null && now.difference(last) < minInterval) {
      return false;
    }
    _running = true;
    _lastTriggeredAt = now;
    try {
      await onResumed();
      return true;
    } on Object catch (error) {
      AppLogger.instance.w(
        '前台恢复巩固补跑失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return false;
    } finally {
      _running = false;
    }
  }
}

ConsolidationResumeObserver? _resumeObserver;

/// 注册 App 切回前台时的全人格巩固补跑监听（重复调用自动替换旧观察器）。
ConsolidationResumeObserver installConsolidationResumeCatchup({
  required Future<void> Function() onResumed,
  Duration minInterval = const Duration(minutes: 15),
  DateTime Function()? clock,
}) {
  uninstallConsolidationResumeCatchup();
  final ConsolidationResumeObserver observer = ConsolidationResumeObserver(
    onResumed: onResumed,
    minInterval: minInterval,
    clock: clock,
  );
  _resumeObserver = observer;
  try {
    WidgetsBinding.instance.addObserver(observer);
  } on Object {
    // 非 Flutter binding 单测环境下静默跳过绑定，不影响观察器逻辑。
  }
  return observer;
}

/// 卸载前台巩固补跑监听（测试清理或重建装配时调用）。
void uninstallConsolidationResumeCatchup() {
  final ConsolidationResumeObserver? current = _resumeObserver;
  if (current == null) return;
  _resumeObserver = null;
  try {
    WidgetsBinding.instance.removeObserver(current);
  } on Object {
    // 忽略未初始化 binding。
  }
}

/// 把轻量层这一轮真的开口说的话写进工作线的白话正文（D55）。
///
/// 失败不抛：详情页少一段正文不该让这一轮回复失败，写不进去只记日志。
Future<void> writePlainSummaryForRunner(
  List<String> worklineIds,
  String text,
) async {
  final PartnerDataLayer? layer =
      AppRuntimeContainer.instance.partnerDataLayer;
  if (layer == null) return;
  final WorkerAssignmentStore store = WorkerAssignmentStore(
    db: layer.partnerDatabase,
  );
  for (final String id in worklineIds) {
    try {
      await store.setPlainSummary(id, text);
    } on Object catch (error) {
      AppLogger.instance.w(
        '白话正文写入失败 id=$id type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
  }
}
