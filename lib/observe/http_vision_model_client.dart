/// `VisionModelClient` 的生产实现：OpenAI 兼容的 `image_url` 内容块（契约 `08` §8.4.5；V20）。
///
/// ## 为什么必须新写
///
/// 审计 A9-01（P0）：
///
/// > `ObservationRuntime` 构造未传 `admission`/`modelClient`，缺省
/// > `MultimodalAdmission(supportsImageInput:false)` 使 `gate()` 恒拒；
/// > 且全仓无任何 `VisionModelClient` 实现类（grep 只命中接口定义与调用）。
///
/// 也就是说：**拼图/理解/校验/审计四段在设备上永不发生**。观察是
/// 「配了也不能用」的极端案例——采集能跑，但送模那道闸永远闭着。
///
/// ## 形状
///
/// 契约 §8.4.5 明定「拼图随对话请求直发，**无专用视觉路由**」：
/// 走的就是普通 `chat/completions`，只是 `content` 是数组，
/// 里面既有 `{"type":"text"}` 也有 `{"type":"image_url"}`。
///
/// ## 不复用 `HttpRouterModelClient`
///
/// 那个类面向 Router 的对话轮（`ModelRequest`/`ModelResponse`，含 tools、
/// usage、多轮消息），而这里只需要「一张图 + 一段文字 → 一段文字」。
/// 硬塞进去会让 Router 的模型客户端多背一个它不需要的形态。
///
/// 但**复用它的错误码**（`ModelErrorCode`）与 HTTP 层纪律（超时、不把
/// 异常文本带进日志）。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'observation_pipeline.dart' show VisionModelClient, VisionRequest;

/// 送模失败的原因（稳定码，可记日志）。
enum VisionClientError {
  /// 网络不可达 / DNS / 超时。
  unreachable,

  /// HTTP 401/403。
  unauthorized,

  /// HTTP 429。
  rateLimited,

  /// HTTP 5xx。
  serverError,

  /// 2xx 但响应体不符合预期。
  badResponse,
}

/// 送模失败的异常。**不含响应体正文**（`AGENTS` §9：不把用户内容带进日志）。
class VisionClientException implements Exception {
  const VisionClientException(this.code, {this.statusCode});

  final VisionClientError code;
  final int? statusCode;

  /// 稳定码串（可安全记日志）。
  String get wire => switch (code) {
    VisionClientError.unreachable => 'unreachable',
    VisionClientError.unauthorized => 'unauthorized',
    VisionClientError.rateLimited => 'rate_limited',
    VisionClientError.serverError => 'server_error',
    VisionClientError.badResponse => 'bad_response',
  };

  @override
  String toString() => 'VisionClientException($wire${statusCode == null ? '' : ',$statusCode'})';
}

/// 生产实现：OpenAI 兼容端点。
class HttpVisionModelClient implements VisionModelClient {
  static const String _visionSystemPrompt =
      '你是手机屏幕观察理解器，只输出严格 JSON 数组，不要输出 Markdown 围栏或多余说明。'
      '输入图片是按顺序排列的离散截图拼图，必须为每一格输出一条对象，严格包含六个字段：\n'
      '1. "frameIndex": 整数，严格落在 1..N 之间；\n'
      '2. "timestamp": 字符串，逐字复制对应格 metadata 中的 HH:MM:SS 时间戳；\n'
      '3. "activityLabel": 字符串，只能取七值闭集之一：'
      '"focused_work", "entertainment", "communication", '
      '"information_seeking", "transactions", "system_ops", "unknown"；\n'
      '4. "confidence": 0.0 到 1.0 的浮点数；\n'
      '5. "interleaved": 布尔值，若相邻格在多任务快速切换填 true，否则 false；\n'
      '6. "summary": 简短客观描述画面内容，严禁包含任何“持续了N分钟/小时”或估算时长字样。';

  HttpVisionModelClient({
    required this.baseUrl,
    required this.modelId,
    required this.apiKey,
    this.timeout = const Duration(seconds: 60),
    this.maxTokens = 512,
    HttpClient? httpClient,
    this.onUsage,
  }) : _http = httpClient ?? HttpClient();

  /// OpenAI 兼容端点（通常以 `/v1` 结尾）。
  final Uri baseUrl;

  /// 视觉模型 id。
  final String modelId;

  /// API 密钥。
  final String apiKey;

  /// 单次请求超时。视觉请求比纯文本慢，默认给 60 秒。
  final Duration timeout;

  /// 输出上限。观察结论是结构化短文本，512 足够。
  final int maxTokens;

  final HttpClient _http;

  /// 解析成功后上报用量；失败/超时/异常路径一律不触发。
  final void Function(int promptTokens, int completionTokens, int cachedTokens, bool isRealSample)? onUsage;

  /// 送一次拼图。
  ///
  /// 抛出 [VisionClientException]；**不抛原始异常**，因为原始异常的文本里
  /// 常带 URL 与请求体（`AGENTS` §9）。
  @override
  Future<String> completeVision(VisionRequest request) async {
    final Uri endpoint = _chatCompletionsUrl();
    final Map<String, Object?> body = <String, Object?>{
      'model': modelId,
      'max_tokens': maxTokens,
      'messages': <Object?>[
        const <String, Object?>{
          'role': 'system',
          'content': _visionSystemPrompt,
        },
        <String, Object?>{
          'role': 'user',
          'content': <Object?>[
            // 元数据块在前：模型先读到时间窗与格序号，再看图，
            // 这样它引用帧时间戳时不容易错位（§8.3.4 的引用校验依赖它）。
            <String, Object?>{
              'type': 'text',
              'text': request.metadataBlock,
            },
            <String, Object?>{
              'type': 'image_url',
              'image_url': <String, Object?>{
                'url': _dataUrl(request.modelInputBytes),
              },
            },
          ],
        },
      ],
    };

    HttpClientResponse response;
    try {
      final HttpClientRequest req = await _http
          .postUrl(endpoint)
          .timeout(timeout);
      req.headers.contentType = ContentType.json;
      req.headers.set('Authorization', 'Bearer $apiKey');
      req.add(utf8.encode(jsonEncode(body)));
      response = await req.close().timeout(timeout);
    } on SocketException {
      throw const VisionClientException(VisionClientError.unreachable);
    } on HttpException {
      throw const VisionClientException(VisionClientError.unreachable);
    } catch (_) {
      // 含 TimeoutException。**不转发原始异常文本**。
      throw const VisionClientException(VisionClientError.unreachable);
    }

    final int status = response.statusCode;
    final String payload = await utf8.decoder.bind(response).join();

    if (status == 401 || status == 403) {
      throw VisionClientException(
        VisionClientError.unauthorized,
        statusCode: status,
      );
    }
    if (status == 429) {
      throw VisionClientException(
        VisionClientError.rateLimited,
        statusCode: status,
      );
    }
    if (status >= 500) {
      throw VisionClientException(
        VisionClientError.serverError,
        statusCode: status,
      );
    }
    if (status < 200 || status >= 300) {
      throw VisionClientException(
        VisionClientError.badResponse,
        statusCode: status,
      );
    }

    final String content = _extractContent(payload);
    final _VisionUsage usage = _parseUsage(payload);
    onUsage?.call(
      usage.promptTokens,
      usage.completionTokens,
      usage.cachedTokens,
      usage.isRealSample,
    );
    return content;
  }

  /// `{baseUrl}/chat/completions`。
  ///
  /// **不硬拼字符串**：`baseUrl` 可能带或不带尾斜杠，用 `Uri` 的 path 拼接
  /// 才能两种情况都对。
  Uri _chatCompletionsUrl() {
    final String basePath = baseUrl.path.endsWith('/')
        ? baseUrl.path.substring(0, baseUrl.path.length - 1)
        : baseUrl.path;
    return baseUrl.replace(path: '$basePath/chat/completions');
  }

  /// 把字节转成 `data:image/jpeg;base64,...`。
  ///
  /// 为什么用 data URL 而不是 multipart 上传：§8.4.5 要求「随对话请求直发」，
  /// 而 OpenAI 兼容端点的 `image_url` 字段接受 data URL。这样一次请求就够，
  /// 不需要先上传拿 URL 再发对话（那是两次网络往返，且中间态要清理）。
  static String _dataUrl(Uint8List bytes) =>
      'data:image/jpeg;base64,${base64Encode(bytes)}';

  /// 从响应体里取第一条 message 的 content。
  ///
  /// 取不到就抛 `badResponse`——**不返回空串**：空串会被上游当成「模型没说话」，
  /// 而真实原因是「端点回了别的形状」，两者必须区分（前者可能是合法的，
  /// 后者一定是配置或端点不兼容）。
  static String _extractContent(String payload) {
    Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } catch (_) {
      throw const VisionClientException(VisionClientError.badResponse);
    }
    if (decoded is! Map) {
      throw const VisionClientException(VisionClientError.badResponse);
    }
    final Object? choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) {
      throw const VisionClientException(VisionClientError.badResponse);
    }
    final Object? first = choices.first;
    if (first is! Map) {
      throw const VisionClientException(VisionClientError.badResponse);
    }
    final Object? message = first['message'];
    if (message is! Map) {
      throw const VisionClientException(VisionClientError.badResponse);
    }
    final Object? content = message['content'];
    if (content is String) return content;
    // 有些端点把 content 回成数组（多段）。取所有 text 段拼接。
    if (content is List) {
      final StringBuffer sb = StringBuffer();
      for (final Object? part in content) {
        if (part is Map && part['type'] == 'text' && part['text'] is String) {
          sb.write(part['text'] as String);
        }
      }
      if (sb.isNotEmpty) return sb.toString();
    }
    throw const VisionClientException(VisionClientError.badResponse);
  }
}
/// 视觉响应里的用量，未上报时用全零且 isRealSample=false。
class _VisionUsage {
  const _VisionUsage({
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.cachedTokens = 0,
    this.isRealSample = false,
  });

  final int promptTokens;
  final int completionTokens;
  final int cachedTokens;
  final bool isRealSample;
}

/// 从 OpenAI 兼容响应体的 usage 段取 token 计数。
///
/// 解析失败不视为送模失败：视觉结论已经拿到，用量缺一段不能反过来否定识别。
_VisionUsage _parseUsage(String payload) {
  Object? decoded;
  try {
    decoded = jsonDecode(payload);
  } catch (_) {
    return const _VisionUsage();
  }
  if (decoded is! Map) return const _VisionUsage();
  final Object? usage = decoded['usage'];
  if (usage is! Map) return const _VisionUsage();
  int readInt(Object? key) {
    final Object? value = usage[key];
    if (value is int) return value < 0 ? 0 : value;
    if (value is num) return value < 0 ? 0 : value.round();
    return 0;
  }
  int readCachedTokens(Map usage) {
    final Object? details = usage['prompt_tokens_details'];
    if (details is Map) {
      final Object? cached = details['cached_tokens'];
      if (cached is int) return cached < 0 ? 0 : cached;
      if (cached is num) return cached < 0 ? 0 : cached.round();
    }
    return readInt('cached_prompt_tokens');
  }
  return _VisionUsage(
    promptTokens: readInt('prompt_tokens'),
    completionTokens: readInt('completion_tokens'),
    cachedTokens: readCachedTokens(usage),
    isRealSample: true,
  );
}

