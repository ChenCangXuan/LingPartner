part of 'desktop_execution_action_panel.dart';

List<({String id, String text, List<String> options})> _questionEntries(
  Map<String, Object?> params,
) {
  final entries = <({String id, String text, List<String> options})>[];
  final rawQuestions = params['questions'];
  if (rawQuestions is List) {
    for (var index = 0; index < rawQuestions.length; index++) {
      final row = rawQuestions[index];
      if (row is! Map) continue;
      final rawId = row['id'];
      final id = rawId is String && rawId.trim().isNotEmpty
          ? rawId.trim()
          : 'q${index + 1}';
      final rawQuestion = row['question'] ?? row['header'] ?? row['text'];
      final text = rawQuestion is String && rawQuestion.trim().isNotEmpty
          ? rawQuestion.trim()
          : '请补充说明';
      final options = <String>[];
      final rawOptions = row['options'];
      if (rawOptions is List) {
        for (final option in rawOptions) {
          if (option is String && option.trim().isNotEmpty) {
            options.add(option.trim());
          } else if (option is Map) {
            final label = option['label'];
            if (label is String && label.trim().isNotEmpty) {
              options.add(label.trim());
            }
          }
        }
      }
      entries.add((id: id, text: text, options: options));
    }
  }
  if (entries.isNotEmpty) return entries;
  final fallback = params['message'] ?? params['prompt'] ?? params['question'];
  final text = fallback is String && fallback.trim().isNotEmpty
      ? fallback.trim()
      : '请补充说明';
  return <({String id, String text, List<String> options})>[
    (id: 'answer', text: text, options: const <String>[]),
  ];
}

String _approvalSummary(CodexServerRequest request) {
  final params = request.params;
  final method = request.method;
  if (method.contains('commandExecution')) {
    final command = params['command'];
    if (command is List) {
      final text = command
          .map((part) => part.toString())
          .join(' ')
          .trim();
      if (text.isNotEmpty) return '要执行命令：${_clip(text, 140)}';
    } else if (command is String && command.trim().isNotEmpty) {
      return '要执行命令：${_clip(command.trim(), 140)}';
    }
    return '请求执行一条命令。';
  }
  if (method.contains('fileChange')) {
    final paths = _filePaths(params['changes'] ?? params['paths']);
    if (paths.isNotEmpty) {
      return '要修改文件：${_clip(paths.join('、'), 140)}';
    }
    return '请求修改工作目录中的文件。';
  }
  if (method.contains('permissions')) return '请求额外的系统权限。';
  if (method.contains('elicitation')) {
    final message = params['message'] ?? params['prompt'];
    if (message is String && message.trim().isNotEmpty) {
      return '外部工具请求确认：${_clip(message.trim(), 140)}';
    }
    return '外部工具请求确认一项内容。';
  }
  final reason = params['reason'] ?? params['displayReason'];
  if (reason is String && reason.trim().isNotEmpty) {
    return '请求确认：${_clip(reason.trim(), 140)}';
  }
  return '请求允许这项操作。';
}

List<String> _filePaths(Object? raw) {
  final result = <String>[];
  if (raw is! List) return result;
  for (final item in raw) {
    if (item is String && item.trim().isNotEmpty) {
      result.add(item.trim());
      continue;
    }
    if (item is! Map) continue;
    final value = item['path'] ?? item['file'] ?? item['from'] ?? item['name'];
    if (value is String && value.trim().isNotEmpty) result.add(value.trim());
  }
  return result;
}

String _clip(String value, int max) =>
    value.length <= max ? value : '${value.substring(0, max)}…';

String _humanDshError(Object error) {
  if (error is DshExecutionException) {
    return switch (error.code) {
      'authorization-revoked' ||
      'unauthorized' => '当前没有写入权限，请重新核对来源后再试。',
      'session-out-of-scope' ||
      'source-unavailable' ||
      'authorization-expired' => '这条会话已不在已核实的范围内，请重新核对。',
      'steer-unsupported' => '当前会话不支持定向插话。',
      'turn-not-running' => '这条会话现在没有正在进行的工作。',
      'invalid-prompt' => '内容为空或过长，请调整后再发送。',
      'queue-unavailable' => '暂时读不到待发送的内容。',
      'confirmation-required' => '需要先确认作用范围。',
      'capability-denied' || 'read-only' => '当前没有开启写入授权。',
      'service-unavailable' ||
      'closed' ||
      'transport' ||
      'unexpected' => '暂时无法连到这条会话，请稍后重试。',
      'cancel-rejected' ||
      'cancel-receipt-missing' => '没有收到停止请求被接受的确认，请稍后重新核对。',
      'invalid-queue-item' => '这条排队内容已经不存在，请刷新队列。',
      _ => '操作没有成功，请核对当前状态后重试。',
    };
  }
  return '操作没有成功，请核对当前状态后重试。';
}

String _humanCodexError(Object error) {
  if (error is CodexAppServerFailure) {
    if (error.code == 'steer-turn-changed' || error.code == 'steer-rejected') {
      return '当前回合已经切换，请重新核对后再补充；这条内容没有改为排队。';
    }
    if (error.indeterminate) {
      return '暂时无法确认是否已送达，请刷新后核对，不要重复发送。';
    }
    return switch (error.code) {
      'not-ready' ||
      'closed' ||
      'disconnected' ||
      'transport' ||
      'write-failed' ||
      'request-timeout' ||
      'rpc-error' => '暂时无法连接到执行来源，请刷新后重试。',
      'unauthorized-thread' ||
      'thread-mismatch' => '这条会话已经不在当前可核实的范围内，请重新核对。',
      'request-not-pending' => '这项请求已经处理或失效，请刷新。',
      'request-not-approval' => '这项请求不是可审批的操作。',
      'request-not-question' => '这项请求不是需要回答的问题。',
      'invalid-answer' => '请填写回答后再提交。',
      'empty-prompt' => '请输入内容。',
      'turn-required' ||
      'expected-turn-required' => '当前没有可以停止或补充的进行中回合。',
      'action-conflict' ||
      'action-pending' ||
      'invalid-action' => '上一次操作还在核对中，请稍后刷新。',
      _ => '操作没有成功，请稍后重试。',
    };
  }
  return '操作没有成功，请稍后重试。';
}
