import 'dart:async';

import '../core/logging/app_logger.dart';
import '../data/db/token_usage_store.dart';
import 'model_client.dart';
import 'process_model_client.dart';

/// 用量统计的调用方标签（稳定闭集）。
abstract final class TokenUsageCaller {
  static const String routerChat = 'router_chat';
  static const String phoneWorker = 'phone_worker';
  static const String consolidation = 'consolidation';
  static const String visionObserve = 'vision_observe';
  static const String routine = 'routine';
  static const String contextSummary = 'context_summary';

  static const List<String> all = <String>[
    routerChat,
    phoneWorker,
    consolidation,
    visionObserve,
    routine,
    contextSummary,
  ];
}

/// 不改变模型调用语义的用量装饰器。
class MeteredModelClient implements RouterModelClient {
  MeteredModelClient({
    required this.inner,
    required this.store,
    required this.caller,
    required this.resolveModelId,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final RouterModelClient inner;
  final TokenUsageStore store;
  final String caller;
  final String Function() resolveModelId;
  final DateTime Function() _clock;

  @override
  Future<ModelResponse> complete(ModelRequest request) async {
    final String modelId = request.modelId ?? resolveModelId();
    bool sawAttempt = false;
    bool hasActiveAttempt = false;

    void recordAttempt(ModelUsage usage, {bool forceUnreported = false}) {
      final bool reported = !forceUnreported && usage.isRealSample;
      final bool promptKnown = reported && usage.promptTokensKnown;
      final bool completionKnown = reported && usage.completionTokensKnown;
      final bool cachedKnown = reported && usage.cachedPromptTokensKnown;
      final int promptTokens = promptKnown ? usage.promptTokens : 0;
      final int completionTokens = completionKnown ? usage.completionTokens : 0;
      final int cachedTokens = cachedKnown ? usage.cachedPromptTokens : 0;
      final bool complete = reported && usage.hasCompleteSample;
      unawaited(() async {
        try {
          await store.record(
            caller: caller,
            modelId: modelId,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cachedTokens: cachedTokens,
            isRealSample: reported,
            hasCompleteUsage: complete,
            now: _clock(),
          );
        } catch (_) {
          AppLogger.instance.w(
            '[usage] write failed caller=$caller',
            tag: LogTag.model,
          );
        }
      }());
    }

    final ModelRequest observedRequest = ModelRequest(
      messages: request.messages,
      messagesForDispatch: request.messagesForDispatch,
      beforeDispatch: request.beforeDispatch,
      tools: request.tools,
      temperature: request.temperature,
      maxTokens: request.maxTokens,
      modelId: request.modelId,
      reasoningEffort: request.reasoningEffort,
      cancellation: request.cancellation,
      onAttempt: (int attempt) {
        sawAttempt = true;
        request.onAttempt?.call(attempt);
        hasActiveAttempt = true;
      },
      onRetry: (int attempt, Duration delay, String reason) {
        if (hasActiveAttempt) {
          hasActiveAttempt = false;
          recordAttempt(const ModelUsage.zero(), forceUnreported: true);
        }
        request.onRetry?.call(attempt, delay, reason);
      },
      onPhaseChange: request.onPhaseChange,
      onTextDelta: request.onTextDelta,
    );

    try {
      final ModelResponse response = await inner.complete(observedRequest);
      hasActiveAttempt = false;
      recordAttempt(response.usage);
      return response;
    } catch (error) {
      if (hasActiveAttempt) {
        hasActiveAttempt = false;
        recordAttempt(const ModelUsage.zero(), forceUnreported: true);
      } else if (!sawAttempt && !_isNonAttemptError(error)) {
        recordAttempt(const ModelUsage.zero(), forceUnreported: true);
      }
      rethrow;
    }
  }

  static bool _isNonAttemptError(Object error) =>
      error is ModelException &&
      (error.code == ModelErrorCode.cancelled ||
          error.code == ModelErrorCode.notConfigured);
}

/// 进程级通道当前的模型 id；拿不到时为空串（不编造型号）。
///
/// 只用来说明「这笔账记在哪个型号上」：配置热更新后读到的就是新型号。
String processModelIdOrEmpty() {
  final RouterModelClient? cached = ProcessModelClient.cached;
  if (cached is HttpRouterModelClient) return cached.modelId;
  return '';
}

/// 把「取进程级通道」与计量一起包好，供摘要这类调用点直接当 `modelClientOf` 用。
///
/// 存在的理由：这类调用点手里只有 [ProcessModelClient.ensure]，没有型号来源，
/// 每处各写一遍「cached 是 HttpRouterModelClient 就取 modelId」的回落迟早会漂。
/// 取不到通道或没有数据层时**原样返回**（null 或裸 client），调用方照旧降级——
/// 计量永远不能把摘要变成失败。
Future<RouterModelClient?> meterProcessClient({
  required Future<RouterModelClient?> Function() ensure,
  required TokenUsageStore? store,
  required String caller,
}) async {
  final RouterModelClient? inner = await ensure();
  if (inner == null || store == null) return inner;
  return MeteredModelClient(
    inner: inner,
    store: store,
    caller: caller,
    resolveModelId: processModelIdOrEmpty,
  );
}
