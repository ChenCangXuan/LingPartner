/// 模型请求失败的脱敏摘要（`09` 证据纪律）。
///
/// ## 为什么需要它
///
/// 2026-12-15 15:47 那次「对方的回复我看不懂」在日志里只有一行结果码
/// `badResponse`：没有渠道、没有模型、没有 HTTP 状态、没有失败阶段，于是
/// 只能靠猜——是格式不兼容、是上下文超限、还是参数不支持，谁也说不清。
///
/// 这里补的是**判断所需的最小事实**，不是正文：
///
/// - 渠道代号（配置里的显示名，已经是给用户看的名字，不含地址与凭据）
/// - 模型标识（若本身长得像凭据就不记，改用不可逆短指纹）
/// - 协议与端点指纹（域名 + 路径的短哈希，不能反推完整地址）
/// - HTTP 状态码、失败阶段、白名单原因码
///
/// **严禁**记录：请求正文、模型回复、完整地址、密钥、原始异常对象。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../core/logging/app_logger.dart';
import 'model_request.dart';

/// 失败发生的阶段。
enum ModelFailureStage {
  /// 还没发出去（未配置、被取消）。
  preflight,

  /// 建立连接 / 等首字节。
  transport,

  /// 拿到了 HTTP 响应但不是 2xx。
  httpStatus,

  /// 响应体解析（JSON / SSE 帧）。
  parse,

  /// 解析出来了但不合规范（空候选、缺字段）。
  shape,

  /// 其它。
  unknown;
}

/// 一条脱敏失败摘要。
class ModelFailureDiagnostic {
  const ModelFailureDiagnostic({
    required this.code,
    required this.stage,
    required this.statusCode,
    required this.channel,
    required this.model,
    required this.endpoint,
    required this.reason,
  });

  final ModelErrorCode code;
  final ModelFailureStage stage;
  final int? statusCode;

  /// 渠道代号（显示名，不含地址与凭据）。
  final String channel;

  /// 模型标识；像凭据时改成短指纹。
  final String model;

  /// 端点指纹（`host:port/path` 的短哈希），不可反推完整地址。
  final String endpoint;

  /// 白名单原因码（来自 `ModelException.detail`，代码里写死的常量）。
  final String reason;

  /// 一行稳定格式：`model-failure code=… stage=… status=… channel=… …`。
  String get line =>
      'model-failure code=${code.name} stage=${stage.name} '
      'status=${statusCode ?? -1} channel=$channel model=$model '
      'endpoint=$endpoint reason=$reason';

  /// 记一条摘要。**同一进程内相同摘要只记一次**，避免重试风暴刷满日志。
  static final Set<String> _seen = <String>{};

  /// 从错误造一条已脱敏的摘要（[record] 与测试共用这一条路径）。
  static ModelFailureDiagnostic build({
    required ModelException error,
    required Uri endpoint,
    required String modelId,
    String channel = '',
  }) => ModelFailureDiagnostic(
    code: error.code,
    stage: stageOf(error),
    statusCode: error.statusCode,
    channel: _channelLabel(channel),
    model: _safeModelId(modelId),
    endpoint: fingerprint(endpoint),
    reason: _whitelistedReason(error.detail),
  );

  static void record({
    required ModelException error,
    required Uri endpoint,
    required String modelId,
    String channel = '',
  }) {
    final ModelFailureDiagnostic diagnostic = build(
      error: error,
      endpoint: endpoint,
      modelId: modelId,
      channel: channel,
    );
    if (!_seen.add(diagnostic.line)) return;
    AppLogger.instance.w(diagnostic.line, tag: LogTag.model);
  }

  /// 从错误本身能确定的最具体阶段。
  static ModelFailureStage stageOf(ModelException error) {
    final String? detail = error.detail;
    if (error.code == ModelErrorCode.notConfigured ||
        error.code == ModelErrorCode.cancelled) {
      return ModelFailureStage.preflight;
    }
    if (detail != null && detail.startsWith('http-')) {
      return ModelFailureStage.httpStatus;
    }
    if (error.code == ModelErrorCode.unreachable) {
      return ModelFailureStage.transport;
    }
    if (error.isContextOverflow) return ModelFailureStage.shape;
    if (error.code == ModelErrorCode.badResponse) {
      return detail == 'bad-json' || detail == 'bad-sse'
          ? ModelFailureStage.parse
          : ModelFailureStage.shape;
    }
    return ModelFailureStage.unknown;
  }

  /// 端点指纹：只暴露「是不是同一个地址」，不能反推出完整地址。
  static String fingerprint(Uri endpoint) {
    final String raw =
        '${endpoint.host}:${endpoint.hasPort ? endpoint.port : ''}${endpoint.path}';
    final String digest = sha256.convert(utf8.encode(raw)).toString();
    return digest.substring(0, 8);
  }

  static String _channelLabel(String channel) {
    final String trimmed = channel.trim();
    if (trimmed.isEmpty) return 'unknown';
    // 渠道名是给用户看的显示名，但仍做一次长度与字符收敛，避免有人把地址塞进来。
    final String safe = trimmed.replaceAll(RegExp(r'[^\p{L}\p{N} ._（）()-]', unicode: true), '');
    return safe.length > 24 ? safe.substring(0, 24) : safe;
  }

  /// 模型标识若形似凭据（长且无分隔的高熵串）就只留短指纹。
  static String _safeModelId(String modelId) {
    final String trimmed = modelId.trim();
    if (trimmed.isEmpty) return 'unknown';
    final bool looksSecret = trimmed.length > 48 ||
        RegExp(r'^(sk|ck|pt|wbsk)[-_]').hasMatch(trimmed);
    if (!looksSecret) return trimmed;
    final String digest = sha256.convert(utf8.encode(trimmed)).toString();
    return 'fp:${digest.substring(0, 8)}';
  }

  /// 只放行代码里写死的原因码；未知一律 unknown，绝不把上游原话记进来。
  static String _whitelistedReason(String? detail) {
    if (detail == null || detail.isEmpty) return 'none';
    const Set<String> allowed = <String>{
      'cancelled',
      'client',
      'io',
      'first-byte-timeout',
      'bad-json',
      'bad-sse',
      'context-overflow',
      'empty-candidates',
      'no-candidates',
    };
    if (allowed.contains(detail)) return detail;
    if (RegExp(r'^http-\d{3}$').hasMatch(detail)) return detail;
    return 'other';
  }

  /// 测试用：把原因码过一遍白名单（生产路径同上）。
  static String whitelistedReasonForTest(String? detail) =>
      _whitelistedReason(detail);

  /// 测试用：清掉去重记录。
  static void resetForTest() => _seen.clear();
}