part of 'model_client.dart';

/// 续轮只按原工具调用取回上游要求原样回传的块，不将它们混入可见正文。
final class _ToolContinuation {
  const _ToolContinuation(this.model, this.blocks);
  final String model;
  final List<Map<String, Object?>> blocks;
}

extension _ProtocolRequest on HttpRouterModelClient {
  Map<String, Object?> _body(
    ModelRequest request,
    List<ModelMessage> messages,
  ) {
    final model = request.modelId ?? modelId;
    final selected = HttpRouterModelClient._nonEmpty(
      request.reasoningEffort ?? defaultReasoningEffort,
    );
    final effort =
        selected != null && (supportedEfforts?.contains(selected) ?? true)
        ? selected
        : null;
    final limit = request.maxTokens ?? defaultMaxOutputTokens;
    final body = <String, Object?>{
      'model': model,
      'stream': true,
      'temperature': ?request.temperature,
    };
    if (protocol == DshProviderApi.openaiCompletions) {
      return {
        ...body,
        'messages': [for (final message in messages) message.toJson()],
        'stream_options': {'include_usage': true},
        if (request.tools.isNotEmpty) 'tools': request.tools,
        'max_tokens': ?limit,
        'reasoning_effort': ?effort,
      };
    }

    final anthropic = protocol == DshProviderApi.anthropicMessages;
    final system = <String>[];
    final input = <Map<String, Object?>>[];
    List<Map<String, Object?>>? results;
    for (final message in messages) {
      if (message.role == 'system' && (anthropic || input.isEmpty)) {
        if (message.content.isNotEmpty) system.add(message.content);
        continue;
      }
      if (message.role == 'tool') {
        final id = message.toolCallId;
        if (id == null || id.isEmpty) _invalidProtocolInput();
        if (anthropic) {
          // 一轮并行调用的所有结果必须排在同一条 user 消息的开头。
          if (results == null) {
            results = [];
            input.add({'role': 'user', 'content': results});
          }
          results.add({
            'type': 'tool_result',
            'tool_use_id': id,
            'content': _contentOf(message),
          });
        } else {
          input.add({
            'type': 'function_call_output',
            'call_id': id,
            'output': _contentOf(message),
          });
        }
        continue;
      }
      results = null;
      if (!message.hasToolCalls) {
        input.add({'role': message.role, 'content': _contentOf(message)});
        continue;
      }
      final state = _continuations[message.toolCalls.first];
      final prefix = state != null && state.model == model
          ? state.blocks
          : const <Map<String, Object?>>[];
      if (anthropic) {
        input.add({
          'role': 'assistant',
          'content': [
            ...prefix,
            if (message.content.isNotEmpty)
              {'type': 'text', 'text': message.content},
            for (final call in message.toolCalls)
              {
                'type': 'tool_use',
                'id': call.id,
                'name': call.name,
                'input': _toolInput(call.argumentsJson),
              },
          ],
        });
      } else {
        input.addAll(prefix);
        if (message.content.isNotEmpty) {
          input.add({'role': 'assistant', 'content': message.content});
        }
        for (final call in message.toolCalls) {
          input.add({
            'type': 'function_call',
            'call_id': call.id,
            'name': call.name,
            'arguments': call.argumentsJson,
          });
        }
      }
    }
    if (system.isNotEmpty) {
      body[anthropic ? 'system' : 'instructions'] = system.join('\n\n');
    }
    if (request.tools.isNotEmpty) {
      body['tools'] = [for (final tool in request.tools) _functionSpec(tool)];
    }
    if (anthropic) {
      return {
        ...body,
        'messages': input,
        // Messages 必须给上限。目录未声明时沿用现有供应商配置的默认值。
        'max_tokens': limit ?? DshProviderProfile.defaultMaxTokensFallback,
        if (effort == 'off' || effort == 'none')
          'thinking': {'type': 'disabled'}
        else if (const {
          'low',
          'medium',
          'high',
          'xhigh',
          'max',
        }.contains(effort))
          'output_config': {'effort': effort},
      };
    }
    return {
      ...body,
      'input': input,
      'store': false,
      if (request.tools.isNotEmpty) 'include': ['reasoning.encrypted_content'],
      'max_output_tokens': ?limit,
      if (effort != null)
        'reasoning': {'effort': effort == 'off' ? 'none' : effort},
    };
  }

  Map<String, Object?> _functionSpec(Map<String, Object?> tool) {
    final fn = tool['function'];
    if (tool['type'] != 'function' || fn is! Map || fn['name'] is! String) {
      _invalidProtocolInput();
    }
    final anthropic = protocol == DshProviderApi.anthropicMessages;
    final schema =
        fn['parameters'] ?? const {'type': 'object', 'properties': {}};
    return {
      if (!anthropic) 'type': 'function',
      'name': fn['name'],
      'description': ?fn['description'],
      if (anthropic) 'input_schema': schema else 'parameters': schema,
      // Responses 默认可能把所有可选参数变成必填，保持原工具的 JSON Schema 语义。
      if (!anthropic) 'strict': fn['strict'] ?? false,
    };
  }

  Object _contentOf(ModelMessage message) {
    if (message.parts.isEmpty) return message.content;
    final anthropic = protocol == DshProviderApi.anthropicMessages;
    return [
      for (final part in message.parts)
        if (part.type == 'text')
          {'type': anthropic ? 'text' : 'input_text', 'text': part.text}
        else if (anthropic)
          {'type': 'image', 'source': _imageSource(part.imageUrl!)}
        else
          {'type': 'input_image', 'image_url': part.imageUrl},
    ];
  }
}

Map<String, Object?> _imageSource(String url) {
  if (!url.startsWith('data:')) return {'type': 'url', 'url': url};
  final header = RegExp(r'^data:(image/[^;,]+);base64,').firstMatch(url);
  if (header == null || header.end == url.length) _invalidProtocolInput();
  return {
    'type': 'base64',
    'media_type': header.group(1),
    'data': url.substring(header.end),
  };
}

Map<String, Object?> _toolInput(String arguments) {
  try {
    final value = jsonDecode(arguments);
    if (value is Map<String, Object?>) return value;
  } on FormatException {
    // 原始参数可能包含用户内容，不将解析异常或请求体带给调用方。
  }
  _invalidProtocolInput();
}

Never _invalidProtocolInput() => throw const ModelException(
  ModelErrorCode.badResponse,
  detail: 'invalid-protocol-input',
);
