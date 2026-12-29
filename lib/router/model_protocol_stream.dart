part of 'model_client.dart';

Never _badProtocolResponse() => throw const ModelException(
  ModelErrorCode.badResponse,
  detail: 'invalid-protocol-response',
);

/// 共用 Chat 的正文缓冲、工具排序、用量合并、半截回复与流程回调。
/// Responses 和 Messages 必须各自收到终止事件，不能靠其他协议的 `[DONE]` 收尾。
abstract class _ProtocolStream extends _SseAccumulator {
  String? _event;
  final continuation = <Map<String, Object?>>[];

  @override
  bool get sawDoneOrFinish => _done;

  void readJson(Map data);
  bool event(String type, Map data);

  @override
  _FeedSignal feed(String line) {
    if (line.isEmpty) _event = null;
    if (line.startsWith('event:')) _event = line.substring(6).trim();
    if (!line.startsWith('data:')) return _FeedSignal.empty;
    final payload = line.substring(5).trim();
    if (payload.isEmpty || payload == '[DONE]') return _FeedSignal.empty;
    final data = jsonDecode(payload);
    if (data is! Map) _badProtocolResponse();
    final type = data['type'] ?? _event;
    if (type == 'error' || data['error'] != null) {
      return _FeedSignal(inlineError: data['error'] ?? data);
    }
    if (type is! String) _badProtocolResponse();
    chunkCount++;
    final length = _content.length;
    final changed = event(type, data);
    return _FeedSignal(
      hasDelta: changed,
      deltaText: length < _content.length ? _content.toString() : null,
    );
  }

  void mergeUsage(Object? raw, {bool anthropic = false}) {
    if (raw is! Map) return;
    final input = ModelUsage.parseTokenCount(raw['input_tokens']);
    // Messages 分开报告普通输入、写入缓存、读缓存。Responses 输入已含缓存命中。
    final cache = anthropic
        ? (ModelUsage.parseTokenCount(raw['cache_read_input_tokens']) ?? 0) +
              (ModelUsage.parseTokenCount(raw['cache_creation_input_tokens']) ?? 0)
        : 0;
    final sample = ModelUsage.tryParse({
      if (input != null) 'prompt_tokens': input + cache,
      'completion_tokens': raw['output_tokens'],
      'prompt_tokens_details': raw['input_tokens_details'],
      'cache_read_input_tokens': raw['cache_read_input_tokens'],
    });
    if (sample != null) _usage = _usage.mergeLatest(sample);
  }

  void finish(String? reason) {
    if (reason == 'length') {
      _calls.clear();
    } else {
      final ids = <String>{};
      for (final call in _calls.values) {
        if (call.id.isEmpty || call.name.isEmpty || !ids.add(call.id)) {
          _badProtocolResponse();
        }
      }
      if ((reason == 'tool_calls' && _calls.isEmpty) ||
          (_calls.isEmpty && _content.isEmpty)) {
        _badProtocolResponse();
      }
    }
    _finishReason = _calls.isNotEmpty ? 'tool_calls' : reason ?? 'stop';
    _done = true;
  }
}

final class _ResponsesStream extends _ProtocolStream {
  // 同一个输出会先增量、再按项、再按整次响应各报一遍。快照覆盖，不累加。
  final _textItems = <int>{};
  final _reasoning = <int, Map<String, Object?>>{};
  final _incompleteCalls = <int, String>{};

  @override
  bool event(String type, Map data) {
    final index = data['output_index'] ?? 0;
    if (index is! int) _badProtocolResponse();
    final delta = data['delta'];
    switch (type) {
      case 'response.output_text.delta':
      case 'response.refusal.delta':
        if (delta is! String) _badProtocolResponse();
        _textItems.add(index);
        _content.write(delta);
        return delta.isNotEmpty;
      case 'response.output_text.done':
      case 'response.refusal.done':
        final text = data['text'] ?? data['refusal'];
        if (text is String && _textItems.add(index)) _content.write(text);
        return true;
      case 'response.reasoning_text.delta':
      case 'response.reasoning_summary_text.delta':
        if (delta is! String) return false;
        reasoningLength += delta.length;
        return true;
      case 'response.output_item.added':
      case 'response.output_item.done':
        final item = data['item'];
        if (item is! Map) _badProtocolResponse();
        _item(index, item, itemDone: type == 'response.output_item.done');
        return true;
      case 'response.function_call_arguments.delta':
        if (delta is! String) _badProtocolResponse();
        _calls.putIfAbsent(index, _ToolCallBuilder.new).arguments.write(delta);
        return delta.isNotEmpty;
      case 'response.function_call_arguments.done':
        final args = data['arguments'];
        if (args is! String) _badProtocolResponse();
        _calls.putIfAbsent(index, _ToolCallBuilder.new).arguments
          ..clear()
          ..write(args);
        return true;
      case 'response.failed':
      case 'response.cancelled':
      case 'response.incomplete':
      case 'response.completed':
        final response = data['response'];
        _complete(
          response is Map ? response : data,
          type.substring('response.'.length),
        );
        return true;
      default:
        return false;
    }
  }

  void _item(int index, Map item, {bool itemDone = false}) {
    switch (item['type']) {
      case 'function_call':
        // 参数结束不能解除进行中状态。单项结束帧可省略状态，但不能覆盖明确的失败或截断。
        final status = item['status'];
        if (status == 'in_progress' ||
            status == 'incomplete' ||
            status == 'failed') {
          _incompleteCalls[index] = status;
        } else if (status == 'completed' ||
            (itemDone &&
                status == null &&
                _incompleteCalls[index] == 'in_progress')) {
          _incompleteCalls.remove(index);
        }
        final call = _calls.putIfAbsent(index, _ToolCallBuilder.new);
        // item.id 是输出项编号。只有 call_id 能和 function_call_output 配对。
        final id = item['call_id'];
        final name = item['name'];
        if (id is String && id.isNotEmpty) {
          if (call.id.isNotEmpty && call.id != id) _badProtocolResponse();
          call.id = id;
        }
        if (name is String && name.isNotEmpty) {
          if (call.name.isNotEmpty && call.name != name) _badProtocolResponse();
          call.name = name;
        }
        final args = item['arguments'];
        if (args is String && args.isNotEmpty) {
          call.arguments
            ..clear()
            ..write(args);
        }
      case 'message':
        final parts = item['content'];
        if (parts is! List || parts.isEmpty || _textItems.contains(index)) {
          return;
        }
        for (final part in parts.whereType<Map>()) {
          final text = part['text'] ?? part['refusal'];
          if (text is String && text.isNotEmpty) {
            _textItems.add(index);
            _content.write(text);
          }
        }
      case 'reasoning':
        final encrypted = item['encrypted_content'];
        if (encrypted is String && encrypted.isNotEmpty) {
          _reasoning[index] = {
            'type': 'reasoning',
            'encrypted_content': encrypted,
            'summary': item['summary'] ?? const [],
          };
        }
    }
  }

  @override
  void readJson(Map data) => _complete(data, 'completed');

  void _complete(Map data, String eventStatus) {
    final status = eventStatus == 'completed'
        ? data['status'] ?? eventStatus
        : eventStatus;
    if (data['error'] != null || status == 'failed') {
      HttpRouterModelClient._throwInlineError(data['error']);
    }
    if (status == 'cancelled') {
      throw const ModelException(ModelErrorCode.cancelled, detail: 'cancelled');
    }
    if (status == 'incomplete') {
      final details = data['incomplete_details'];
      if (details is! Map || details['reason'] != 'max_output_tokens') {
        _badProtocolResponse();
      }
    } else if (status != 'completed') {
      _badProtocolResponse();
    }
    mergeUsage(data['usage']);
    final output = data['output'];
    if (output is List && output.isNotEmpty) {
      // 最终快照中可能还有从未产生 delta 的项。按输出数组的真实顺序重建。
      _content.clear();
      _textItems.clear();
      _calls.clear();
      _incompleteCalls.clear();
      _reasoning.clear();
      for (int i = 0; i < output.length; i++) {
        final item = output[i];
        if (item is! Map) _badProtocolResponse();
        _item(i, item);
      }
    }
    if (status == 'completed' && _incompleteCalls.isNotEmpty) {
      _badProtocolResponse();
    }
    continuation.addAll(_reasoning.values);
    finish(status == 'incomplete' ? 'length' : 'stop');
  }
}

final class _MessagesStream extends _ProtocolStream {
  String? _stop;
  final _openToolBlocks = <int>{};
  final _thinking = <int, StringBuffer>{};
  final _signatures = <int, StringBuffer>{};

  @override
  bool event(String type, Map data) {
    final index = data['index'] ?? 0;
    if (index is! int) _badProtocolResponse();
    final delta = data['delta'];
    switch (type) {
      case 'message_start':
        final message = data['message'];
        if (message is! Map) _badProtocolResponse();
        mergeUsage(message['usage'], anthropic: true);
        return message['usage'] != null;
      case 'content_block_start':
        final block = data['content_block'];
        if (block is! Map) _badProtocolResponse();
        _block(index, block);
        return true;
      case 'content_block_delta':
        if (delta is! Map) _badProtocolResponse();
        switch (delta['type']) {
          case 'text_delta':
            final text = delta['text'];
            if (text is! String) _badProtocolResponse();
            _content.write(text);
            return text.isNotEmpty;
          case 'thinking_delta':
            final thought = delta['thinking'];
            if (thought is! String) _badProtocolResponse();
            _thinking.putIfAbsent(index, StringBuffer.new).write(thought);
            reasoningLength += thought.length;
            return thought.isNotEmpty;
          case 'signature_delta':
            final signature = delta['signature'];
            if (signature is! String) _badProtocolResponse();
            _signatures.putIfAbsent(index, StringBuffer.new).write(signature);
            return true;
          case 'input_json_delta':
            final args = delta['partial_json'];
            final call = _calls[index];
            if (args is! String ||
                call == null ||
                !_openToolBlocks.contains(index)) {
              _badProtocolResponse();
            }
            call.arguments.write(args);
            return args.isNotEmpty;
          default:
            return false;
        }
      case 'content_block_stop':
        _closeBlock(index);
        return true;
      case 'message_delta':
        if (delta is Map && delta['stop_reason'] is String) {
          _stop = delta['stop_reason'] as String;
        }
        mergeUsage(data['usage'], anthropic: true);
        return _stop != null || data['usage'] != null;
      case 'message_stop':
        _complete();
        return true;
      default:
        return false;
    }
  }

  @override
  void readJson(Map data) {
    final blocks = data['content'];
    if (blocks is! List) _badProtocolResponse();
    for (int i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      if (block is! Map) _badProtocolResponse();
      _block(i, block);
      _closeBlock(i);
    }
    mergeUsage(data['usage'], anthropic: true);
    if (data['stop_reason'] is String) _stop = data['stop_reason'] as String;
    _complete();
  }

  void _block(int index, Map block) {
    switch (block['type']) {
      case 'text':
        final text = block['text'];
        if (text is! String) _badProtocolResponse();
        _content.write(text);
      case 'tool_use':
        final id = block['id'];
        final name = block['name'];
        final args = block['input'];
        if (_calls.containsKey(index) ||
            id is! String ||
            name is! String ||
            (args != null && args is! Map)) {
          _badProtocolResponse();
        }
        final call = _ToolCallBuilder()
          ..id = id
          ..name = name;
        // 流的首帧是空对象，真正参数随后按 partial_json 追加。
        if (args is Map && args.isNotEmpty) {
          call.arguments.write(jsonEncode(args));
        }
        _calls[index] = call;
        _openToolBlocks.add(index);
      case 'thinking':
        _thinking[index] = StringBuffer(block['thinking'] ?? '');
        if (block['signature'] is String) {
          _signatures[index] = StringBuffer(block['signature']);
        }
      case 'redacted_thinking':
        if (block['data'] is String) {
          continuation.add({
            'type': 'redacted_thinking',
            'data': block['data'],
          });
        }
    }
  }

  void _closeBlock(int index) {
    _openToolBlocks.remove(index);
    final thought = _thinking.remove(index);
    final signature = _signatures.remove(index);
    if (thought != null && signature != null && signature.isNotEmpty) {
      continuation.add({
        'type': 'thinking',
        'thinking': thought.toString(),
        'signature': signature.toString(),
      });
    }
  }

  void _complete() {
    if (_stop == 'model_context_window_exceeded') {
      throw const ModelException(
        ModelErrorCode.badResponse,
        detail: 'context-overflow',
        isContextOverflow: true,
      );
    }
    // message_stop 只结束消息。执行工具还要求每个工具块已结束且明确因工具调用停止。
    if (_calls.isNotEmpty &&
        _stop != 'max_tokens' &&
        (_stop != 'tool_use' || _openToolBlocks.isNotEmpty)) {
      _badProtocolResponse();
    }
    finish(switch (_stop) {
      'max_tokens' => 'length',
      'tool_use' => 'tool_calls',
      'end_turn' || 'stop_sequence' || null => 'stop',
      _ => _stop,
    });
  }
}
