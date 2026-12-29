/// 壳侧模型通道（契约 `02` §2.1.1、§2.1.2、`01` §1.5.4）。
///
/// 采用长首字等待 + 双阶段滑动空闲超时、按协议校验流式结束事件、
/// 分诊抖动退避重试、单次独占 HTTP 连接与可立即中止句柄（[ModelCancellation]）、
/// 上下文超限识别以及推理强度/多模态内容块透传。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show InternetAddress, IOException;
import 'dart:math' show Random;

import 'package:http/http.dart' as http;

import '../core/config/dsh_provider_profile.dart';
import '../core/config/router_settings.dart';
import '../core/config/upstream_model_discovery.dart';
import '../core/logging/app_logger.dart';
import 'model_cooldown_store.dart';
import 'model_failure_diagnostic.dart';
import 'model_request.dart';

export 'model_request.dart';

part 'model_protocol.dart';
part 'model_protocol_stream.dart';
part 'model_stream.dart';

/// 单次请求及其所有重试固定使用同一种协议。基址包含服务要求的版本段。
class HttpRouterModelClient implements RouterModelClient {
  HttpRouterModelClient({
    required this.baseUrl,
    required this.modelId,
    required this.apiKey,
    this.allowKeylessLoopback = false,
    this.protocol = DshProviderApi.openaiCompletions,
    this.supportedEfforts,
    int? configRevision,
    http.Client? client,
    http.Client Function()? clientFactory,
    this.timeout = const Duration(seconds: 300),
    this.streamFrameIdleTimeout = const Duration(seconds: 120),
    this.streamContentIdleTimeout = const Duration(seconds: 180),
    this.cooldowns,
    this.providerId = '',
    this.defaultReasoningEffort,
    this.defaultMaxOutputTokens,
    this.maxTransientRetries = 3,
    this.retryDelay,
    Random? random,
  }) : _tracksSelection = configRevision != null,
       _configRevision = configRevision ?? RouterSettings.changeRevision.value,
       _sharedClient = client,
       _clientFactory = clientFactory == null ? null : (() => clientFactory()),
       _random = random ?? Random();

  final Uri baseUrl;
  final String modelId;
  final int _configRevision;
  final bool _tracksSelection;
  final String apiKey;

  /// 只供已经登记为免密的本机连接启用。未读到凭据时不凭地址尝试发送。
  final bool allowKeylessLoopback;
  final DshProviderApi protocol;

  /// 传入目录声明的档位。空列表不发送档位，未传时兼容原有的手工设置。
  final List<String>? supportedEfforts;

  // 只有同一客户端、同一模型的原调用对象可在续轮带回协议所需的签名或密文。
  // 不进入通用消息、日志、历史序列化，也不按可能重复的调用 ID 跨会话查找。
  final _continuations = Expando<_ToolContinuation>();

  /// 首字节等待上限（长思考或队列排队窗，默认 300 秒）。
  final Duration timeout;

  /// SSE 流读阶段帧间空闲超时（任何 SSE 行均重置）。
  final Duration streamFrameIdleTimeout;

  /// SSE 流读阶段有效增量空闲超时（收到正文/推理/工具/用量时重置）。
  final Duration streamContentIdleTimeout;

  final http.Client? _sharedClient;
  final http.Client Function()? _clientFactory;
  final int maxTransientRetries;

  /// 退避基准延迟（测试传 `Duration.zero` 时跳过等待；null 时按 1s/4s/10s+jitter）。
  final Duration? retryDelay;

  final ModelCooldownStore? cooldowns;
  final String providerId;

  /// 配置层默认思考强度与默认输出上限。
  final String? defaultReasoningEffort;
  final int? defaultMaxOutputTokens;
  final Random _random;

  static const List<Duration> _defaultBackoffSchedule = <Duration>[
    Duration(seconds: 1),
    Duration(seconds: 4),
    Duration(seconds: 10),
  ];

  static const Duration _maxInlineRetryAfterWait = Duration(seconds: 30);

  Uri get endpoint {
    final suffix = switch (protocol) {
      DshProviderApi.openaiCompletions => '/chat/completions',
      DshProviderApi.openaiResponses => '/responses',
      DshProviderApi.anthropicMessages => '/messages',
    };
    final path = baseUrl.path.replaceFirst(RegExp(r'/+$'), '');
    return baseUrl.replace(path: path.endsWith(suffix) ? path : '$path$suffix');
  }

  bool get _isLoopback =>
      (baseUrl.scheme == 'http' || baseUrl.scheme == 'https') &&
      baseUrl.userInfo.isEmpty &&
      (baseUrl.host == 'localhost' ||
          InternetAddress.tryParse(baseUrl.host)?.isLoopback == true);

  @override
  Future<ModelResponse> complete(ModelRequest request) async {
    if (_configRevision != RouterSettings.changeRevision.value ||
        (apiKey.trim().isEmpty &&
            !(allowKeylessLoopback && apiKey.isEmpty && _isLoopback)) ||
        modelId.trim().isEmpty ||
        request.modelId?.trim().isEmpty == true) {
      _diagnose(const ModelException(ModelErrorCode.notConfigured));
      throw const ModelException(ModelErrorCode.notConfigured);
    }
    if (request.cancellation?.isCancelled == true) {
      throw const ModelException(ModelErrorCode.cancelled, detail: 'cancelled');
    }

    for (int attempt = 0; ; attempt++) {
      if (request.cancellation?.isCancelled == true) {
        throw const ModelException(
          ModelErrorCode.cancelled,
          detail: 'cancelled',
        );
      }
      try {
        final ModelResponse response = await _completeOnce(
          request,
          attempt: attempt + 1,
        );
        // 上游未给真实 usage 样本时只记稳定原因码与模型标识，禁止写正文/路径/凭据/原始异常。
        // 放在重试循环的成功返回路径上，保证一次 complete 最多记一次。
        if (!response.usage.isRealSample) {
          AppLogger.instance.w(
            'model-usage-estimated reason=no-usage-sample model=${request.modelId ?? modelId}',
            tag: LogTag.model,
          );
        }
        return response;
      } on ModelException catch (error) {
        if (!_shouldRetry(error) || attempt >= maxTransientRetries) {
          _diagnose(error);
          rethrow;
        }
        final Duration? explicitRetryAfter = error.retryAfter;
        if (explicitRetryAfter != null &&
            explicitRetryAfter > _maxInlineRetryAfterWait) {
          rethrow;
        }
        final Duration wait = _computeBackoff(attempt, explicitRetryAfter);
        AppLogger.instance.w(
          '模型请求重试 attempt=${attempt + 1} code=${error.code.name} '
          'status=${error.statusCode ?? -1} waitMs=${wait.inMilliseconds}',
          tag: LogTag.model,
        );
        request.onRetry?.call(
          attempt + 1,
          wait,
          error.detail ?? error.code.name,
        );
        if (wait > Duration.zero) {
          await _delayWithCancellation(wait, request.cancellation);
        }
      }
    }
  }

  /// 一次脱敏失败摘要（见 [ModelFailureDiagnostic]）。
  ///
  /// 只在最终失败时记一次；重试中间态已由既有 `模型请求重试` 行记录。
  void _diagnose(ModelException error) {
    ModelFailureDiagnostic.record(
      error: error,
      endpoint: baseUrl,
      modelId: modelId,
    );
  }

  bool _shouldRetry(ModelException error) {
    if (error.code == ModelErrorCode.cancelled ||
        error.code == ModelErrorCode.notConfigured ||
        error.code == ModelErrorCode.unauthorized) {
      return false;
    }
    if (error.isContextOverflow || error.code == ModelErrorCode.badResponse) {
      return false;
    }
    final int? status = error.statusCode;
    if (status == 400 || status == 402 || status == 403 || status == 404) {
      return false;
    }
    return error.code == ModelErrorCode.unreachable ||
        error.code == ModelErrorCode.serverError ||
        error.code == ModelErrorCode.rateLimited ||
        status == 408;
  }

  Duration _computeBackoff(int attempt, Duration? retryAfter) {
    final Duration? customDelay = retryDelay;
    if (customDelay == Duration.zero) return Duration.zero;
    Duration base;
    if (customDelay != null) {
      base = customDelay * (attempt + 1);
    } else {
      final int idx = attempt < _defaultBackoffSchedule.length
          ? attempt
          : _defaultBackoffSchedule.length - 1;
      base = _defaultBackoffSchedule[idx];
    }
    final double factor = 0.75 + (_random.nextDouble() * 0.5);
    final Duration jittered = Duration(
      milliseconds: (base.inMilliseconds * factor).round(),
    );
    if (retryAfter != null && retryAfter > jittered) {
      return retryAfter;
    }
    return jittered;
  }

  Future<void> _delayWithCancellation(
    Duration duration,
    ModelCancellation? cancellation,
  ) async {
    if (cancellation == null) {
      await Future<void>.delayed(duration);
      return;
    }
    if (cancellation.isCancelled) {
      throw const ModelException(ModelErrorCode.cancelled, detail: 'cancelled');
    }
    final Completer<void> completer = Completer<void>();
    late final Timer timer;
    void onCancel() {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.completeError(
          const ModelException(ModelErrorCode.cancelled, detail: 'cancelled'),
        );
      }
    }

    timer = Timer(duration, () {
      cancellation.removeListener(onCancel);
      if (!completer.isCompleted) completer.complete();
    });
    cancellation.addListener(onCancel);
    return completer.future;
  }

  Future<ModelResponse> _completeOnce(
    ModelRequest request, {
    required int attempt,
  }) async {
    final bool ownsClient = _sharedClient == null;
    final http.Client attemptClient =
        _sharedClient ?? (_clientFactory?.call() ?? http.Client());
    bool abortedByCaller = false;
    void abortAttemptClient() {
      abortedByCaller = true;
      if (ownsClient) {
        try {
          attemptClient.close();
        } catch (_) {}
      }
    }

    final ModelCancellation? cancellation = request.cancellation;
    cancellation?.addListener(abortAttemptClient);

    try {
      request.onPhaseChange?.call('connecting');
      final key = apiKey.trim();
      final anthropic = protocol == DshProviderApi.anthropicMessages;
      // 退避期间配对可能失效。先等本次授权，再同步投影消息、编码、核对配置并发出。
      // 复核失败（包括超时和可重试的网络错误）一律取消，不能被当作模型故障重发。
      final beforeDispatch = request.beforeDispatch;
      if (beforeDispatch != null) {
        try {
          await beforeDispatch().timeout(timeout);
        } catch (_) {
          throw const ModelException(
            ModelErrorCode.cancelled,
            detail: 'dispatch-denied',
          );
        }
        if (request.cancellation?.isCancelled == true) {
          throw const ModelException(ModelErrorCode.cancelled, detail: 'cancelled');
        }
      }
      // 权限变化可能原地移除消息或图片。每次发送都按当时允许的内容重新编码。
      final scoped = request.messagesForDispatch?.call() ?? request.messages;
      final body = _ProtocolRequest(this)._body(request, scoped);
      final http.Request httpRequest = http.Request('POST', endpoint)
        ..followRedirects =
            beforeDispatch == null &&
            key.isNotEmpty &&
            protocol == DshProviderApi.openaiCompletions
        ..headers.addAll(<String, String>{
          'Content-Type': 'application/json',
          'Accept': 'text/event-stream',
          'User-Agent': UpstreamModelDiscovery.defaultUserAgent,
          if (anthropic) 'anthropic-version': '2023-06-01',
          if (key.isNotEmpty)
            if (anthropic) 'x-api-key': key else 'Authorization': 'Bearer $key',
        })
        ..body = jsonEncode(body);

      final http.StreamedResponse streamed;
      try {
        streamed = await _sendWithCancellation(
          attemptClient,
          httpRequest,
          cancellation,
          attempt: attempt,
          onAttempt: request.onAttempt,
        );
        if (_tracksSelection) {
          RouterSettings.recordModelUse(
            _configRevision,
            body['model'] as String?,
            explicit: request.modelId != null,
          );
        }
      } on ModelException {
        rethrow;
      } on TimeoutException {
        if (abortedByCaller || cancellation?.isCancelled == true) {
          throw const ModelException(
            ModelErrorCode.cancelled,
            detail: 'cancelled',
          );
        }
        throw const ModelException(
          ModelErrorCode.unreachable,
          detail: 'first-byte-timeout',
        );
      } on http.ClientException {
        if (abortedByCaller || cancellation?.isCancelled == true) {
          throw const ModelException(
            ModelErrorCode.cancelled,
            detail: 'cancelled',
          );
        }
        throw const ModelException(
          ModelErrorCode.unreachable,
          detail: 'client',
        );
      } on IOException {
        if (abortedByCaller || cancellation?.isCancelled == true) {
          throw const ModelException(
            ModelErrorCode.cancelled,
            detail: 'cancelled',
          );
        }
        throw const ModelException(ModelErrorCode.unreachable, detail: 'io');
      }

      final int status = streamed.statusCode;
      if (status < 200 || status >= 300) {
        final String errSnippet = await _readLimitedErrorBody(
          streamed,
          cancellation,
        );
        if (status == 401 || status == 403) {
          throw ModelException(
            ModelErrorCode.unauthorized,
            statusCode: status,
            detail: 'http-$status',
          );
        }
        if (status == 408) {
          throw ModelException(
            ModelErrorCode.unreachable,
            statusCode: status,
            detail: 'http-408',
          );
        }
        if (status == 429) {
          final String? rawRetry = _headerValue(
            streamed.headers,
            'retry-after',
          );
          final Duration? retryAfter = _parseRetryAfterDuration(rawRetry);
          cooldowns?.observeRateLimit(
            providerId: providerId,
            modelId: request.modelId ?? modelId,
            retryAfter: parseRetryAfterHeader(
              rawRetry,
              clock: cooldowns?.clock,
            ),
          );
          throw ModelException(
            ModelErrorCode.rateLimited,
            statusCode: status,
            detail: 'http-429',
            retryAfter: retryAfter,
          );
        }
        if (status >= 500) {
          throw ModelException(
            ModelErrorCode.serverError,
            statusCode: status,
            detail: 'http-$status',
          );
        }
        final bool overflow =
            status == 413 || _looksLikeContextOverflow(errSnippet);
        throw ModelException(
          ModelErrorCode.badResponse,
          statusCode: status,
          detail: overflow ? 'context-overflow' : 'http-$status',
          isContextOverflow: overflow,
        );
      }

      // 兼容部分通道返回非 SSE 的纯 JSON 响应体。
      final String? contentType = _headerValue(
        streamed.headers,
        'content-type',
      );
      final acc = switch (protocol) {
        DshProviderApi.openaiCompletions => _SseAccumulator(),
        DshProviderApi.openaiResponses => _ResponsesStream(),
        DshProviderApi.anthropicMessages => _MessagesStream(),
      };
      final ModelResponse result;
      if (contentType != null &&
          contentType.toLowerCase().contains('application/json') &&
          !contentType.toLowerCase().contains('event-stream')) {
        result = await _readJsonResponse(streamed, cancellation, acc);
      } else {
        result = await _readSseResponse(
          streamed,
          acc: acc,
          cancellation: cancellation,
          onPhaseChange: request.onPhaseChange,
          onTextDelta: request.onTextDelta,
        );
      }
      if (result.wantsTools &&
          (result.interrupted ||
              const {
                'length',
                'content_filter',
                'max_tokens',
                'interrupted',
                'incomplete',
              }.contains(result.finishReason))) {
        throw const ModelException(
          ModelErrorCode.badResponse,
          detail: 'incomplete-tool-call',
        );
      }
      if (acc is _ProtocolStream &&
          result.wantsTools &&
          acc.continuation.isNotEmpty) {
        _continuations[result.toolCalls.first] = _ToolContinuation(
          request.modelId ?? modelId,
          acc.continuation,
        );
      }
      return result;
    } finally {
      cancellation?.removeListener(abortAttemptClient);
      if (ownsClient) {
        try {
          attemptClient.close();
        } catch (_) {}
      }
    }
  }

  Future<http.StreamedResponse> _sendWithCancellation(
    http.Client client,
    http.Request httpRequest,
    ModelCancellation? cancellation, {
    required int attempt,
    required void Function(int attempt)? onAttempt,
  }) {
    // Retry timers or a retained conversation can outlive the credentials.
    if (_configRevision != RouterSettings.changeRevision.value) {
      throw const ModelException(ModelErrorCode.notConfigured);
    }
    if (cancellation == null) {
      onAttempt?.call(attempt);
      return client.send(httpRequest).timeout(timeout);
    }
    if (cancellation.isCancelled) {
      return Future<http.StreamedResponse>.error(
        const ModelException(ModelErrorCode.cancelled, detail: 'cancelled'),
      );
    }
    onAttempt?.call(attempt);
    final Completer<http.StreamedResponse> completer =
        Completer<http.StreamedResponse>();
    void onCancel() {
      if (!completer.isCompleted) {
        completer.completeError(
          const ModelException(ModelErrorCode.cancelled, detail: 'cancelled'),
        );
      }
    }

    cancellation.addListener(onCancel);
    if (cancellation.isCancelled) return completer.future;
    client
        .send(httpRequest)
        .timeout(timeout)
        .then(
          (http.StreamedResponse res) {
            cancellation.removeListener(onCancel);
            if (!completer.isCompleted) completer.complete(res);
          },
          onError: (Object err, StackTrace st) {
            cancellation.removeListener(onCancel);
            if (!completer.isCompleted) completer.completeError(err, st);
          },
        );
    return completer.future;
  }

  Future<ModelResponse> _readJsonResponse(
    http.StreamedResponse streamed,
    ModelCancellation? cancellation,
    _SseAccumulator acc,
  ) async {
    final bytes = await _readBody(streamed, cancellation);
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const ModelException(
        ModelErrorCode.badResponse,
        detail: 'bad-json',
      );
    }
    if (decoded is Map && decoded['error'] != null) {
      _throwInlineError(decoded['error']);
    }
    if (acc is _ProtocolStream) {
      if (decoded is! Map) _badProtocolResponse();
      acc.readJson(decoded);
      return acc.toResponse();
    }
    final ModelResponse? parsed = ModelResponse.tryParse(decoded);
    if (parsed == null) {
      throw const ModelException(
        ModelErrorCode.badResponse,
        detail: 'empty-json-choices',
      );
    }
    return parsed;
  }

  Future<ModelResponse> _readSseResponse(
    http.StreamedResponse streamed, {
    required _SseAccumulator acc,
    required ModelCancellation? cancellation,
    required void Function(String phase)? onPhaseChange,
    void Function(String text)? onTextDelta,
  }) async {
    final Completer<void> done = Completer<void>();
    final Duration frameLimit = timeout < streamFrameIdleTimeout
        ? timeout
        : streamFrameIdleTimeout;
    final Duration contentLimit = timeout < streamContentIdleTimeout
        ? timeout
        : streamContentIdleTimeout;

    Timer? frameTimer;
    Timer? contentTimer;
    StreamSubscription<String>? sub;
    String lastPhase = '';

    void cleanup() {
      frameTimer?.cancel();
      contentTimer?.cancel();
      frameTimer = null;
      contentTimer = null;
    }

    void failWith(Object error) {
      cleanup();
      unawaited(sub?.cancel().catchError((_) {}) ?? Future<void>.value());
      if (!done.isCompleted) done.completeError(error);
    }

    void armFrameTimer() {
      frameTimer?.cancel();
      frameTimer = Timer(
        frameLimit,
        () => failWith(
          const ModelException(
            ModelErrorCode.unreachable,
            detail: 'stream-timeout',
          ),
        ),
      );
    }

    void armContentTimer() {
      contentTimer?.cancel();
      contentTimer = Timer(
        contentLimit,
        () => failWith(
          const ModelException(
            ModelErrorCode.unreachable,
            detail: 'stream-content-idle-timeout',
          ),
        ),
      );
    }

    void emitPhase(String next) {
      if (next == lastPhase) return;
      lastPhase = next;
      onPhaseChange?.call(next);
    }

    void onCancel() => failWith(
      const ModelException(ModelErrorCode.cancelled, detail: 'cancelled'),
    );

    if (cancellation?.isCancelled == true) {
      throw const ModelException(ModelErrorCode.cancelled, detail: 'cancelled');
    }
    cancellation?.addListener(onCancel);
    armFrameTimer();
    armContentTimer();

    try {
      sub = streamed.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (String line) {
              if (done.isCompleted) return;
              try {
                armFrameTimer();
                final signal = acc.feed(line);
                if (signal.inlineError != null) {
                  _throwInlineError(signal.inlineError);
                }
                final deltaText = signal.deltaText;
                if (deltaText != null) onTextDelta?.call(deltaText);
                if (done.isCompleted) return;
                if (signal.hasDelta) {
                  armContentTimer();
                  if (acc.hasVisibleContent) {
                    emitPhase('streaming');
                  } else if (acc.reasoningLength > 0) {
                    emitPhase('thinking');
                  }
                }
                // finish_reason 后仍可能有用量帧。真正的结束事件无需等待对端关闭连接。
                if (acc._done && !done.isCompleted) {
                  cleanup();
                  done.complete();
                  unawaited(sub?.cancel().catchError((_) {}));
                }
              } on ModelException catch (error) {
                // listen 的 onError 只接收流自身的异常，不接收 onData 抛出的异常。
                failWith(error);
              } on FormatException {
                failWith(
                  const ModelException(
                    ModelErrorCode.badResponse,
                    detail: 'bad-json',
                  ),
                );
              }
            },
            onError: (Object error, StackTrace _) {
              if (cancellation?.isCancelled == true) {
                failWith(
                  const ModelException(
                    ModelErrorCode.cancelled,
                    detail: 'cancelled',
                  ),
                );
                return;
              }
              if (error is ModelException) {
                failWith(error);
                return;
              }
              if (error is TimeoutException) {
                failWith(
                  const ModelException(
                    ModelErrorCode.unreachable,
                    detail: 'stream-timeout',
                  ),
                );
                return;
              }
              if (error is http.ClientException || error is IOException) {
                failWith(
                  const ModelException(
                    ModelErrorCode.unreachable,
                    detail: 'stream-io',
                  ),
                );
                return;
              }
              failWith(
                const ModelException(
                  ModelErrorCode.unreachable,
                  detail: 'stream-error',
                ),
              );
            },
            onDone: () {
              cleanup();
              if (!done.isCompleted) done.complete();
            },
            cancelOnError: true,
          );

      await done.future;
    } finally {
      cleanup();
      cancellation?.removeListener(onCancel);
    }

    if (cancellation?.isCancelled == true) {
      throw const ModelException(ModelErrorCode.cancelled, detail: 'cancelled');
    }

    // 断流时只保留已经展示的正文。未收到终止标记，不能把半条调用交给执行器。
    if (!acc.sawDoneOrFinish) {
      if (!acc.hasVisibleContent) {
        throw const ModelException(
          ModelErrorCode.unreachable,
          detail: 'premature-eof-pre-output',
        );
      }
      acc._calls.clear();
      final ModelResponse partial = acc.toResponse(forceInterrupted: true);
      AppLogger.instance.w(
        'SSE 响应缺少终止标记，已保留部分内容 chars=${partial.content.length} chunks=${acc.chunkCount}',
        tag: LogTag.model,
      );
      return partial;
    }

    final ModelResponse response = acc.toResponse();
    if (response.content.trim().isEmpty && response.toolCalls.isEmpty) {
      AppLogger.instance.w(
        '模型回了空正文 reasoningLen=${acc.reasoningLength} '
        'finish=${response.finishReason ?? 'null'} tools=0 chunks=${acc.chunkCount}',
        tag: LogTag.model,
      );
    }
    return response;
  }

  // 非流式响应和 HTTP 错误体也可能一直挂起。共享客户端由外部持有，只取消本次订阅。
  Future<List<int>> _readBody(
    http.StreamedResponse streamed,
    ModelCancellation? cancellation, {
    int? limit,
  }) async {
    final bytes = <int>[];
    final done = Completer<void>();
    void fail(ModelException error) {
      if (!done.isCompleted) done.completeError(error);
    }

    void cancel() => fail(
      const ModelException(ModelErrorCode.cancelled, detail: 'cancelled'),
    );
    final idle = limit == null ? timeout : const Duration(seconds: 3);
    final sub = streamed.stream
        .timeout(idle)
        .listen(
          (chunk) {
            if (done.isCompleted) return;
            bytes.addAll(
              limit == null ? chunk : chunk.take(limit - bytes.length),
            );
            if (limit != null && bytes.length >= limit) done.complete();
          },
          onDone: () {
            if (!done.isCompleted) done.complete();
          },
          onError: (Object error) => fail(
            ModelException(
              ModelErrorCode.unreachable,
              detail: error is TimeoutException
                  ? 'stream-timeout'
                  : 'stream-io',
            ),
          ),
          cancelOnError: true,
        );
    cancellation?.addListener(cancel);
    try {
      await done.future;
      if (cancellation?.isCancelled == true) {
        throw const ModelException(
          ModelErrorCode.cancelled,
          detail: 'cancelled',
        );
      }
      return bytes;
    } finally {
      cancellation?.removeListener(cancel);
      unawaited(sub.cancel().catchError((_) {}));
    }
  }

  Future<String> _readLimitedErrorBody(
    http.StreamedResponse streamed,
    ModelCancellation? cancellation,
  ) async {
    try {
      final bytes = await _readBody(streamed, cancellation, limit: 4096);
      return utf8.decode(bytes, allowMalformed: true);
    } on ModelException catch (error) {
      if (error.code == ModelErrorCode.cancelled) rethrow;
      return '';
    }
  }

  static Never _throwInlineError(Object? errorObj) {
    final String msg = errorObj is Map
        ? '${errorObj['type'] ?? ''} ${errorObj['code'] ?? ''} ${errorObj['message'] ?? ''}'
        : '$errorObj';
    if (_looksLikeContextOverflow(msg)) {
      throw const ModelException(
        ModelErrorCode.badResponse,
        detail: 'context-overflow',
        isContextOverflow: true,
      );
    }
    final lower = msg.toLowerCase();
    if (lower.contains('authentication_error') ||
        lower.contains('permission_error') ||
        lower.contains('invalid_api_key')) {
      throw const ModelException(
        ModelErrorCode.unauthorized,
        detail: 'sse-inline-error',
      );
    }
    if (lower.contains('rate_limit') ||
        lower.contains('rate limit') ||
        msg.contains('429')) {
      throw const ModelException(
        ModelErrorCode.rateLimited,
        statusCode: 429,
        detail: 'sse-rate-limited',
      );
    }
    if (lower.contains('invalid_request') ||
        lower.contains('not_found_error')) {
      throw const ModelException(
        ModelErrorCode.badResponse,
        detail: 'sse-inline-error',
      );
    }
    throw const ModelException(
      ModelErrorCode.serverError,
      detail: 'sse-inline-error',
    );
  }

  static bool _looksLikeContextOverflow(String text) {
    final String lower = text.toLowerCase();
    return lower.contains('context_length_exceeded') ||
        lower.contains('maximum context length') ||
        lower.contains('context window') ||
        lower.contains('too many tokens') ||
        lower.contains('prompt is too long') ||
        lower.contains('reduce the length') ||
        lower.contains('request entity too large');
  }

  static Duration? _parseRetryAfterDuration(String? raw) {
    if (raw == null) return null;
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final int? secs = int.tryParse(trimmed);
    if (secs != null && secs >= 0) {
      return Duration(seconds: secs);
    }
    return null;
  }

  static String? _nonEmpty(String? raw) {
    if (raw == null) return null;
    final String t = raw.trim();
    return t.isEmpty ? null : t;
  }

  void close() {
    if (_sharedClient != null) {
      // 由外部注入的 mockClient 不主动关闭；只作安全兼容空操作。
    }
  }
}
