/// 上游模型网关 `/models` 自发现与能力解析（契约 `01` §1.5.4 / `10` §10.6）。
///
/// 解决「随包静态 JSON 写死过时模型清单、128k 兜底窗误杀 1M 上下文、
/// 多模态与思考档位无法感知」的问题：只要渠道 `baseUrl` 与 `apiKey` 就位，
/// 直接从上游 `/models` 拉取并统一归一 `twa-trae` / `wb-switch` / `magpie` /
/// OpenRouter 等异构字段。
///
/// ## 三条不猜的规矩
///
/// 1. **能力三态**：上游明确支持、明确不支持、没声明是三种情况
///    （[ImageInputSupport]）。没声明就是没声明，不压成「纯文本」，也不让用户
///    自己在界面上打「能看图」的标签。
/// 2. **档位只认声明**：默认档必须出现在上游给的档位清单里；清单没给就不带
///    档位参数（由服务端按自己的默认走），不按 `high`/`medium`/首项去猜。
/// 3. **输入与输出分开**：能看图和能出图是两回事。只产出图片、视频、音频的
///    条目（`modalities.output` 不含 `text`）不是对话模型，列目录时要排除。
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'dsh_provider_profile.dart';

/// 模型能否接收图片输入。
///
/// 三态是刻意的：`unknown` 不能当 `unsupported` 用——前者是「上游没说」，
/// 后者是「上游说了不行」。把两者压成一个布尔，界面上就会替上游编能力。
enum ImageInputSupport {
  /// 上游明确声明支持图片输入。
  declared,

  /// 上游明确声明只收文本。
  unsupported,

  /// 上游没有声明（既没说支持，也没说不支持）。
  unknown;

  static ImageInputSupport? tryParse(Object? raw) {
    if (raw is! String) return null;
    for (final ImageInputSupport value in values) {
      if (value.name == raw) return value;
    }
    return null;
  }
}

/// 发现到的单个上游模型及其真实能力规格。
class DiscoveredUpstreamModel {
  static bool? _tools(Map raw) {
    for (final field in ['tool_call', 'supports_tools', 'supports_tool_call']) {
      if (raw[field] case final bool v) return v;
    }
    final parameters = raw['supported_parameters'];
    return parameters is List && parameters.contains('tools') ? true : null;
  }

  static List<DshProviderApi> _endpoints(Map raw) {
    final endpoints = raw['native_endpoints'];
    if (endpoints is! List) return const [];
    final routes = <DshProviderApi>{};
    for (final value in endpoints) {
      switch (value) {
        case '/v1/chat/completions':
        case '/chat/completions':
          routes.add(DshProviderApi.openaiCompletions);
        case '/v1/responses':
        case '/responses':
          routes.add(DshProviderApi.openaiResponses);
        case '/v1/messages':
        case '/messages':
          routes.add(DshProviderApi.anthropicMessages);
      }
    }
    return List.unmodifiable(routes);
  }

  const DiscoveredUpstreamModel({
    required this.id,
    required this.displayName,
    this.contextWindow,
    this.maxOutputTokens,
    ImageInputSupport? imageInput,
    bool supportsImage = false,
    this.outputModalities = const <String>['text'],
    this.supportsTools,
    this.endpoints = const [],
    this.supportsReasoning = false,
    this.supportedEfforts = const <String>[],
    this.defaultEffort,
  }) : imageInput =
           imageInput ??
           (supportsImage
               ? ImageInputSupport.declared
               : ImageInputSupport.unknown);

  /// 上游原样给出的完整模型标识（含 `cn:` / `global:` 这类地区前缀）。
  ///
  /// **绝不允许按裸名合并**：`cn:deepseek-v4.1-flash` 与
  /// `global:deepseek-v4.1-flash` 是两个不同站点上的两条记录，价格与额度
  /// 各自独立；合并成一个下拉项就等于替用户改道。
  final String id;

  final String displayName;
  final int? contextWindow;
  final int? maxOutputTokens;

  /// 图片输入能力的三态结论。
  ///
  /// 构造时也可以直接给 [supportsImage]（true 即「明确支持」）；测试与旧调用
  /// 点用它更直白，但**只有 true 能推出结论**，false 仍然只表示「没声明」。
  final ImageInputSupport imageInput;

  /// 上游声明的输出模态（`text` / `image` / `video` / `audio`）。
  final List<String> outputModalities;

  final bool? supportsTools;
  final List<DshProviderApi> endpoints;
  final bool supportsReasoning;
  final List<String> supportedEfforts;

  /// 上游声明的默认档；只有出现在 [supportedEfforts] 里才算数（见文件头）。
  final String? defaultEffort;

  /// 只有上游明确声明支持时才是 true。
  bool get declaredImageInput => imageInput == ImageInputSupport.declared;

  /// 是否只产出媒体（图片 / 视频 / 音频）而不产出文本。
  bool get mediaOnly =>
      outputModalities.isNotEmpty && !outputModalities.contains('text');

  /// 能否当对话模型列进目录。
  bool get chatCapable => !mediaOnly;

  /// 地区前缀（`cn` / `global` / …）；没有前缀返回 null。
  String? get regionPrefix {
    final int colon = id.indexOf(':');
    if (colon <= 0 || colon == id.length - 1) return null;
    final String head = id.substring(0, colon);
    if (!RegExp(r'^[a-z][a-z0-9_-]{0,15}$').hasMatch(head)) return null;
    return head;
  }

  /// 去掉地区前缀后的名字，仅用于显示；请求永远发 [id]。
  String get bareId {
    final String? prefix = regionPrefix;
    return prefix == null ? id : id.substring(prefix.length + 1);
  }

  /// 请求体里该带的档位：没有可核实的档位就省略（返回 null）。
  String? get effectiveEffort {
    final String? declared = defaultEffort;
    if (declared == null || declared.isEmpty) return null;
    if (supportedEfforts.isEmpty) return null;
    return supportedEfforts.contains(declared) ? declared : null;
  }

  List<String> get inputModalities => declaredImageInput
      ? const <String>['text', 'image']
      : const <String>['text'];

  DshModelSpec toDshModelSpec() => DshModelSpec(
    id: id,
    name: displayName,
    input: inputModalities,
    contextWindow: contextWindow,
    maxTokens: maxOutputTokens,
    reasoningEfforts: supportedEfforts,
  );

  /// 从上游 `/models` 单条 JSON 对象归一各网关异构字段。
  static DiscoveredUpstreamModel? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final String? id =
        _readNonEmptyString(raw['id']) ?? _readNonEmptyString(raw['model']);
    if (id == null) return null;

    final String displayName =
        _readNonEmptyString(raw['name']) ??
        _readNonEmptyString(raw['display_name']) ??
        _readNonEmptyString(raw['display']) ??
        id;

    final Object? limitsRaw = raw['limits'];
    final Map<Object?, Object?>? limits = limitsRaw is Map ? limitsRaw : null;

    final int? contextWindow = _firstPositiveInt(<Object?>[
      raw['context_length'],
      raw['context_window'],
      raw['max_input_tokens'],
      raw['input_token_limit'],
      limits?['context'],
      raw['limit'] is Map ? (raw['limit'] as Map)['context'] : null,
    ]);

    final int? maxOutputTokens = _firstPositiveInt(<Object?>[
      raw['max_output_tokens'],
      raw['max_tokens'],
      raw['output_token_limit'],
      limits?['output'],
      raw['limit'] is Map ? (raw['limit'] as Map)['output'] : null,
    ]);

    final List<String> efforts = _extractEfforts(raw);
    final bool supportsReasoning =
        _detectReasoningSupport(raw) || efforts.isNotEmpty;

    return DiscoveredUpstreamModel(
      id: id,
      displayName: displayName,
      contextWindow: contextWindow,
      maxOutputTokens: maxOutputTokens,
      imageInput: _detectImageInput(raw),
      outputModalities: _extractOutputModalities(raw),
      supportsTools: _tools(raw),
      endpoints: _endpoints(raw),
      supportsReasoning: supportsReasoning,
      supportedEfforts: efforts,
      defaultEffort: _extractDefaultEffort(raw, efforts),
    );
  }
}

/// 一次 `/models` 载荷的解析结果。
///
/// [skipped] 是**被跳过的坏条目数**：非空不等于完整。判定「某个模型下线」
/// 只能用在「整份载荷都解析成功」的目录上，否则一条字段写坏的记录就能让
/// 用户当前在用的模型被误判成下架。
class CatalogParse {
  const CatalogParse({required this.models, required this.skipped});

  final List<DiscoveredUpstreamModel> models;
  final int skipped;

  bool get complete => skipped == 0 && models.isNotEmpty;
}

/// 一次上游 `/models` 自发现请求的结果（fail-soft，绝不抛未捕获异常）。
class UpstreamDiscoveryResult {
  const UpstreamDiscoveryResult({
    required this.ok,
    this.models = const <DiscoveredUpstreamModel>[],
    this.statusCode,
    this.errorMessage,
    this.skipped = 0,
  });

  final bool ok;
  final List<DiscoveredUpstreamModel> models;
  final int? statusCode;
  final String? errorMessage;

  /// 解析时跳过的坏条目数。
  final int skipped;

  /// 整份目录都解析成功。只有它为 true 才允许据此判定模型下线。
  bool get complete => ok && skipped == 0 && models.isNotEmpty;

  DiscoveredUpstreamModel? byId(String id) {
    final String needle = id.trim();
    if (needle.isEmpty) return null;
    for (final DiscoveredUpstreamModel m in models) {
      if (m.id == needle) return m;
    }
    return null;
  }
}

/// 上游 `/models` 自发现服务。
abstract final class UpstreamModelDiscovery {
  /// 规避 Cloudflare / 常见 WAF 对默认 `Dart/<version>` UA 返回 403。
  static const String defaultUserAgent =
      'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) DSHPartner/1.9';

  /// 解析 `/models` 端点。
  static Uri buildModelsUri(Uri baseUrl) {
    final String raw = baseUrl.toString().trim();
    final Uri parsed = Uri.parse(
      raw.endsWith('/') ? raw.substring(0, raw.length - 1) : raw,
    );
    final List<String> segments = parsed.pathSegments
        .where((String s) => s.isNotEmpty)
        .toList(growable: true);
    if (segments.isNotEmpty && segments.last == 'models') {
      return parsed;
    }
    final bool hasVersionSegment = segments.any(
      (String s) => s == 'v1' || s == 'v1beta' || s == 'v2' || s == 'openai',
    );
    if (hasVersionSegment) {
      segments.add('models');
    } else {
      segments.addAll(const <String>['v1', 'models']);
    }
    return parsed.replace(pathSegments: segments);
  }

  /// 向网关发起 `/models` 请求并解析全部模型与能力字段。
  static Future<UpstreamDiscoveryResult> discover({
    required Uri baseUrl,
    required String apiKey,
    String protocol = 'openai-completions',
    http.Client? client,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final String trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) {
      return const UpstreamDiscoveryResult(
        ok: false,
        errorMessage: '请先填写 API Key',
      );
    }
    final Uri endpoint = buildModelsUri(baseUrl);
    final bool isAnthropic = protocol.toLowerCase().contains('anthropic');
    final Map<String, String> headers = <String, String>{
      'Accept': 'application/json',
      'User-Agent': defaultUserAgent,
      if (isAnthropic) ...<String, String>{
        'x-api-key': trimmedKey,
        'anthropic-version': '2023-06-01',
      } else
        'Authorization': 'Bearer $trimmedKey',
    };

    final bool ownsClient = client == null;
    final http.Client effectiveClient = client ?? http.Client();
    try {
      final http.Response response = await effectiveClient
          .get(endpoint, headers: headers)
          .timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return UpstreamDiscoveryResult(
          ok: false,
          statusCode: response.statusCode,
          errorMessage: describeHttpError(response.statusCode),
        );
      }
      final Object? decoded = jsonDecode(utf8.decode(response.bodyBytes));
      final CatalogParse parsed = parseCatalog(decoded);
      if (parsed.models.isEmpty) {
        return UpstreamDiscoveryResult(
          ok: false,
          statusCode: response.statusCode,
          errorMessage: '网关未返回可用模型列表',
        );
      }
      return UpstreamDiscoveryResult(
        ok: true,
        models: parsed.models,
        statusCode: response.statusCode,
        skipped: parsed.skipped,
      );
    } on TimeoutException {
      return const UpstreamDiscoveryResult(
        ok: false,
        errorMessage: '拉取模型列表超时，请稍后重试',
      );
    } on FormatException {
      return const UpstreamDiscoveryResult(
        ok: false,
        errorMessage: '模型列表响应格式无法解析',
      );
    } catch (_) {
      return const UpstreamDiscoveryResult(
        ok: false,
        errorMessage: '网络请求失败，请检查端点地址与网络',
      );
    } finally {
      if (ownsClient) {
        effectiveClient.close();
      }
    }
  }

  /// HTTP 失败的用户可读说明（稳定文案，不含响应体）。
  static String describeHttpError(int statusCode) => switch (statusCode) {
    401 || 403 => '鉴权或访问被拒（HTTP $statusCode）',
    404 => '当前端点未提供 /models 接口（HTTP 404）',
    429 => '请求过于频繁，请稍后再试（HTTP 429）',
    >= 500 => '上游服务暂不可用（HTTP $statusCode）',
    _ => '拉取模型列表失败（HTTP $statusCode）',
  };

  /// 解析 `/models` JSON 载荷（兼容 `{data:[...]}` / `{models:[...]}` / `[...]`）。
  static List<DiscoveredUpstreamModel> parseCatalogPayload(Object? decoded) =>
      parseCatalog(decoded).models;

  /// 同上，但额外回报被跳过的坏条目数（见 [CatalogParse]）。
  static CatalogParse parseCatalog(Object? decoded) {
    final List<Object?>? items;
    if (decoded is List) {
      items = decoded;
    } else if (decoded is Map) {
      final Object? data = decoded['data'];
      final Object? models = decoded['models'];
      if (data is List) {
        items = data;
      } else if (models is List) {
        items = models;
      } else {
        items = null;
      }
    } else {
      items = null;
    }
    if (items == null) {
      return const CatalogParse(
        models: <DiscoveredUpstreamModel>[],
        skipped: 0,
      );
    }
    final List<DiscoveredUpstreamModel> out = <DiscoveredUpstreamModel>[];
    final Set<String> seen = <String>{};
    int skipped = 0;
    for (final Object? item in items) {
      final DiscoveredUpstreamModel? parsed = DiscoveredUpstreamModel.tryParse(
        item,
      );
      if (parsed == null) {
        skipped += 1;
        continue;
      }
      if (seen.add(parsed.id)) out.add(parsed);
    }
    return CatalogParse(
      models: List<DiscoveredUpstreamModel>.unmodifiable(out),
      skipped: skipped,
    );
  }
}

String? _readNonEmptyString(Object? raw) {
  if (raw is! String) return null;
  final String trimmed = raw.trim();
  return trimmed.isEmpty ? null : trimmed;
}

int? _readPositiveInt(Object? raw) {
  if (raw is int && raw > 0) return raw;
  if (raw is num && raw > 0) return raw.toInt();
  if (raw is String) {
    final int? parsed = int.tryParse(raw.trim());
    if (parsed != null && parsed > 0) return parsed;
  }
  return null;
}

int? _firstPositiveInt(List<Object?> candidates) {
  for (final Object? c in candidates) {
    final int? val = _readPositiveInt(c);
    if (val != null) return val;
  }
  return null;
}

/// 读一组模态词，返回归一化后的去重列表（小写、去空白）。
List<String> _modalityList(Object? raw) {
  if (raw is! List) return const <String>[];
  final List<String> out = <String>[];
  for (final Object? item in raw) {
    if (item is! String) continue;
    final String value = item.trim().toLowerCase();
    if (value.isEmpty || out.contains(value)) continue;
    out.add(value);
  }
  return out;
}

/// 三态判定：先找「明确支持」的证据，再找「明确不支持」的证据，都没有就是未知。
ImageInputSupport _detectImageInput(Map<Object?, Object?> raw) {
  final List<String> declaredInputs = <String>[
    ..._modalityList(raw['input_modalities']),
    ..._modalityList(raw['input']),
    if (raw['modalities'] is Map)
      ..._modalityList((raw['modalities'] as Map)['input']),
    if (raw['architecture'] is Map)
      ..._modalityList((raw['architecture'] as Map)['input_modalities']),
  ];
  if (raw['supports_image'] == true ||
      raw['supports_images'] == true ||
      raw['supports_vision'] == true) {
    return ImageInputSupport.declared;
  }
  if (raw['capabilities'] is Map &&
      (raw['capabilities'] as Map)['vision'] == true) {
    return ImageInputSupport.declared;
  }
  if (declaredInputs.contains('image')) return ImageInputSupport.declared;
  if (raw['supports_image'] == false ||
      raw['supports_images'] == false ||
      raw['supports_vision'] == false) {
    return ImageInputSupport.unsupported;
  }
  if (raw['capabilities'] is Map &&
      (raw['capabilities'] as Map)['vision'] == false) {
    return ImageInputSupport.unsupported;
  }
  // 只声明了文本输入：这是上游说了「不行」，不是没说。
  if (declaredInputs.isNotEmpty && !declaredInputs.contains('image')) {
    return ImageInputSupport.unsupported;
  }
  return ImageInputSupport.unknown;
}

/// 输出模态：对话模型恒有 `text`；媒体模型带 `image` / `video` / `audio`。
List<String> _extractOutputModalities(Map<Object?, Object?> raw) {
  final List<String> out = <String>[
    ..._modalityList(raw['output_modalities']),
    ..._modalityList(raw['output']),
    if (raw['modalities'] is Map)
      ..._modalityList((raw['modalities'] as Map)['output']),
    if (raw['architecture'] is Map)
      ..._modalityList((raw['architecture'] as Map)['output_modalities']),
  ];
  if (raw['image_generation'] == true && !out.contains('image')) {
    out.add('image');
  }
  if (raw['video_generation'] == true && !out.contains('video')) {
    out.add('video');
  }
  // 一条模态都没声明：按对话模型处理（历史上绝大多数网关都是这样）。
  if (out.isEmpty) return const <String>['text'];
  return List<String>.unmodifiable(out);
}

bool _detectReasoningSupport(Map<Object?, Object?> raw) {
  if (raw['supports_reasoning'] == true ||
      raw['supports_thinking'] == true ||
      raw['include_reasoning'] == true ||
      raw['reasoning'] == true ||
      raw['thinking'] == true) {
    return true;
  }
  final Object? reasoning = raw['reasoning'];
  if (reasoning is Map && reasoning['enabled'] == true) return true;
  final Object? params = raw['supported_parameters'];
  if (params is List) {
    for (final Object? p in params) {
      if (p is! String) continue;
      final String key = p.toLowerCase();
      if (key == 'reasoning' ||
          key == 'reasoning_effort' ||
          key == 'thinking') {
        return true;
      }
    }
  }
  return false;
}

List<String> _extractEfforts(Map<Object?, Object?> raw) {
  final List<String> out = <String>[];
  void collect(Object? listRaw) {
    if (listRaw is! List) return;
    for (final Object? item in listRaw) {
      String? effort;
      if (item is String) {
        effort = item.trim();
      } else if (item is Map) {
        effort =
            _readNonEmptyString(item['id']) ??
            _readNonEmptyString(item['effort']) ??
            _readNonEmptyString(item['level']);
      }
      if (effort != null && effort.isNotEmpty && !out.contains(effort)) {
        out.add(effort);
      }
    }
  }

  collect(raw['supported_efforts']);
  if (out.isEmpty) collect(raw['reasoning_supported_efforts']);
  if (out.isEmpty) collect(raw['reasoning_levels']);
  if (out.isEmpty) collect(raw['supported_reasoning_levels']);
  final Object? reasoning = raw['reasoning'];
  if (out.isEmpty && reasoning is Map) {
    collect(reasoning['efforts']);
    collect(reasoning['levels']);
  }
  return List<String>.unmodifiable(out);
}

/// 默认档：只认上游写的那个值，且必须出现在档位清单里。
///
/// 修前这里会在没声明默认档时按 `high` → `medium` → 首项去猜，于是「上游只
/// 支持 low/medium」的模型会被请求一个不存在的 `high`，上游回 400，用户看到
/// 的是「回复看不懂」。现在宁可省略参数，让服务端按自己的默认档走。
String? _extractDefaultEffort(Map<Object?, Object?> raw, List<String> efforts) {
  final Object? reasoning = raw['reasoning'];
  final String? direct =
      _readNonEmptyString(raw['default_effort']) ??
      _readNonEmptyString(raw['default_reasoning_level']) ??
      _readNonEmptyString(raw['reasoning_default_effort']) ??
      (reasoning is Map
          ? (_readNonEmptyString(reasoning['default_effort']) ??
                _readNonEmptyString(reasoning['default']))
          : null);
  if (direct == null) return null;
  if (efforts.isEmpty) return null;
  return efforts.contains(direct) ? direct : null;
}
