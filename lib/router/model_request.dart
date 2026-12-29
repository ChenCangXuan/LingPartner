/// 模型调用双方共享的数据和调用约定，不引入 HTTP、账户设置或运行时。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show VoidCallback;

/// 模型请求的一次工具调用。
class ModelToolCall {
  const ModelToolCall({
    required this.id,
    required this.name,
    required this.argumentsJson,
  });

  final String id;
  final String name;

  /// 原始 JSON 文本（**不预先解析**：解析失败要作为工具错误回给模型，让它自己改）。
  final String argumentsJson;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'type': 'function',
    'function': <String, Object?>{'name': name, 'arguments': argumentsJson},
  };

  static ModelToolCall? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['id'];
    final Object? fn = json['function'];
    if (id is! String || fn is! Map) return null;
    final Object? name = fn['name'];
    if (name is! String || name.isEmpty) return null;
    final Object? args = fn['arguments'];
    return ModelToolCall(
      id: id,
      name: name,
      argumentsJson: args is String
          ? args
          : jsonEncode(args ?? const <String, Object?>{}),
    );
  }
}

/// 一次模型请求。
class ModelRequest {
  const ModelRequest({
    required this.messages,
    this.messagesForDispatch,
    this.beforeDispatch,
    this.tools = const <Map<String, Object?>>[],
    this.temperature,
    this.maxTokens,
    this.modelId,
    this.reasoningEffort,
    this.cancellation,
    this.onAttempt,
    this.onRetry,
    this.onPhaseChange,
    this.onTextDelta,
  });

  final List<ModelMessage> messages;

  /// A local permission projection for actual transmission. It returns the
  /// same list object when its scope has not changed; never waits or reads disk.
  final List<ModelMessage> Function()? messagesForDispatch;

  /// 每次实际发送（含退避后的重试）前异步核对授权。抛错即取消本次请求。
  /// 转交或包装请求时须连同 [messagesForDispatch] 一起保留。
  final Future<void> Function()? beforeDispatch;

  /// OpenAI function tool 形状的清单（由 `RouterToolRegistry.specs` 生成）。
  final List<Map<String, Object?>> tools;

  final double? temperature;

  /// 可选最大输出上限；为 null 时不人工写死 4096/2048 截断。
  final int? maxTokens;

  /// 覆盖配置里的默认模型 id。
  final String? modelId;

  /// 覆盖配置里的思考强度（`off`/`low`/`medium`/`high`/`xhigh`/`max`）。
  final String? reasoningEffort;

  /// 取消句柄（Phase 1 抢占立即中断 HTTP 请求与退避睡眠）。
  final ModelCancellation? cancellation;

  /// 每次真正发出网络请求时回调，`attempt` 从 1 起算。
  final void Function(int attempt)? onAttempt;

  /// 重试通知回调（attempt 从 1 起算）：用于状态行提示用户正在重连。
  final void Function(int attempt, Duration delay, String reason)? onRetry;

  /// 阶段变化回调（`connecting` / `thinking` / `streaming`）。
  final void Function(String phase)? onPhaseChange;

  /// 正文增量回调：每次**有新增正文**时回调一次，参数是到目前为止的
  /// **全量前缀**（不是增量片段）。
  ///
  /// 只用于「过程中的可视化」（原生轻量层的流式行），终态真源仍是
  /// [ModelResponse.content]；消费方必须允许重复覆盖与乱序丢弃。
  final void Function(String text)? onTextDelta;
}

/// 多模态消息内容块（`text` / `image_url`）。
class ModelContentPart {
  const ModelContentPart._({required this.type, this.text, this.imageUrl});

  const ModelContentPart.text(String text) : this._(type: 'text', text: text);

  const ModelContentPart.imageUrl(String url)
    : this._(type: 'image_url', imageUrl: url);

  factory ModelContentPart.imageBytes(
    List<int> bytes, {
    String mimeType = 'image/jpeg',
  }) {
    final String b64 = base64Encode(bytes);
    return ModelContentPart.imageUrl('data:$mimeType;base64,$b64');
  }

  final String type;
  final String? text;
  final String? imageUrl;

  Map<String, Object?> toJson() => switch (type) {
    'image_url' => <String, Object?>{
      'type': 'image_url',
      'image_url': <String, Object?>{'url': imageUrl ?? ''},
    },
    _ => <String, Object?>{'type': 'text', 'text': text ?? ''},
  };
}

/// 一条对话消息（OpenAI 兼容形状，支持纯文本与多模态内容块）。
class ModelMessage {
  const ModelMessage({
    required this.role,
    required this.content,
    this.toolCalls = const <ModelToolCall>[],
    this.toolCallId,
    this.name,
    this.parts = const <ModelContentPart>[],
  });

  const ModelMessage.system(String content)
    : this(role: 'system', content: content);

  const ModelMessage.user(
    String content, {
    List<ModelContentPart> parts = const <ModelContentPart>[],
  }) : this(role: 'user', content: content, parts: parts);

  const ModelMessage.assistant(
    String content, {
    List<ModelToolCall> toolCalls = const <ModelToolCall>[],
  }) : this(role: 'assistant', content: content, toolCalls: toolCalls);

  /// 工具结果消息。
  ///
  /// [parts] 非空时 `toJson()['content']` 输出 multipart 数组——`screen_read` 的截图
  /// 靠这条路进模型，而不是塞在文本里。
  const ModelMessage.tool(
    String toolCallId,
    String content, {
    List<ModelContentPart> parts = const <ModelContentPart>[],
  }) : this(
         role: 'tool',
         content: content,
         toolCallId: toolCallId,
         parts: parts,
       );

  /// `system` / `user` / `assistant` / `tool`。
  final String role;
  final String content;

  /// 多模态内容块；非空时在 `toJson()['content']` 输出 OpenAI multipart 数组。
  final List<ModelContentPart> parts;

  /// assistant 消息里的工具调用（其余角色为空）。
  final List<ModelToolCall> toolCalls;

  /// `role=tool` 时对应的调用 id。
  final String? toolCallId;

  /// 可选名字（`role=tool` 时为工具名）。
  final String? name;

  bool get hasToolCalls => toolCalls.isNotEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
    'role': role,
    'content': parts.isNotEmpty
        ? <Object?>[for (final ModelContentPart part in parts) part.toJson()]
        : content,
    if (toolCalls.isNotEmpty)
      'tool_calls': <Object?>[
        for (final ModelToolCall call in toolCalls) call.toJson(),
      ],
    if (toolCallId != null) 'tool_call_id': toolCallId,
    if (name != null) 'name': name,
  };
}

/// 单次请求的实时取消句柄：支持全双工 Phase 1 秒级打断与释放底层 socket。
class ModelCancellation {
  bool _cancelled = false;
  final List<VoidCallback> _listeners = <VoidCallback>[];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final List<VoidCallback> snapshot = List<VoidCallback>.of(_listeners);
    _listeners.clear();
    for (final VoidCallback cb in snapshot) {
      try {
        cb();
      } catch (_) {}
    }
  }

  void addListener(VoidCallback listener) {
    if (_cancelled) {
      try {
        listener();
      } catch (_) {}
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }
}

/// token 用量。**90% 归档与 ACP 压缩压力门唯一输入**（`04` §4.7.1）。
class ModelUsage {
  const ModelUsage({
    required this.promptTokens,
    required this.completionTokens,
    this.cachedPromptTokens = 0,
    this.isRealSample = true,
    this.promptTokensKnown = true,
    this.completionTokensKnown = true,
    this.cachedPromptTokensKnown = true,
    this.unreportedSamples = 0,
  });

  const ModelUsage.zero()
    : promptTokens = 0,
      completionTokens = 0,
      cachedPromptTokens = 0,
      isRealSample = false,
      promptTokensKnown = false,
      completionTokensKnown = false,
      cachedPromptTokensKnown = false,
      unreportedSamples = 0;

  final int promptTokens;
  final int completionTokens;

  /// 上游返回的真实前缀缓存命中 token 数。
  final int cachedPromptTokens;

  /// 是否来自真实模型响应的 `usage` 样本（`ModelUsage.zero()` 为 false，用于禁止幽灵压力触发）。
  final bool isRealSample;

  /// 各计数是否由响应明确给出。未报告的值保持 0，但不得当作已知零。
  final bool promptTokensKnown;
  final bool completionTokensKnown;
  final bool cachedPromptTokensKnown;

  /// 聚合口径中缺少完整用量读数的调用次数。
  final int unreportedSamples;

  bool get hasCompleteSample =>
      isRealSample &&
      promptTokensKnown &&
      completionTokensKnown &&
      cachedPromptTokensKnown &&
      unreportedSamples == 0;

  int get totalTokens => promptTokens + completionTokens;

  /// 同一响应的多次累计回执只取最新值；最新回执省略的字段保留此前已知值。
  ModelUsage mergeLatest(ModelUsage latest) {
    if (!isRealSample) return latest;
    if (!latest.isRealSample) return this;
    return ModelUsage(
      promptTokens: latest.promptTokensKnown
          ? latest.promptTokens
          : promptTokens,
      completionTokens: latest.completionTokensKnown
          ? latest.completionTokens
          : completionTokens,
      cachedPromptTokens: latest.cachedPromptTokensKnown
          ? latest.cachedPromptTokens
          : cachedPromptTokens,
      isRealSample: true,
      promptTokensKnown: latest.promptTokensKnown || promptTokensKnown,
      completionTokensKnown:
          latest.completionTokensKnown || completionTokensKnown,
      cachedPromptTokensKnown:
          latest.cachedPromptTokensKnown || cachedPromptTokensKnown,
      unreportedSamples: latest.unreportedSamples > unreportedSamples
          ? latest.unreportedSamples
          : unreportedSamples,
    );
  }

  static int? parseTokenCount(Object? value) {
    if (value is int) return value >= 0 ? value : null;
    if (value is num && value.isFinite && value >= 0) return value.round();
    return null;
  }

  static int? _cachedTokenCount(Map json) {
    final int? primary = parseTokenCount(json['prompt_cache_hit_tokens']);
    if (primary != null) return primary;
    final Object? details = json['prompt_tokens_details'];
    if (details is Map) {
      final int? cached = parseTokenCount(details['cached_tokens']);
      if (cached != null) return cached;
    }
    final int? anthropic = parseTokenCount(json['cache_read_input_tokens']);
    if (anthropic != null) return anthropic;
    return parseTokenCount(json['cached_prompt_tokens']);
  }

  static ModelUsage? tryParse(Object? json) {
    if (json is! Map) return null;
    final int? prompt = parseTokenCount(json['prompt_tokens']);
    final int? completion = parseTokenCount(json['completion_tokens']);
    final int? cached = _cachedTokenCount(json);
    if (prompt == null && completion == null && cached == null) return null;
    return ModelUsage(
      promptTokens: prompt ?? 0,
      completionTokens: completion ?? 0,
      cachedPromptTokens: cached ?? 0,
      isRealSample: true,
      promptTokensKnown: prompt != null,
      completionTokensKnown: completion != null,
      cachedPromptTokensKnown: cached != null,
    );
  }
}

/// 一次模型响应。
class ModelResponse {
  const ModelResponse({
    required this.content,
    this.toolCalls = const <ModelToolCall>[],
    this.usage = const ModelUsage.zero(),
    this.finishReason,
    this.interrupted = false,
  });

  final String content;
  final List<ModelToolCall> toolCalls;
  final ModelUsage usage;

  /// `stop` / `tool_calls` / `length` / `interrupted` / 供应商自定义值。
  final String? finishReason;

  /// 流式响应在已吐字后意外断开（已保留部分回复并附加提示）。
  final bool interrupted;

  bool get wantsTools => toolCalls.isNotEmpty;

  static ModelResponse? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? choices = json['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final Object? first = choices.first;
    if (first is! Map) return null;
    final Object? message = first['message'];
    if (message is! Map) return null;
    final Object? content = message['content'];
    final Object? rawCalls = message['tool_calls'];
    final List<ModelToolCall> calls = <ModelToolCall>[];
    if (rawCalls is List) {
      for (final Object? raw in rawCalls) {
        final ModelToolCall? call = ModelToolCall.tryParse(raw);
        if (call != null) calls.add(call);
      }
    }
    return ModelResponse(
      content: content is String ? content : '',
      toolCalls: calls,
      usage: ModelUsage.tryParse(json['usage']) ?? const ModelUsage.zero(),
      finishReason: first['finish_reason'] is String
          ? first['finish_reason'] as String
          : null,
    );
  }
}

/// 模型通道的稳定错误码（`02` §2.14 的 retryable 判定的输入）。
enum ModelErrorCode {
  /// 未配置端点或密钥。
  notConfigured,

  /// 连接失败 / DNS / 超时 / 未吐字前意外断流。
  unreachable,

  /// HTTP 401/403。
  unauthorized,

  /// HTTP 429。
  rateLimited,

  /// HTTP 5xx。
  serverError,

  /// 2xx 但响应体不符合预期，或 400/402/413 等非认证客户端错误。
  badResponse,

  /// 本地取消。
  cancelled,
}

class ModelException implements Exception {
  const ModelException(
    this.code, {
    this.statusCode,
    this.detail,
    this.retryAfter,
    this.isContextOverflow = false,
  });

  final ModelErrorCode code;
  final int? statusCode;

  /// **不得含密钥、不得含用户正文**（`09` 证据纪律）。只放稳定描述。
  final String? detail;

  /// 来自响应头 `Retry-After` 的等待建议（如有）。
  final Duration? retryAfter;

  /// 上下文窗口超限（触发自动折叠/裁剪后自愈重试一次）。
  final bool isContextOverflow;

  /// 是否值得重试（同一快照窗口重试）。
  bool get isRetryable =>
      code == ModelErrorCode.unreachable ||
      code == ModelErrorCode.rateLimited ||
      code == ModelErrorCode.serverError;

  @override
  String toString() =>
      'ModelException(${code.name}${statusCode == null ? '' : '/$statusCode'}'
      '${isContextOverflow ? ',overflow' : ''})';
}

/// 模型通道接口。测试注入假实现，生产注入 `HttpRouterModelClient`。
abstract class RouterModelClient {
  Future<ModelResponse> complete(ModelRequest request);
}
