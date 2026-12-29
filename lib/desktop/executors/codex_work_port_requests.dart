part of 'codex_work_port.dart';

/// 持有原始请求对象。窗口只拿到本次产生的标识，重连、撤销或同号换题
/// 后的点击不会引用到另一项请求。多题逐一暂存，全部答完才一次提交。
final class _Prompt {
  _Prompt(this._request);

  final CodexServerRequest _request;
  final _asks = <String, WorkToolAsk>{};
  final _answers = <String, List<String>>{};
  bool busy = false;

  Iterable<WorkToolAsk> get remaining => _asks.values;
  bool has(String id) => remaining.any((ask) => ask.id == id);

  static _Prompt? parse(
    CodexServerRequest request,
    String workspace,
    bool writable,
  ) {
    final prompt = _Prompt(request);
    switch (request.method) {
      case 'item/commandExecution/requestApproval':
      case 'item/fileChange/requestApproval':
        final ask = _permission(request, workspace, writable);
        if (ask == null) return null;
        prompt._asks[ask.id] = ask;
      case 'item/tool/requestUserInput':
        final questions = request.params['questions'];
        if (questions is! List || questions.isEmpty) return null;
        for (final value in questions) {
          final row = CodexProtocol.object(value);
          final key = _text(row?['id']);
          if (row == null || key == null || prompt._asks.containsKey(key)) {
            return null;
          }
          final ask = _question(row);
          if (ask == null) return null;
          prompt._asks[key] = ask;
        }
      default:
        return null;
    }
    return prompt;
  }

  static String? _text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : null;

  static WorkToolAsk? _permission(
    CodexServerRequest request,
    String workspace,
    bool writable,
  ) {
    final params = request.params;
    final choices = params['availableDecisions'];
    bool allowed(String choice) =>
        choices == null || choices is List && choices.contains(choice);
    bool inScope(Object? path) =>
        path == null ||
        path is String &&
            path.trim() == path &&
            normalizeWorkspaceRootPathForBinding(path) ==
                normalizeWorkspaceRootPathForBinding(workspace);

    final files = request.method == 'item/fileChange/requestApproval';
    final command = _text(params['command']);
    final reason = _text(params['reason']);
    final canAccept =
        allowed('accept') &&
        (files ? writable : command != null) &&
        params['networkApprovalContext'] == null &&
        params['additionalPermissions'] == null &&
        inScope(params['grantRoot']) &&
        inScope(params['cwd']);
    final options = <WorkToolOption>[
      if (canAccept) (id: 'accept', label: '仅允许这一次'),
      if (allowed('decline')) (id: 'decline', label: '拒绝'),
    ];
    if (options.isEmpty) return null;
    return WorkToolAsk(
      id: const Uuid().v4(),
      kind: WorkToolQuestion.permission,
      title: files ? '允许 Codex 修改工作区文件吗？' : '允许 Codex 运行这条命令吗？',
      description: [
        if (!canAccept) '当前授权或请求内容不支持在这里批准。',
        if (!files && command != null) command,
        ?reason,
      ].join('\n'),
      options: List.unmodifiable(options),
    );
  }

  static WorkToolAsk? _question(CodexObject row) {
    final title = _text(row['question']);
    final raw = row['options'];
    if (title == null ||
        row['isSecret'] == true ||
        raw != null && raw is! List) {
      return null;
    }
    final options = <WorkToolOption>[];
    final details = <String>[?_text(row['header'])];
    if (raw is List) {
      final labels = <String>{};
      for (final option in raw) {
        final value = CodexProtocol.object(option);
        final label = _text(value?['label']);
        if (label == null || !labels.add(label)) return null;
        options.add((id: 'option-${options.length}', label: label));
        final description = _text(value?['description']);
        if (description != null) details.add('$label　$description');
      }
    }
    return WorkToolAsk(
      id: const Uuid().v4(),
      kind: WorkToolQuestion.clarification,
      title: title,
      description: details.join('\n'),
      acceptsText: options.isEmpty || row['isOther'] == true,
      options: List.unmodifiable(options),
    );
  }

  Future<void> answer(
    CodexExecutionService service,
    String id,
    String? optionId,
    String? text,
  ) async {
    final entry = _asks.entries.singleWhere((e) => e.value.id == id);
    final ask = entry.value;
    final selected = ask.options.where((o) => o.id == optionId).firstOrNull;
    final typed = _text(text);
    if (optionId != null
        ? selected == null || typed != null
        : !ask.acceptsText || typed == null) {
      throw const WorkToolFailure('请选择一个有效选项，或按问题要求填写回答。');
    }
    busy = true;
    try {
      if (ask.kind == WorkToolQuestion.permission) {
        await service.answerApproval(
          _request,
          accept: selected!.id == 'accept',
        );
      } else {
        final answer = [selected?.label ?? typed!];
        if (_asks.length == 1) {
          await service.answerQuestion(
            _request,
            answers: {..._answers, entry.key: answer},
          );
        } else {
          _answers[entry.key] = answer;
        }
      }
      _asks.remove(entry.key);
    } finally {
      busy = false;
    }
  }
}
