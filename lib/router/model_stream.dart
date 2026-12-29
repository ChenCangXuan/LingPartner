part of 'model_client.dart';

class _FeedSignal {
  const _FeedSignal({this.hasDelta = false, this.inlineError, this.deltaText});

  static const _FeedSignal empty = _FeedSignal();
  final bool hasDelta;
  final Object? inlineError;

  /// 到目前为止的**可见正文全量前缀**；本轮没有新增正文时为 null。
  ///
  /// 只服务「过程中的可视化」：终态真源仍是 [ModelResponse.content]。
  final String? deltaText;
}

/// SSE 增量归并器（把流式分片拼回一条 [ModelResponse]）。
class _SseAccumulator {
  final StringBuffer _content = StringBuffer();
  final Map<int, _ToolCallBuilder> _calls = <int, _ToolCallBuilder>{};

  /// 推理正文的累计长度（只记长度，不存正文）。
  int reasoningLength = 0;

  /// 收到的数据行数（诊断用）。
  int chunkCount = 0;

  String? _finishReason;
  ModelUsage _usage = const ModelUsage.zero();
  bool _done = false;

  bool get sawDoneOrFinish =>
      _done || (_finishReason != null && _finishReason!.isNotEmpty);

  bool get hasVisibleContent => _content.isNotEmpty;

  bool get hasVisibleOutput {
    if (_content.isNotEmpty) return true;
    for (final _ToolCallBuilder b in _calls.values) {
      if (b.name.isNotEmpty && b.id.isNotEmpty) return true;
    }
    return false;
  }

  _FeedSignal feed(String line) {
    final String trimmed = line.trim();
    if (trimmed.isEmpty) return _FeedSignal.empty;
    if (!trimmed.startsWith('data:')) return _FeedSignal.empty;
    final String payload = trimmed.substring(5).trim();
    if (payload.isEmpty) return _FeedSignal.empty;
    if (payload == '[DONE]') {
      _done = true;
      return const _FeedSignal(hasDelta: true);
    }
    Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException {
      return _FeedSignal.empty;
    }
    if (decoded is! Map) return _FeedSignal.empty;
    if (decoded['error'] != null) {
      return _FeedSignal(inlineError: decoded['error']);
    }
    chunkCount++;

    bool hasDelta = false;
    // 本轮是否新增了可见正文：只有新增时才把全量前缀回传（避免空回调）。
    bool contentGrew = false;
    final Object? usage = decoded['usage'];
    final ModelUsage? parsedUsage = ModelUsage.tryParse(usage);
    if (parsedUsage != null) {
      _usage = _usage.mergeLatest(parsedUsage);
      hasDelta = true;
    }

    final Object? choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) {
      // 这一支永远没走过正文累积（正文只在下面的 choices 循环里写），
      // 所以不带 `deltaText`：传 `contentGrew ? ... : null` 是恒为 null 的死代码。
      return _FeedSignal(hasDelta: hasDelta);
    }
    for (final Object? choice in choices) {
      if (choice is! Map) continue;
      final Object? finish = choice['finish_reason'];
      if (finish is String && finish.isNotEmpty) {
        _finishReason = finish;
        hasDelta = true;
      }
      final Object? delta = choice['delta'];
      if (delta is! Map) continue;

      final Object? content = delta['content'];
      if (content is String && content.isNotEmpty) {
        _content.write(content);
        contentGrew = true;
        hasDelta = true;
      }

      final Object? reasoning = delta['reasoning_content'];
      if (reasoning is String && reasoning.isNotEmpty) {
        reasoningLength += reasoning.length;
        hasDelta = true;
      }

      final Object? rawCalls = delta['tool_calls'];
      if (rawCalls is List && rawCalls.isNotEmpty) {
        for (final Object? raw in rawCalls) {
          _mergeCall(raw);
        }
        hasDelta = true;
      }
    }
    return _FeedSignal(
      hasDelta: hasDelta,
      deltaText: contentGrew ? _content.toString() : null,
    );
  }

  void _mergeCall(Object? raw) {
    if (raw is! Map) return;
    final Object? rawIndex = raw['index'];
    final int index = rawIndex is int ? rawIndex : 0;
    final _ToolCallBuilder builder = _calls.putIfAbsent(
      index,
      () => _ToolCallBuilder(),
    );
    final Object? id = raw['id'];
    if (id is String && id.isNotEmpty && builder.id.isEmpty) builder.id = id;
    final Object? fn = raw['function'];
    if (fn is Map) {
      final Object? name = fn['name'];
      if (name is String && name.isNotEmpty && builder.name.isEmpty) {
        builder.name = name;
      }
      final Object? args = fn['arguments'];
      if (args is String) builder.arguments.write(args);
    }
  }

  ModelResponse toResponse({bool forceInterrupted = false}) {
    final List<ModelToolCall> calls = <ModelToolCall>[];
    final List<int> indices = _calls.keys.toList()..sort();
    for (final int i in indices) {
      final _ToolCallBuilder b = _calls[i]!;
      if (b.name.isEmpty || b.id.isEmpty) continue;
      calls.add(
        ModelToolCall(
          id: b.id,
          name: b.name,
          argumentsJson: b.arguments.isEmpty ? '{}' : b.arguments.toString(),
        ),
      );
    }
    String content = _content.toString();
    if (forceInterrupted && content.trim().isNotEmpty) {
      content = '$content\n\n[连接意外中断，以上为已接收的部分回复]';
    }
    return ModelResponse(
      content: content,
      toolCalls: calls,
      usage: _usage,
      finishReason: forceInterrupted
          ? 'interrupted'
          : (_finishReason ?? (_done ? 'stop' : null)),
      interrupted: forceInterrupted,
    );
  }
}

class _ToolCallBuilder {
  String id = '';
  String name = '';
  final StringBuffer arguments = StringBuffer();
}

String? _headerValue(Map<String, String> headers, String name) {
  for (final MapEntry<String, String> e in headers.entries) {
    if (e.key.toLowerCase() == name) return e.value;
  }
  return null;
}
