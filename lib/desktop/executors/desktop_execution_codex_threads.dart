part of 'desktop_execution_runtime.dart';

/// 从最近一次 `thread/list` 核实并保留的顶层 Codex 会话事实。
///
/// 只保留界面可展示的短标签与可操作性依据，不保留本机完整路径、正文或凭据。
final class _CodexThreadRecord {
  _CodexThreadRecord({
    required this.id,
    required this.title,
    required this.directoryLabel,
    required this.modelLabel,
    required this.permission,
    required this.status,
    required this.running,
    required this.localConversationReadable,
    required this.reviewable,
    required this.originFingerprint,
  });

  final String id;
  final String title;
  final String? directoryLabel;
  final String? modelLabel;
  final DesktopCodexThreadPermission permission;
  final bool localConversationReadable;
  final bool reviewable;
  final String originFingerprint;
  TimelineStatus status;
  bool? running;

  /// 最近一次核对时是否已由当前来源确认受管；用于发现受管状态丢失。
  bool managed = false;

  DesktopExecutionThread toThread() => DesktopExecutionThread(
    thread: id,
    title: title,
    status: status,
    running: running,
  );

  /// 只有原目录、原模型、原权限都已核实且原线程明确空闲时才能不给出原因。
  DesktopCodexThreadResumeBlocker? get resumeBlocker {
    if (running == true || _codexStatusIsRunning(status)) {
      return DesktopCodexThreadResumeBlocker.running;
    }
    if (directoryLabel == null) {
      return DesktopCodexThreadResumeBlocker.directoryMismatch;
    }
    if (running != false || status != TimelineStatus.idle) {
      return DesktopCodexThreadResumeBlocker.stateUnknown;
    }
    if (modelLabel == null) {
      return DesktopCodexThreadResumeBlocker.modelUnavailable;
    }
    if (permission == DesktopCodexThreadPermission.unknown) {
      return DesktopCodexThreadResumeBlocker.unknown;
    }
    return null;
  }

  DesktopCodexThreadFacts toFacts({
    required bool managed,
    required bool sourceAvailable,
  }) => DesktopCodexThreadFacts(
    ownership: managed
        ? DesktopCodexThreadOwnership.managed
        : DesktopCodexThreadOwnership.external,
    directoryLabel: directoryLabel,
    modelLabel: modelLabel,
    permission: permission,
    resumeBlocker: managed
        ? null
        : sourceAvailable
        ? resumeBlocker
        : DesktopCodexThreadResumeBlocker.unavailable,
    localConversationReadable:
        !managed && sourceAvailable && localConversationReadable,
  );
}

DesktopCodexThreadFacts? _codexThreadFactsFor(
  DesktopExecutionRuntime runtime,
  String threadId,
) {
  if (runtime._closed) return null;
  final record = runtime._codexThreadRecords[threadId];
  if (record == null) return null;
  final service = runtime._codexService;
  final session = runtime._codexSession;
  final available = service != null
      ? service.isReady
      : session != null && session.isReady;
  final managed =
      available && service != null && service.canControlThread(threadId);
  // 曾经受管、现在不再受管，说明原会话已关闭、被删除或设置已变，不能沿用旧事实。
  if (record.managed && !managed) return null;
  if (managed) record.managed = true;
  return record.toFacts(managed: managed, sourceAvailable: available);
}

List<_CodexThreadRecord> _storeCodexThreadRecords(
  DesktopExecutionRuntime runtime,
  List<CodexObject> rows,
) {
  final service = runtime._codexService;
  final records = _readCodexThreadRecords(rows, serviceBacked: service != null);
  for (final record in records) {
    record.managed =
        service != null &&
        service.isReady &&
        service.canControlThread(record.id);
  }
  runtime._codexThreadRecords
    ..clear()
    ..addEntries(records.map((record) => MapEntry(record.id, record)));
  return records;
}

void _clearCodexThreadRecords(DesktopExecutionRuntime runtime) {
  runtime._codexThreadRecords.clear();
}

void _applyCodexThreadStatusFollow(
  DesktopExecutionRuntime runtime,
  ExecutionFollowUpdate update,
) {
  final thread = update.thread;
  if (thread == null) return;
  final record = runtime._codexThreadRecords[thread.thread];
  if (record == null) return;
  for (final item in update.items) {
    if (item.kind != TimelineKind.status) continue;
    if (item.origin.provider != ExecutionProvider.codex) continue;
    if (item.origin.method != 'thread/status/changed') continue;
    record
      ..status = item.status
      ..running = _codexRunningForStatus(item.status);
  }
}

CodexExecutionService _requireCodexThreadControl(
  DesktopExecutionRuntime runtime,
  String threadId,
) {
  final service = runtime._requireCodexService();
  if (!runtime._codexThreadRecords.containsKey(threadId)) {
    throw const CodexAppServerFailure('unauthorized-thread');
  }
  if (!service.canControlThread(threadId)) {
    throw const CodexAppServerFailure('thread-not-open');
  }
  return service;
}

bool _isControllableCodexRequest(
  DesktopExecutionRuntime runtime,
  CodexExecutionService service,
  CodexServerRequest request,
) {
  if (runtime._closed || !service.isReady) return false;
  final threadId = request.params['threadId'];
  return _isValidCodexThreadId(threadId) &&
      runtime._codexThreadRecords.containsKey(threadId) &&
      service.canControlThread(threadId as String);
}

void _requireCodexRequestControl(
  DesktopExecutionRuntime runtime,
  CodexExecutionService service,
  CodexServerRequest request,
) {
  final threadId = request.params['threadId'];
  if (!_isValidCodexThreadId(threadId)) {
    throw const CodexAppServerFailure('unauthorized-thread');
  }
  if (!runtime._codexThreadRecords.containsKey(threadId) ||
      !service.canControlThread(threadId as String)) {
    throw const CodexAppServerFailure('thread-not-open');
  }
}

List<_CodexThreadRecord> _readCodexThreadRecords(
  List<CodexObject> rows, {
  required bool serviceBacked,
}) {
  final records = <_CodexThreadRecord>[];
  final seen = <String>{};
  for (final row in rows) {
    final record = _readCodexThreadRecord(row, serviceBacked: serviceBacked);
    if (record == null || !seen.add(record.id)) continue;
    records.add(record);
  }
  return records;
}

_CodexThreadRecord? _readCodexThreadRecord(
  CodexObject row, {
  required bool serviceBacked,
}) {
  final id = _codexThreadId(row);
  if (id == null || !_codexTopLevelThread(row)) return null;
  return _CodexThreadRecord(
    id: id,
    title: _safeTitle(row['name'], id),
    directoryLabel: _codexDirectoryLabel(row['cwd']),
    modelLabel: _codexModelLabel(row['model']),
    permission: _codexThreadPermission(row),
    status: _codexThreadStatus(row),
    running: _codexThreadRunning(row),
    localConversationReadable: serviceBacked && canReadCodexConversation(row),
    reviewable: serviceBacked && _canReviewOrigin(row),
    originFingerprint: _originFingerprint(row),
  );
}

bool _codexTopLevelThread(CodexObject row) {
  if (row['archived'] != null && row['archived'] != false) return false;
  if (row['ephemeral'] == true) return false;
  if (row['parentThreadId'] != null) return false;
  if (row['ancestorThreadId'] != null) return false;
  if (row['attachedToThreadId'] != null) return false;
  if (row['isSubagent'] == true) return false;
  if (row['agentNickname'] != null || row['agentRole'] != null) return false;
  final source = row['source'];
  if (source is String && source.startsWith('subAgent')) return false;
  if (source is Map) {
    if (source['subAgent'] != null) return false;
    final custom = source['custom'];
    if (custom is String && custom.toLowerCase().startsWith('subagent')) {
      return false;
    }
  }
  final kind = row['threadSource'];
  if (kind is String && kind.startsWith('subAgent')) return false;
  return true;
}

String? _codexDirectoryLabel(Object? raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  if (value.isEmpty ||
      value.length > 4096 ||
      _codexControlChars.hasMatch(value)) {
    return null;
  }
  final segments = value
      .replaceAll('\\', '/')
      .split('/')
      .where((segment) => segment.isNotEmpty && segment != '.')
      .toList(growable: false);
  if (segments.isEmpty) return null;
  final label = segments.last;
  if (label == '..' || label.length > 255) return null;
  return _codexClipLabel(label, 24);
}

String? _codexModelLabel(Object? raw) {
  if (raw is! String) return null;
  if (raw.isEmpty ||
      raw.trim() != raw ||
      raw.length > 256 ||
      _codexControlChars.hasMatch(raw)) {
    return null;
  }
  return _codexClipLabel(raw, 40);
}

/// 只读取 `thread/list` 中明确给出的沙箱范围；没有可靠字段时保持未知。
DesktopCodexThreadPermission _codexThreadPermission(CodexObject row) {
  DesktopCodexThreadPermission? resolved;
  for (final key in const <String>['sandboxPolicy', 'sandbox']) {
    if (!row.containsKey(key)) continue;
    final raw = row[key];
    if (raw == null) continue;
    final value = _codexSandboxPermission(raw);
    if (value == null) return DesktopCodexThreadPermission.unknown;
    if (resolved != null && resolved != value) {
      return DesktopCodexThreadPermission.unknown;
    }
    resolved = value;
  }
  return resolved ?? DesktopCodexThreadPermission.unknown;
}

DesktopCodexThreadPermission? _codexSandboxPermission(Object? raw) {
  final type = raw is Map ? raw['type'] : raw;
  return switch (type) {
    'readOnly' || 'read-only' => DesktopCodexThreadPermission.readOnly,
    'workspaceWrite' ||
    'workspace-write' => DesktopCodexThreadPermission.workspaceWrite,
    _ => null,
  };
}

bool _isValidCodexThreadId(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.trim() == value &&
    value.length <= 256 &&
    !_codexControlChars.hasMatch(value) &&
    !value.contains('/') &&
    !value.contains('\\');

final RegExp _codexControlChars = RegExp(r'[\x00-\x1f\x7f]');

String _codexClipLabel(String value, int max) =>
    value.length <= max ? value : '${value.substring(0, max - 1)}…';

bool _codexStatusIsRunning(TimelineStatus status) => switch (status) {
  TimelineStatus.active ||
  TimelineStatus.streaming ||
  TimelineStatus.pending ||
  TimelineStatus.running ||
  TimelineStatus.awaitingApproval ||
  TimelineStatus.awaitingInput => true,
  _ => false,
};

bool? _codexRunningForStatus(TimelineStatus status) => switch (status) {
  TimelineStatus.active || TimelineStatus.running => true,
  TimelineStatus.idle => false,
  _ => null,
};

/// 仅桌面本机的显式阅读操作。换连接、换会话或撤销核实后，丢弃在途正文。
extension DesktopCodexConversationAccess on DesktopExecutionRuntime {
  Future<DesktopLocalConversationPage> readLocalCodexConversation(
    String threadId, {
    String? cursor,
  }) async {
    final service = _codexService;
    final record = _codexThreadRecords[threadId];
    if (_closed || service == null || !service.isReady) {
      return DesktopLocalConversationPage.unavailable(
        DesktopLocalConversationIssue.unavailable,
      );
    }
    if (record == null ||
        codexThreadFacts(threadId)?.localConversationReadable != true) {
      return DesktopLocalConversationPage.unavailable(
        DesktopLocalConversationIssue.unauthorized,
      );
    }
    final result = await service.readLocalConversation(
      threadId,
      cursor: cursor,
    );
    if (_closed ||
        service != _codexService ||
        _codexThreadRecords[threadId] != record ||
        codexThreadFacts(threadId)?.localConversationReadable != true) {
      return DesktopLocalConversationPage.unavailable(
        DesktopLocalConversationIssue.changed,
      );
    }
    return result;
  }
}
