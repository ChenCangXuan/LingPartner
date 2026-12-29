/// 进程内轻量域事件广播总线（WO-Q2；解决跨模块数据变更后订阅方无感知问题）。
///
/// 纯 Dart 实现（不依赖 Flutter，不反向依赖业务层），满足 `scripts/check_layering.py`
/// 的 `core/` 底层约束。各写入口（工作线终态、宿主提问、资料库、宿主会话状态）
/// 在落库/状态翻转后广播事件，订阅方按事件即时局部刷新，将定时轮询降级为兜底对账。
library;

import 'dart:async';

/// 封闭域事件基类。
sealed class PartnerDomainEvent {
  const PartnerDomainEvent({required this.occurredAt});

  final DateTime occurredAt;
}

/// 工作线状态或终态变更事件。
final class WorklineUpdatedEvent extends PartnerDomainEvent {
  const WorklineUpdatedEvent({
    required this.assignmentId,
    required this.activity,
    this.stopState,
    required super.occurredAt,
  });

  final String assignmentId;
  final String activity;
  final String? stopState;
}

/// 宿主澄清提问新增或解决事件。
final class HostAskChangedEvent extends PartnerDomainEvent {
  const HostAskChangedEvent({
    required this.askId,
    required this.resolved,
    required super.occurredAt,
  });

  final String askId;
  final bool resolved;
}

/// 资料库文档入库/更新/删除事件。
final class FileLibraryChangedEvent extends PartnerDomainEvent {
  const FileLibraryChangedEvent({
    required this.documentId,
    required super.occurredAt,
  });

  final String documentId;
}

/// 电脑宿主会话运行态翻转事件（如 `running: true -> false`）。
final class HostSessionStateEvent extends PartnerDomainEvent {
  const HostSessionStateEvent({
    required this.sessionId,
    required this.running,
    this.stopReason,
    required super.occurredAt,
  });

  final String sessionId;
  final bool running;
  final String? stopReason;
}

/// 心智记忆写入或删除事件。
final class MemoryChangedEvent extends PartnerDomainEvent {
  const MemoryChangedEvent({
    required this.personaKey,
    required this.path,
    required this.action,
    required super.occurredAt,
  });

  final String personaKey;
  final String path;
  final String action;
}

/// 用户画像写入更新事件。
final class PortraitUpdatedEvent extends PartnerDomainEvent {
  const PortraitUpdatedEvent({
    required this.personaKey,
    required this.dateKey,
    required this.revision,
    required super.occurredAt,
  });

  final String personaKey;
  final String dateKey;
  final int revision;
}

/// 自我叙述更新事件。
final class SelfNarrativeUpdatedEvent extends PartnerDomainEvent {
  const SelfNarrativeUpdatedEvent({
    required this.personaKey,
    required this.sectionKey,
    required this.revision,
    required super.occurredAt,
  });

  final String personaKey;
  final String sectionKey;
  final int revision;
}

/// 记录类型注册变更事件。
final class RecordTypesChangedEvent extends PartnerDomainEvent {
  const RecordTypesChangedEvent({
    required this.typeKey,
    required super.occurredAt,
  });

  final String typeKey;
}

/// 备份原子恢复完成事件（四套 SQLite 库已热重连、MD 文件已还原）。
final class BackupRestoredEvent extends PartnerDomainEvent {
  const BackupRestoredEvent({
    required this.backupDate,
    required this.restoredFiles,
    required this.restoredDatabases,
    required super.occurredAt,
  });

  final String backupDate;
  final int restoredFiles;
  final int restoredDatabases;
}

/// 主对话或伙伴会话写入新条目后的无条件刷新事件（不依赖原生悬浮窗通道是否在线）。
final class PartnerConversationUpdatedEvent extends PartnerDomainEvent {
  const PartnerConversationUpdatedEvent({
    required this.sessionId,
    required this.personaKey,
    this.source = 'turn',
    required super.occurredAt,
  });

  final String sessionId;
  final String personaKey;
  final String source;
}

/// 派活验收通过后联动通知关联清单任务完成的事件。
final class LinkedTaskApprovedEvent extends PartnerDomainEvent {
  const LinkedTaskApprovedEvent({
    required this.assignmentId,
    required this.taskId,
    required super.occurredAt,
  });

  final String assignmentId;
  final String taskId;
}

/// 三方统一水位线确认更新事件（掌控页 / 远控页 / 电脑端 sync 同步）。
final class MissionAckUpdatedEvent extends PartnerDomainEvent {
  const MissionAckUpdatedEvent({
    required this.rootSessionId,
    required this.uptoReportSeq,
    required this.action,
    required this.origin,
    required super.occurredAt,
  });

  final String rootSessionId;
  final int uptoReportSeq;
  final String action;
  final String origin;
}

/// 进程级广播总线（也支持单测自行构造独立实例）。
class PartnerDomainEventBus {
  PartnerDomainEventBus();

  static final PartnerDomainEventBus shared = PartnerDomainEventBus();

  final StreamController<PartnerDomainEvent> _controller =
      StreamController<PartnerDomainEvent>.broadcast(sync: false);

  /// 全部事件流。
  Stream<PartnerDomainEvent> get stream => _controller.stream;

  /// 按具体事件类型过滤订阅。
  Stream<T> on<T extends PartnerDomainEvent>() =>
      _controller.stream.where((PartnerDomainEvent e) => e is T).cast<T>();

  /// 广播一条事件（已关闭时静默忽略）。
  void emit(PartnerDomainEvent event) {
    if (_controller.isClosed) return;
    _controller.add(event);
  }

  /// 释放总线（仅单测独立实例调用；[shared] 随进程存活）。
  Future<void> close() => _controller.close();
}
