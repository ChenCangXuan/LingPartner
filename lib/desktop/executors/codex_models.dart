part of 'codex_execution_service.dart';

String? _modelValue(Object? value) =>
    value is String &&
        value.isNotEmpty &&
        value.trim() == value &&
        value.length <= 256 &&
        !value.contains(RegExp(r'[\x00-\x1f\x7f]'))
    ? value
    : null;

extension CodexModelCatalog on CodexExecutionService {
  /// 每次从受管连接读取。工作区账号可用时一并区分，邮箱和展示名不作身份依据。
  Future<String?> readAccountBinding() async {
    if (_authorization == null) return null;
    await _checkWorkspace();
    final result = await _client.call('account/read', {'refreshToken': false});
    _requireReady();
    final account = CodexProtocol.object(result['account']);
    final userId = _modelValue(result['userId']);
    if (result['requiresOpenaiAuth'] != true ||
        account?['type'] != 'chatgpt' ||
        userId == null) {
      return null;
    }
    final routing = result['workspaceRouting'];
    final workspaceId = _modelValue(
      CodexProtocol.object(routing)?['chatgptAccountId'],
    );
    if (routing != null && workspaceId == null) return null;
    final identity = jsonEncode(['codex/chatgpt/v1', userId, workspaceId]);
    return sha256.convert(utf8.encode(identity)).toString();
  }

  /// 只读当前受管连接的可选项。展示名、默认值和升级建议都不能当作可用组合。
  Future<List<({String model, List<String> efforts})>> listModels() async {
    if (_authorization == null) {
      throw const CodexAppServerFailure('authorization-required');
    }
    final models = <String, Set<String>>{};
    final seen = <String>{};
    String? cursor;
    do {
      await _checkWorkspace();
      final page = await _client.call('model/list', {
        'limit': 100,
        'includeHidden': false,
        'cursor': ?cursor,
      });
      _requireReady();
      final rows = page['data'];
      if (rows is! List || rows.length > 100) {
        throw const CodexAppServerFailure('invalid-response');
      }
      for (final row in rows.whereType<CodexObject>()) {
        final model = _modelValue(row['model']);
        final options = row['supportedReasoningEfforts'];
        final inputs = row['inputModalities'];
        if (model == null ||
            (row.containsKey('hidden') && row['hidden'] != false) ||
            (inputs != null && (inputs is! List || !inputs.contains('text'))) ||
            options is! List) {
          continue;
        }
        for (final option in options.whereType<CodexObject>()) {
          final effort = _modelValue(option['reasoningEffort']);
          if (effort != null) (models[model] ??= <String>{}).add(effort);
        }
      }
      final next = page['nextCursor'];
      if (next == null) break;
      if (next is! String ||
          next.trim().isEmpty ||
          next.length > 4096 ||
          !seen.add(next) ||
          seen.length >= 32) {
        throw const CodexAppServerFailure('invalid-response');
      }
      cursor = next;
    } while (true);
    return [
      for (final entry in models.entries)
        (model: entry.key, efforts: List<String>.unmodifiable(entry.value)),
    ];
  }

  Future<void> _checkSelection(CodexWorkspaceAuthorization grant) async {
    final model = grant.model;
    final effort = grant.effort;
    if (model == null && effort == null) return;
    if (_modelValue(model) == null ||
        _modelValue(effort) == null ||
        !(await listModels()).any(
          (m) => m.model == model && m.efforts.contains(effort),
        )) {
      throw const CodexAppServerFailure('model-unavailable');
    }
  }

  ({String? model, String? effort})? confirmedSettings(String threadId) =>
      canControlThread(threadId) ? _settings[threadId] : null;
}
