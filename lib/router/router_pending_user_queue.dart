part of 'router_loop.dart';

/// 阶段二全双工实时注入的用户消息。
class PendingUserMessage {
  const PendingUserMessage({
    required this.text,
    required this.at,
    this.inputRef,
    this.contentParts = const <ModelContentPart>[],
    this.persistedAttachments = const <PersistedChatAttachment>[],
    this.onConsumed,
  });

  final String text;
  final InputRef? inputRef;
  final DateTime at;
  final List<ModelContentPart> contentParts;
  final List<PersistedChatAttachment> persistedAttachments;
  final VoidCallback? onConsumed;

  ModelMessage _asModelMessage(String resolved) => ModelMessage.user(
    resolved,
    parts: contentParts.isEmpty
        ? const []
        : [
            if (resolved.isNotEmpty) ModelContentPart.text(resolved),
            ...contentParts,
          ],
  );
}

/// 阶段二在飞实时用户消息队列。
class PendingUserQueue {
  final List<PendingUserMessage> _items = <PendingUserMessage>[];
  final targets = InputTargetGuard();
  final _sources = <InputTarget?, List<PendingUserMessage>>{};
  final _seen = <String>{};
  final _duplicate = <String>{};

  /// 每批先分来源，再替换同一目标的上一批。新消息未被消费时不影响在途调用。
  /// 同一目标明确改发纯文字时，空批次同样覆盖旧附件。
  void admit(List<PendingUserMessage> messages) {
    targets.admit(messages.map((m) => m.inputRef));
    final batch = <InputTarget?, List<PendingUserMessage>>{};
    for (final message in messages) {
      final ref = message.inputRef;
      if (ref != null && !_seen.add(ref.messageId)) {
        _duplicate.add(ref.messageId);
      }
      (batch[ref?.exactTarget] ??= []).add(message);
    }
    _sources.addAll(batch);
  }

  /// 历史摘要不是本次发送许可。任何一件缺失都不能缩成无附件或部分附件。
  List<PendingWorkspaceFile>? _files(
    List<PendingUserMessage> messages,
    String sessionId,
  ) {
    final files = <PendingWorkspaceFile>[];
    for (final message in messages) {
      final ref = message.inputRef;
      if (ref == null ||
          ref.scope != sessionId ||
          _duplicate.contains(ref.messageId) ||
          ref.targetRefs.length > 1 ||
          ref.materialVersions.length != message.persistedAttachments.length ||
          ref.materialVersions.any((v) => v.trim().isEmpty)) {
        return null;
      }
      for (final item in message.persistedAttachments) {
        final file = item.submittedWorkspaceFile;
        if (file == null) return null;
        files.add(file);
      }
    }
    return List.unmodifiable(files);
  }

  /// 没有明确绑定的旧入口只看一条独立输入。已引用的材料等到具体工具调用时再选。
  List<PendingWorkspaceFile> unboundFiles(String sessionId) {
    final batch = _sources[null];
    if (_sources.length != 1 || batch == null || batch.length != 1) {
      return const [];
    }
    return _files(batch, sessionId) ?? const [];
  }

  Future<ToolResult> _invoke(
    String name,
    Map<String, Object?> args,
    Future<ToolResult> Function() invoke,
  ) {
    if (targets.blocks(name, args)) {
      return Future.value(const ToolResult.fail('ambiguous_input_target'));
    }
    final rework =
        name == AssignmentToolNames.review &&
        (args['decision'] == 'rework' || args['decision'] == 'reject');
    if (!rework &&
        name != AssignmentToolNames.create &&
        name != AssignmentToolNames.sendRequest) {
      return invoke();
    }
    if (!_sources.values
        .expand((batch) => batch)
        .any(
          (m) =>
              m.persistedAttachments.isNotEmpty ||
              (m.inputRef?.materialVersions.isNotEmpty ?? false),
        )) {
      return invoke();
    }
    final target = InputTargetGuard.fileTarget(name, args);
    final unbound = _sources[null];
    final singleUnbound = _sources.length == 1 && unbound?.length == 1;
    final source = singleUnbound
        ? unbound
        : (target == null ? null : _sources[target]);
    final sessionId = currentSubmittedWorkspaceFiles?.sessionId;
    if (source != null && sessionId != null) {
      final files = _files(source, sessionId);
      if (files != null) {
        return runWithInputFiles((sessionId: sessionId, files: files), invoke);
      }
    }
    return Future.value(
      const ToolResult.softFail('ambiguous_input_materials', {
        'message': '无法确认这项工作的原始附件，未发送指令。请核对目标和附件，不要改发纯文字。',
        'retryable': false,
      }),
    );
  }

  /// 主请求与工具间隙使用同一个引用读取入口。只在真正注入时读取。
  Future<String> Function(PendingUserMessage)? resolveText;

  bool get isEmpty => _items.isEmpty;
  bool get isNotEmpty => _items.isNotEmpty;
  int get length => _items.length;

  void add(PendingUserMessage message) {
    _items.add(message);
  }

  List<PendingUserMessage> drainAll() {
    if (_items.isEmpty) return const <PendingUserMessage>[];
    final List<PendingUserMessage> drained = List<PendingUserMessage>.of(
      _items,
    );
    _items.clear();
    return drained;
  }
}
