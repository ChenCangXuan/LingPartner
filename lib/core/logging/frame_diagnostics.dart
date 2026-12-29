/// 帧诊断（2026-11-10，本工程**不采集**）。
///
/// 旧工程的 `frame_diagnostics.dart` 用 `SchedulerBinding.addTimingsCallback`
/// 采集每帧构建/光栅耗时，给性能面板用。本工程的性能基线走
/// `lib/core/logging/` 的既有通道与 `PerformancePolicy`（原生侧自适应降档），
/// Dart 侧没有"逐帧计时"这套。
///
/// 拷入的 `task_board_page.dart` 在三处调 `FrameDiagnostics.xxx` 做「这一屏
/// 有多少帧超预算」的埋点。本工程保留调用点（它们是真实代码的一部分，
/// 删了会让下一轮移植时看不见这个观察点），但**方法体是空操作**：
///
/// - 不装 `addTimingsCallback`：逐帧回调在低端机上有实测开销；
/// - 不写日志：那会在滚动时刷屏，把真正的问题埋掉。
///
/// ## 这不是"假装有"
///
/// 方法体显式注释「本工程不采集」，并且**没有**任何计数器/统计字段返回假数据
/// ——调用方拿不到"看起来很专业但全是 0"的数字。
///
/// ## 删除条件
///
/// 本工程真做性能面板时，按 `PerformancePolicy` 的口径实现，替换本文件。
library;

/// 帧诊断入口（本工程空实现，见文件头）。
abstract final class FrameDiagnostics {
  FrameDiagnostics._();

  /// 开始一屏的帧采集。**本工程空操作**。
  static void beginScreen(String screen) {}

  /// 结束一屏的帧采集。**本工程空操作**。
  static void endScreen(String screen) {}

  /// 记一个自定义标记。**本工程空操作**。
  static void mark(String label) {}

  /// 记「导航动画结束」。**本工程空操作**。
  ///
  /// 旧工程用它把「从点击到下一屏首帧」的耗时打进性能面板。
  /// 本工程不采集逐帧数据（见文件头），保留方法只为不动调用点。
  static void markNavEnd(String route) {}
}
