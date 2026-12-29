/// 停滞检测（契约 `06` §6.8.1、§6.8.3；W7 的落点）。
///
/// ## 为什么这个文件存在（而不是留在 `engine_ledger.dart` 里）
///
/// 契约 `06` §6.8 的「落点」一栏点名了 `lib/writechain/stall_detector.dart`
/// （原文：`实现：lib/writechain/stall_detector.dart`）。实现原本长在
/// `engine_ledger.dart` 里——契约点名的文件**不存在**，而逻辑在别处，
/// 这正是「契约点名的落点必须存在」要防的形态。
///
/// ## 主体在哪
///
/// **主体就是本文件**（从 `engine_ledger.dart` 搬过来的唯一实现，
/// 不是复制）。`engine_ledger.dart` 现在 `export` 本文件，
/// 所以既有 `import 'engine_ledger.dart'` 的调用方与测试一行不用改。
/// **全仓只有一份实现**——搬运的意义就在于此，不是为了多一个文件。
///
/// ## 判据来源（不可改）
///
/// **落在结构化事实，不落在模型判断。** 三条理由（契约 §6.8.2 原文）：
/// 1. 执行状态已经在账本里（`engine_actions` 的 status 与 reason_code），
///    规则判定近乎零成本；
/// 2. 模型判定慢一个数量级——停滞检测的收益是「早点发现」，慢判等于没判；
/// 3. 模型不可达时检测本身失效，而引擎恰恰在弱网时更容易挂。
///    用模型做检测，检测会在最需要它的时候死掉。
///
/// **不做什么**：不得使用模型判断「是否有实质进展」。不得把三个阈值
/// 写死成常量散落在多处——[StallThresholds] 是**唯一**一处配置。
library;

import 'engine_ledger.dart';

/// 停滞检测的三个阈值（§6.8.3：**必须集中一处配置**）。
///
/// 契约明令「不得把三个阈值写死成常量散落在多处」。这里就是那一处。
class StallThresholds {
  const StallThresholds({
    this.runningStall = const Duration(minutes: 30),
    this.connectionStale = const Duration(minutes: 5),
    this.processAbsentWindow = const Duration(minutes: 2),
  });

  /// 判据 1：engine 步骤 `running` 超此阈值无任何终态帧 → 判 `unknown`。
  final Duration runningStall;

  /// 判据 3：引擎连接断开超此上界 → 呈现层 `unavailable`，槽位归 `idle`。
  final Duration connectionStale;

  /// 判据 2：引擎进程缺席判定窗口 → 账本 `running` 行判 `unknown`。
  final Duration processAbsentWindow;

  Map<String, Object?> toJson() => <String, Object?>{
    'runningStall': runningStall.inSeconds,
    'connectionStale': connectionStale.inSeconds,
    'processAbsentWindow': processAbsentWindow.inSeconds,
  };
}

/// 停滞检测（§6.8.1）。
abstract final class StallDetector {
  /// 判据 1：`running` 超阈值无终态帧 → `unknown`（**不自动续办**）。
  static EngineStatus? byRunningAge({
    required EngineStatus status,
    required Duration sinceLastFrame,
    required StallThresholds thresholds,
  }) {
    if (status != EngineStatus.running) return null;
    if (sinceLastFrame < thresholds.runningStall) return null;
    return EngineStatus.unknown;
  }

  /// 判据 2：引擎进程不存在但账本有 `running` 行 → `unknown`。
  ///
  /// **这是一次有滞后的判定**（壳侧没有即时的进程存活查询，§6.8.1）。
  /// 因此它只用于把状态推进到 `unknown`，**不能反过来把 `unknown` 改回
  /// `running`**。
  static EngineStatus? byProcessAbsent({
    required EngineStatus status,
    required bool processAlive,
    required Duration absentFor,
    required StallThresholds thresholds,
  }) {
    if (status != EngineStatus.running) return null;
    if (processAlive) return null;
    if (absentFor < thresholds.processAbsentWindow) return null;
    return EngineStatus.unknown;
  }

  /// 判据 3：连接断开超上界 → 呈现层 unavailable（不改变账本状态）。
  static bool connectionUnavailable({
    required Duration sinceDisconnected,
    required StallThresholds thresholds,
  }) => sinceDisconnected >= thresholds.connectionStale;
}
