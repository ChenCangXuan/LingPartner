/// 管家接管的两个用户开关（设置 → 沟通与协同）。
///
/// 默认值只在这里写一次：消费侧（判据与装配点）读同一个值，不在别处再编
/// 一个默认，否则「页面上开着、实际按关跑」这类错位迟早出现。
library;

import 'steward_window.dart';

/// 管家接管的用户偏好快照。
class StewardSettings {
  const StewardSettings({
    this.summarizeHostTasks = true,
    this.silenceWindow = kStewardDefaultSilenceWindow,
  });

  /// 出厂口径：汇总开、静止 5 分钟（方案 2134 §三）。
  static const StewardSettings defaults = StewardSettings();

  /// 电脑手动任务的成果是否由伙伴汇总汇报（默认开）。
  ///
  /// 关掉后该会话的收尾汇报只进掌控看板与系统通知，不进主对话。
  final bool summarizeHostTasks;

  /// 静止等待时长：本轮收尾后人工静止多久才由伙伴接管（默认 5 分钟）。
  final Duration silenceWindow;

  StewardSettings copyWith({bool? summarizeHostTasks, Duration? silenceWindow}) {
    return StewardSettings(
      summarizeHostTasks: summarizeHostTasks ?? this.summarizeHostTasks,
      silenceWindow: silenceWindow ?? this.silenceWindow,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is StewardSettings &&
      other.summarizeHostTasks == summarizeHostTasks &&
      other.silenceWindow == silenceWindow;

  @override
  int get hashCode => Object.hash(summarizeHostTasks, silenceWindow);
}
