/// 一条正在播的动作（SPEC §2.1）。
///
/// ## 为什么不复用 `ShortEventCue` 之类的既有载体
///
/// 调度器的输出必须自带三件**只有调度器知道**的事实：
///
/// | 字段 | 谁用 | 为什么必须在这里 |
/// |---|---|---|
/// | `roundMs` | 两个表面各自排定时器 | 它来自 ANMF（§2.6），同一份素材只有一个值；让表面自己算就等于两处解析 |
/// | `startedAt` | `boundary()` 的时刻 | 跨表面重绑时**不重置**（§2.7），重置会让 boundary 漂移 |
/// | `surface` | 订阅方判「这条是不是给我的」 | 若各订阅方自算，交接那一帧会算出两个不同答案 |
///
/// `reason` 只进日志与单测（`scene` / `emotion` / `presentation` / `manual`），
/// 不上屏、不参与渲染。
library;

import 'activity_signal.dart';

/// 一条正在播的动作。
///
/// **不可变**：换表面用 [withSurface] 派生新值，不原地改。
class ActiveAction {
  const ActiveAction({
    required this.actionId,
    required this.roundMs,
    required this.startedAt,
    required this.sceneId,
    required this.surface,
    required this.reason,
  });

  /// pack 里的动作名（manifest 的 `extraAnimations` 键或六槽名）。
  final String actionId;

  /// 一个 round 的真实时长（来自 ANMF，见 SPEC §2.6）。**不是 manifest 声明值。**
  final int roundMs;

  /// 本 round 的起点。跨表面重绑时**不重置**（§2.7）。
  final DateTime startedAt;

  /// 决定这条动作时所处的情景。
  ///
  /// 用于 `SwitchClassifier`：打断判定的输入是「当前动作所属情景」与
  /// 「新情景」，不是「上一次聚合值」——后者在常规切换期间会先于画面变化。
  final SceneId sceneId;

  /// 当前表面：`seat` / `overlay`。
  final String surface;

  /// 为什么播它：`scene` / `emotion` / `presentation` / `manual`。
  ///
  /// **只进日志与断言**：`emotion` 是 §5.3 那条「剩余不足时允许播完」的
  /// 例外判据，所以它必须是一个可判等的稳定码，不能是中文。
  final String reason;

  /// 已经播了多少毫秒。
  int elapsedMsAt(DateTime now) => now.difference(startedAt).inMilliseconds;

  /// 还剩多少毫秒（钳到 `[0, roundMs]`）。
  ///
  /// 时钟回拨或时间超前时不会出现负数/超过一圈的值——`remainingMsAt` 的
  /// 两个消费方（§5.3 的宽限判定、席位回槽）都假定它落在区间内。
  int remainingMsAt(DateTime now) {
    final int left = roundMs - elapsedMsAt(now);
    return left.clamp(0, roundMs);
  }

  /// 换表面：**只改 `surface`**。
  ///
  /// `startedAt` / `roundMs` 一律照抄——这是 §2.7 的核心：调度相位不随
  /// 表面重绑重置，否则每展开/收起一次对话页，boundary 就往后漂一个 round。
  ActiveAction withSurface(String next) => ActiveAction(
    actionId: actionId,
    roundMs: roundMs,
    startedAt: startedAt,
    sceneId: sceneId,
    surface: next,
    reason: reason,
  );

  @override
  String toString() =>
      'ActiveAction($actionId, ${roundMs}ms, scene=${sceneId.wire}, '
      'surface=$surface, reason=$reason)';
}
