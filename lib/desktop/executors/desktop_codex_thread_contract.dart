library;

import 'execution_view_contract.dart';

/// 一条 Codex 会话由谁发起或接手。
enum DesktopCodexThreadOwnership {
  /// 用户在外部工具中打开。查看不需要接管，操作前必须核实原线程可恢复。
  external,

  /// 由灵伙伴发起，或已经核实接手了原线程。
  managed,
}

/// 原会话显示的权限范围。未知不能被当成只读或可写。
enum DesktopCodexThreadPermission { readOnly, workspaceWrite, unknown }

/// 不能恢复原线程时，供界面翻译成人话的核实结果。
enum DesktopCodexThreadResumeBlocker {
  running,
  directoryMismatch,
  modelUnavailable,
  permissionMismatch,
  occupied,
  stateUnknown,
  unavailable,
  unknown,
}

/// 后端核实后的手开 Codex 会话事实。
///
/// [directoryLabel] 和 [modelLabel] 是供界面直接展示的短标签，不承载原始路径、
/// 工程标识或凭据。外部会话只有在原目录、原模型和权限都核实通过，且原线程
/// 已明确空闲时，才可以不提供 [resumeBlocker]。
final class DesktopCodexThreadFacts {
  const DesktopCodexThreadFacts({
    required this.ownership,
    this.directoryLabel,
    this.modelLabel,
    this.permission = DesktopCodexThreadPermission.unknown,
    this.resumeBlocker,
    this.localConversationReadable = false,
  });

  final DesktopCodexThreadOwnership ownership;
  final String? directoryLabel;
  final String? modelLabel;
  final DesktopCodexThreadPermission permission;
  final DesktopCodexThreadResumeBlocker? resumeBlocker;

  /// 是否已经按这条外部会话核实，允许在当前电脑只读查看本人消息与助手可见回复。
  ///
  /// 列表可见、服务已连接或原工具里可写，都不能推断为可读。只有后端按会话
  /// 核实权限后才能为 true；页面还要同时收到只读读取回调才展示“查看对话”。
  final bool localConversationReadable;

  bool get isManaged => ownership == DesktopCodexThreadOwnership.managed;
  bool get isExternal => !isManaged;

  Map<String, Object?> toWire() => <String, Object?>{
    'ownership': ownership.name,
    'directoryLabel': directoryLabel,
    'modelLabel': modelLabel,
    'permission': permission.name,
    'resumeBlocker': resumeBlocker?.name,
    'localConversationReadable': localConversationReadable,
  };
}

enum DesktopCodexThreadDisposition { controlled, resumable, readOnly }

final class DesktopCodexThreadDecision {
  const DesktopCodexThreadDecision.controlled()
    : disposition = DesktopCodexThreadDisposition.controlled,
      blocker = null;

  const DesktopCodexThreadDecision.resumable()
    : disposition = DesktopCodexThreadDisposition.resumable,
      blocker = null;

  const DesktopCodexThreadDecision.readOnly(
    DesktopCodexThreadResumeBlocker value,
  ) : disposition = DesktopCodexThreadDisposition.readOnly,
      blocker = value;

  final DesktopCodexThreadDisposition disposition;
  final DesktopCodexThreadResumeBlocker? blocker;

  bool get controlled =>
      disposition == DesktopCodexThreadDisposition.controlled;
  bool get canOfferContinue =>
      disposition == DesktopCodexThreadDisposition.resumable;
  bool get readOnly => disposition == DesktopCodexThreadDisposition.readOnly;
}

/// 前端只按后端核实事实判断入口，不自行推断原目录、原模型或权限。
abstract final class DesktopCodexThreadPolicy {
  static DesktopCodexThreadDecision evaluate({
    required DesktopCodexThreadFacts facts,
    required bool? running,
    required TimelineStatus status,
  }) {
    if (facts.isManaged) {
      return const DesktopCodexThreadDecision.controlled();
    }
    if (running == true || _isRunning(status)) {
      return const DesktopCodexThreadDecision.readOnly(
        DesktopCodexThreadResumeBlocker.running,
      );
    }
    final blocker = facts.resumeBlocker;
    if (blocker != null) {
      return DesktopCodexThreadDecision.readOnly(blocker);
    }
    if (running != false && status != TimelineStatus.idle) {
      return const DesktopCodexThreadDecision.readOnly(
        DesktopCodexThreadResumeBlocker.stateUnknown,
      );
    }
    return const DesktopCodexThreadDecision.resumable();
  }

  static String reason(DesktopCodexThreadResumeBlocker blocker) =>
      switch (blocker) {
        DesktopCodexThreadResumeBlocker.running => '原会话正在运行，当前只能查看。',
        DesktopCodexThreadResumeBlocker.directoryMismatch =>
          '原目录不在当前授权范围，无法继续这条会话。',
        DesktopCodexThreadResumeBlocker.modelUnavailable =>
          '原模型当前不可用，无法继续这条会话。',
        DesktopCodexThreadResumeBlocker.permissionMismatch =>
          '原权限与当前授权不一致，无法继续这条会话。',
        DesktopCodexThreadResumeBlocker.occupied => '原会话正在别处使用，暂时不能接手。',
        DesktopCodexThreadResumeBlocker.stateUnknown => '还没确认原会话已空闲，暂时不能接手。',
        DesktopCodexThreadResumeBlocker.unavailable => '暂时无法连接原会话，当前只能查看。',
        DesktopCodexThreadResumeBlocker.unknown => '暂时无法确认能否继续，当前只能查看。',
      };

  static bool _isRunning(TimelineStatus status) => switch (status) {
    TimelineStatus.active ||
    TimelineStatus.streaming ||
    TimelineStatus.pending ||
    TimelineStatus.running ||
    TimelineStatus.awaitingApproval ||
    TimelineStatus.awaitingInput => true,
    _ => false,
  };
}
