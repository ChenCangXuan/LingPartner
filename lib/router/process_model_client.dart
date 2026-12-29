/// 进程级模型通道缓存（W1-2；契约 `01` §1.6.2、`04` §4.8）。
///
/// ## 为什么需要这一层
///
/// 巩固管线在**启动期**装配（`lib/main.dart`），而 Router 的 client 由
/// `RouterAssembler.assemble` 按会话新建（每会话一套）。此前巩固装配只能拿到
/// `null`，于是 `ProductionCandidateGenerator.canGenerate` 恒为 false——
/// 七步管线、四道闸、幂等、水位、审计全部「有实现、跑不到生产」。
///
/// 本类把「读配置 → 建 client」做**一次**，之后复用同一实例：启动期装配与
/// 后续调用者拿到的是同一个 `HttpRouterModelClient`。
///
/// ## 三条纪律
///
/// 1. **只读壳侧配置**（`RouterSettings`：SharedPreferences + Keystore）。
///    DSH（Worker）侧的配置与密钥**一个字节都不碰**——C9「壳与 DSH 两套模型
///    配置完全独立」，合并成一套是架构错误。
/// 2. **配置不全就返回 null 并记一行稳定码**（`model-client-unavailable
///    reason=no-config|incomplete|no-api-key`）：静默返回 null 会让
///    「为什么没有模型通道」在设备上不可判定。
/// 3. **密钥不进日志、不进序列化**：本类不提供 `toJson`，日志只写 host 与
///    model，不写 apiKey。
///
/// ## 与 `lib/router/consolidation.dart` 的关系
///
/// **无关系**：本文件只 import `model_client.dart` 的 `RouterModelClient`
/// 类型，不 import 巩固管线。`test/router/consolidation_test.dart` 的反向
/// 断言「`lib/router/` 下除 `consolidation.dart` 外不得 import 它」因此仍然
/// 成立——Router 热路径依然没有 L1 写入入口。
library;

import '../core/config/router_settings.dart';
import '../core/logging/app_logger.dart';
import 'model_client.dart';

/// 进程级模型通道（**一个进程一个实例**）。
///
/// 为什么是进程级而不是会话级：巩固管线不属于任何会话，它的生命周期是
/// 「进程起来到进程结束」；把会话级 client 借给它，会让「会话关掉之后
/// 巩固还在跑」变成一个悬空引用。
abstract final class ProcessModelClient {
  /// 进程级缓存。**只有 [ensure] 写入、[reset] 清空**，不要在别处赋值。
  static RouterModelClient? cached;

  /// 配置不全时的稳定码前缀（测试与 `grep` 用它，不要改字面量）。
  static const String kUnavailableCode = 'model-client-unavailable';

  /// 构造中的那一次。并发调用共享它：否则两个调用者各建一个 client，
  /// 后建的覆盖先建的，先建的连接池就泄漏了。
  static Future<RouterModelClient?>? _inflight;

  /// 取进程级 client：**只在 `cached == null` 时读配置并构造**。
  ///
  /// 配置为 null、模型 id 为空或 apiKey 为空 → 返回 null 且 [cached] 保持
  /// null（不造半成品：一个能构造、一调就抛的 client 比没有更糟）。
  static Future<RouterModelClient?> ensure(RouterSettings settings) {
    _ensureListenerAttached();
    final RouterModelClient? existing = cached;
    if (existing != null) {
      return Future<RouterModelClient?>.value(existing);
    }
    final running = _inflight;
    if (running != null) return running;
    final pending = _build(settings);
    _inflight = pending;
    return pending.whenComplete(() {
      if (identical(_inflight, pending)) _inflight = null;
    });
  }

  static bool _listenerAttached = false;

  static void _ensureListenerAttached() {
    if (_listenerAttached) return;
    _listenerAttached = true;
    RouterSettings.addConfigChangeListener(invalidate);
  }

  static Future<RouterModelClient?> _build(RouterSettings settings) async {
    // 读法与 `RouterAssembler.assemble` 一致（先 config、再 apiKey）：两处
    // 对「能不能发请求」的判断必须同源，否则会出现「会话能聊、巩固说没通道」。
    var revision = RouterSettings.changeRevision.value;
    var access = await settings.readModelAccess();
    for (int attempts = 0; revision != RouterSettings.changeRevision.value; ++attempts) {
      if (attempts >= 3) return _unavailable('config-changing');
      revision = RouterSettings.changeRevision.value;
      access = await settings.readModelAccess();
    }
    final (config: config, apiKey: apiKey) = access;
    if (config == null) return _unavailable('no-config');
    if (config.defaultModelId.isEmpty) return _unavailable('incomplete');
    if (apiKey == null || apiKey.isEmpty) return _unavailable('no-api-key');

    final HttpRouterModelClient client = HttpRouterModelClient(
      baseUrl: config.baseUrl,
      modelId: config.defaultModelId,
      apiKey: apiKey,
      configRevision: revision,
      defaultReasoningEffort: config.reasoningEffort,
      defaultMaxOutputTokens: config.maxOutputTokens,
    );
    cached = client;
    // **只写 host 与 model**：密钥留在对象里，逐字都不进日志。
    AppLogger.instance.i(
      'model-client-ready host=${config.baseUrl.host} model=${config.defaultModelId}',
      tag: LogTag.model,
    );
    return client;
  }

  static RouterModelClient? _unavailable(String reason) {
    AppLogger.instance.w(
      '$kUnavailableCode reason=$reason',
      tag: LogTag.model,
    );
    return null;
  }

  /// 清空缓存并强制下次重新装配（配置热更新或测试隔离用）。
  static void invalidate() {
    cached = null;
    _inflight = null;
  }

  /// 清空缓存（[invalidate] 同义兼容入口）。
  static void reset() => invalidate();
}
