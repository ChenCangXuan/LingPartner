import 'dart:async';

import '../core/logging/app_logger.dart';
import '../core/work/work_types.dart';
import 'work_runtime.dart' show FollowUpResult;

/// 到期扫描的固定节拍。扫描只观察已持久化事实，不在内存里保存待办。
const Duration kWorkFollowUpCycleInterval = Duration(seconds: 30);

typedef WorkFollowUpTick = Future<WorkFollowUpCycleReport> Function(
  DateTime now,
);

/// 一次周期扫描的可核对结果。只记计数，不携带工作正文或外部错误。
final class WorkFollowUpCycleReport {
  const WorkFollowUpCycleReport({
    required this.verified,
    this.works = 0,
    this.actions = 0,
    this.confirmed = 0,
    this.unknown = 0,
    this.rejected = 0,
    this.failed = 0,
  });

  factory WorkFollowUpCycleReport.fromResults(
    Iterable<FollowUpResult> results, {
    required bool verified,
    int works = 0,
  }) {
    var actions = 0;
    var confirmed = 0;
    var unknown = 0;
    var rejected = 0;
    for (final result in results) {
      actions++;
      switch (result.result.status) {
        case MutationStatus.applied:
        case MutationStatus.duplicate:
          confirmed++;
        case MutationStatus.unknown:
          unknown++;
        case MutationStatus.stale:
        case MutationStatus.conflict:
        case MutationStatus.denied:
        case MutationStatus.pending:
          rejected++;
      }
    }
    return WorkFollowUpCycleReport(
      verified: verified,
      works: works,
      actions: actions,
      confirmed: confirmed,
      unknown: unknown,
      rejected: rejected,
    );
  }

  /// 本轮开始前是否取得了当前已认证来源。
  final bool verified;

  /// 本轮实际打开并检查的工作数。
  final int works;

  /// 本轮处理到的到期或待复核动作数。
  final int actions;

  /// 已写入正式回执的动作数。
  final int confirmed;

  /// 尚无真实回执、必须保留待核的动作数。
  final int unknown;

  /// 版本过期、越权、暂不可处理或未决的动作数。
  final int rejected;

  /// 因本地读取或运行器异常而未完成的扫描数。
  final int failed;

  Map<String, Object?> toJson() => <String, Object?>{
    'verified': verified,
    'works': works,
    'actions': actions,
    'confirmed': confirmed,
    'unknown': unknown,
    'rejected': rejected,
    'failed': failed,
  };
}

/// 独立的低频扫描器。时钟和单轮扫描都由调用方注入，便于确定时间边界。
///
/// 定时器只负责触发；动作领取、暂停/待答判断、版本冲突和未知回执都以
/// 持久库中的事实为准。同拍重复调用复用同一个 Future，避免叠跑。
final class WorkFollowUpCycle {
  WorkFollowUpCycle({
    required this.tick,
    required this.clock,
    this.interval = kWorkFollowUpCycleInterval,
    this.onReport,
  }) : assert(interval > Duration.zero);

  final WorkFollowUpTick tick;
  final DateTime Function() clock;
  final Duration interval;
  final void Function(WorkFollowUpCycleReport report)? onReport;

  Timer? _timer;
  Future<WorkFollowUpCycleReport>? _inFlight;

  bool get isRunning => _timer != null;

  /// 起定时器并在启动时立即补扫一次，覆盖进程退出期间到期的动作。
  void start() {
    if (_timer != null) return;
    unawaited(tickOnce());
    _timer = Timer.periodic(interval, (_) => unawaited(tickOnce()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// 同拍重复调用返回同一扫描结果，不产生第二次领取或通知。
  Future<WorkFollowUpCycleReport> tickOnce() {
    final active = _inFlight;
    if (active != null) return active;
    late final Future<WorkFollowUpCycleReport> run;
    run = Future<WorkFollowUpCycleReport>.sync(() => tick(clock()))
        .then<WorkFollowUpCycleReport>(
          (report) {
            _emit(report);
            return report;
          },
          onError: (Object error) {
            final failed = WorkFollowUpCycleReport(verified: false, failed: 1);
            AppLogger.instance.w(
              '主动跟进周期扫描失败 type=${error.runtimeType}',
              tag: LogTag.worker,
            );
            _emit(failed);
            return failed;
          },
        )
        .whenComplete(() {
          if (identical(_inFlight, run)) _inFlight = null;
        });
    _inFlight = run;
    return run;
  }

  void _emit(WorkFollowUpCycleReport report) {
    try {
      onReport?.call(report);
    } on Object catch (error) {
      AppLogger.instance.w(
        '主动跟进周期观察回调失败 type=${error.runtimeType}',
        tag: LogTag.worker,
      );
    }
  }
}
