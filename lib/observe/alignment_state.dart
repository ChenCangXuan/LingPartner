/// 计划对齐状态机（契约 `08` §8.9.4；V35）。
///
/// **八态闭集**，迁移只有合法路径：
///
/// | 状态 | 含义 | 合法来源 |
/// |---|---|---|
/// | `planned` | 窗口已到，尚未观察 | 窗口开始（初始态） |
/// | `on_track` | 窗口内进入对齐活动 | `planned` / `recovered` |
/// | `deviating` | 切到不一致活动且持续 ≥ D | `on_track` |
/// | `recovered` | 回到对齐活动 | `deviating` |
/// | `behind_schedule` | 窗口到点始终未见计划行为 | `planned` |
/// | `ahead_done` | 窗口结束前完成 | `on_track` |
/// | `missed` | 窗口结束未完成 | `behind_schedule` / `on_track` / `deviating` |
/// | `paused` | 用户显式暂停或声明休息 | **任意态** |
///
/// ## 分工的铁律（§8.9.4）
///
/// > **谁写 `state`**：模型判定「是否一致」，程序校验「迁移是否合法」并落行。
/// > **程序不自己判一致**（C7）。
///
/// 这句话的可执行含义：本文件**没有**「这帧像不像在学习」的判断。
/// 它接收的是**模型给的结论**（`activityMatchesPlan`），只做两件事——
/// 校验迁移合法、算「某状态持续多久」。
///
/// ## `interleaved` 的处理
///
/// `interleaved=1` 的段**不产生候选**（理由是多任务交替时催一句毫无价值）。
/// 本文件把它建模成「状态不变、且标记 suppressed」，而不是一个新状态——
/// 它描述的是「这段观察不可用于判断」，不是「任务处于什么状态」。
library;

/// 对齐状态闭集：**八个，一个不多**（§8.9.4）。
enum AlignmentState {
  planned('planned'),
  onTrack('on_track'),
  deviating('deviating'),
  recovered('recovered'),
  behindSchedule('behind_schedule'),
  aheadDone('ahead_done'),
  missed('missed'),
  paused('paused');

  const AlignmentState(this.wire);

  final String wire;

  /// 是否终态（不再有出边，除 `paused` 可恢复）。
  ///
  /// `ahead_done` / `missed` 是终态——它们是窗口结束后的事实。
  /// `paused` **不是**终态：用户说「我休息一下」，之后会回到某个态。
  bool get isTerminal => this == aheadDone || this == missed;

  static AlignmentState? tryParse(Object? value) {
    if (value is! String) return null;
    for (final AlignmentState s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }

  /// 全部 wire 值（供门禁与快照比对）。
  static const List<String> allWires = <String>[
    'planned',
    'on_track',
    'deviating',
    'recovered',
    'behind_schedule',
    'ahead_done',
    'missed',
    'paused',
  ];
}

/// 一次迁移尝试的结果。
class TransitionResult {
  const TransitionResult({
    required this.accepted,
    required this.next,
    this.rejection,
  });

  /// 是否被接受。
  final bool accepted;

  /// 接受后的状态（被拒时等于原状态）。
  final AlignmentState next;

  /// 拒绝原因（`illegal-transition` / `terminal-state` / `interleaved-suppressed`）。
  final String? rejection;
}

/// 对齐状态机。
///
/// **纯函数式**：`next(from, to)` 只依赖入参，自身无状态。
/// 状态持久化归调用方（写 `plan_alignments.state`）。
abstract final class AlignmentStateMachine {
  /// 合法迁移表（唯一真源）。
  ///
  /// 用 `Map` 而不是散落的 `if`：迁移规则**可枚举**，
  /// 单测能遍历它证明「闭集内每一条都覆盖到」。
  static const Map<AlignmentState, Set<AlignmentState>> allowed =
      <AlignmentState, Set<AlignmentState>>{
        // planned：窗口已到，尚未观察。出边：看到对齐活动 → on_track；
        // 到点没见到 → behind_schedule；用户暂停 → paused。
        AlignmentState.planned: <AlignmentState>{
          AlignmentState.onTrack,
          AlignmentState.behindSchedule,
          AlignmentState.paused,
        },
        // on_track：出边：偏离 / 完成 / 到点未完成 / 暂停。
        AlignmentState.onTrack: <AlignmentState>{
          AlignmentState.deviating,
          AlignmentState.aheadDone,
          AlignmentState.missed,
          AlignmentState.paused,
        },
        // deviating：出边：回来 / 到点未完成 / 暂停。
        AlignmentState.deviating: <AlignmentState>{
          AlignmentState.recovered,
          AlignmentState.missed,
          AlignmentState.paused,
        },
        // recovered：出边：再次对齐（on_track）/ 再偏离 / 到点 / 暂停。
        AlignmentState.recovered: <AlignmentState>{
          AlignmentState.onTrack,
          AlignmentState.deviating,
          AlignmentState.missed,
          AlignmentState.paused,
        },
        // behind_schedule：出边：完成后补记 / 到点未完成 / 暂停。
        AlignmentState.behindSchedule: <AlignmentState>{
          AlignmentState.missed,
          AlignmentState.paused,
        },
        // 终态：不可再迁出（除 paused 的显式恢复由上层处理）。
        AlignmentState.aheadDone: <AlignmentState>{},
        AlignmentState.missed: <AlignmentState>{},
        // paused：任意态可暂停，暂停后可回到任一非终态。
        AlignmentState.paused: <AlignmentState>{
          AlignmentState.planned,
          AlignmentState.onTrack,
          AlignmentState.deviating,
          AlignmentState.recovered,
          AlignmentState.behindSchedule,
          AlignmentState.missed,
        },
      };

  /// 校验并返回迁移结果。
  ///
  /// **它不判断「该不该迁」，只判断「能不能迁」。**
  /// 调用方必须先拿到模型的结论，再来问这里。
  static TransitionResult next({
    required AlignmentState from,
    required AlignmentState to,
  }) {
    if (from == to) {
      // 自迁是无操作，不算非法（模型可能重复给同一结论）。
      return TransitionResult(accepted: true, next: from);
    }
    if (from.isTerminal) {
      return TransitionResult(
        accepted: false,
        next: from,
        rejection: 'terminal-state',
      );
    }
    final Set<AlignmentState> allowedNext = allowed[from] ?? <AlignmentState>{};
    if (!allowedNext.contains(to)) {
      return TransitionResult(
        accepted: false,
        next: from,
        rejection: 'illegal-transition',
      );
    }
    return TransitionResult(accepted: true, next: to);
  }

  /// 全部合法迁移对（供单测遍历）。
  static List<(AlignmentState, AlignmentState)> allAllowedPairs() {
    final List<(AlignmentState, AlignmentState)> out =
        <(AlignmentState, AlignmentState)>[];
    for (final MapEntry<AlignmentState, Set<AlignmentState>> e
        in allowed.entries) {
      for (final AlignmentState to in e.value) {
        out.add((e.key, to));
      }
    }
    return out;
  }

  /// 全部非法迁移对（闭集内所有未被 [allowed] 覆盖的组合）。
  static List<(AlignmentState, AlignmentState)> allIllegalPairs() {
    final List<(AlignmentState, AlignmentState)> out =
        <(AlignmentState, AlignmentState)>[];
    for (final AlignmentState from in AlignmentState.values) {
      for (final AlignmentState to in AlignmentState.values) {
        if (from == to) continue;
        if ((allowed[from] ?? <AlignmentState>{}).contains(to)) continue;
        out.add((from, to));
      }
    }
    return out;
  }
}

/// 偏离持续时长计算器（`deviating` 的前提是「持续 ≥ D」）。
///
/// **它只算时长，不判断「这算不算偏离」**——后者是模型给的。
/// 这个区分很关键：如果把「像不像偏离」也放进这里，
/// 就成了程序层做语义判断（§8.5.3 禁止）。
class DeviationDurationTracker {
  DeviationDurationTracker({
    required this.threshold,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// 偏离时长阈值 D（来自配置，**不写死**）。
  final Duration threshold;

  /// 当前时刻来源（与调用方共用同一注入时钟，不直接读墙钟）。
  final DateTime Function() _clock;

  DateTime? _deviatingSince;

  /// 当前已持续偏离多久（未处于偏离时为 null）。
  Duration? get elapsed {
    final DateTime? since = _deviatingSince;
    if (since == null) return null;
    return _clock().difference(since);
  }

  /// 进入偏离（记录起点）。
  void beginDeviation(DateTime at) => _deviatingSince = at;

  /// 离开偏离。
  void endDeviation() => _deviatingSince = null;

  /// 给定时刻是否已达到阈值。
  ///
  /// **只有达到阈值才允许把状态写成 `deviating`**——
  /// 短暂切走再回来不该被记成偏离。
  bool reachedThresholdAt(DateTime now) {
    final DateTime? since = _deviatingSince;
    if (since == null) return false;
    return now.difference(since) >= threshold;
  }
}

/// 多任务交替段（`interleaved=1`）。
///
/// §8.9.4：`interleaved=1` 的段**不产生候选**，
/// 理由是多任务交替时催一句毫无价值。
///
/// **它不是一个对齐状态**——它描述「这段观察不可用于判断」。
/// 所以它不放进 [AlignmentState]，而是一个独立的抑制标记。
class InterleavedSuppression {
  const InterleavedSuppression({required this.isInterleaved});

  /// 模型给的 `interleaved` 结论。
  final bool isInterleaved;

  /// 是否应抑制候选生成。
  bool get suppressesCandidate => isInterleaved;

  /// 给状态机的迁移建议：交替段不改状态。
  TransitionResult applyTo({
    required AlignmentState current,
    required AlignmentState proposed,
  }) {
    if (!isInterleaved) {
      return AlignmentStateMachine.next(from: current, to: proposed);
    }
    return TransitionResult(
      accepted: false,
      next: current,
      rejection: 'interleaved-suppressed',
    );
  }
}
