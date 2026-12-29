/// Router 自己的模型配置（契约 `01` §1.5.4 / `10` §10.6）。
///
/// 密钥不在这里：密钥在 `RouterSecretStore`（Android Keystore）。
library;

import 'dsh_provider_profile.dart' show DshProviderApi;
import 'upstream_model_discovery.dart' show ImageInputSupport;

/// Router 的模型配置（不含密钥）。
class RouterModelConfig {
  const RouterModelConfig({
    required this.providerDisplayName,
    required this.baseUrl,
    required this.defaultModelId,
    this.reasoningEffort,
    this.contextWindow,
    this.maxOutputTokens,
    this.supportedEfforts = const <String>[],
    bool multimodal = false,
    ImageInputSupport? imageInput,
    this.outputModalities = const <String>['text'],
    this.supportsTools,
    this.protocol,
  }) : imageInput =
           imageInput ??
           (multimodal
               ? ImageInputSupport.declared
               : ImageInputSupport.unknown);

  /// 给用户看的服务商名字。
  final String providerDisplayName;

  /// OpenAI 兼容端点（例如 `https://api.deepseek.com/v1`）。
  final Uri baseUrl;

  /// 默认模型 id。
  final String defaultModelId;

  /// 推理力度（如 `off` / `low` / `medium` / `high` / `xhigh` / `max`）。
  final String? reasoningEffort;

  /// 上下文窗口大小（自动从 `/models` 发现或由用户设置）。
  final int? contextWindow;

  /// 单次请求最大输出 token 上限（自动从 `/models` 发现或由用户设置）。
  final int? maxOutputTokens;

  /// 当前模型声明支持的思考档位清单（发现后保存，供 UI 与热更新复用）。
  final List<String> supportedEfforts;

  /// 图片输入能力的三态结论（上游明确支持 / 明确不支持 / 没声明）。
  ///
  /// 单独存一份而不是只留 [multimodal]：升级前的记录只有布尔值，无法区分
  /// 「上游说只收文本」与「上游没说」。用三态记录才能让界面如实显示，
  /// 而不是替上游编一个结论。
  final ImageInputSupport imageInput;

  /// 上游声明的输出模态。图片输出与图片输入是两种能力，不互相推断。
  final List<String> outputModalities;
  final bool? supportsTools;
  final DshProviderApi? protocol;

  /// 模型是否支持图像输入（观察链路的准入判据之一，`08` §8.4.5）。
  ///
  /// 只有上游明确声明支持时才为 true；`unknown` 不得当支持用。
  bool get multimodal => imageInput == ImageInputSupport.declared;

  /// 是否有资格当「伙伴的底座」（§1.6.2）。
  bool get eligibleAsPartnerBase => multimodal && defaultModelId.isNotEmpty;

  /// 是否只产出媒体（不是对话模型）。
  bool get mediaOnly =>
      outputModalities.isNotEmpty && !outputModalities.contains('text');

  /// 当前生效配置是否与设置表单草稿一致（用于提示「有未保存更改」）。
  bool matchesFormDraft({
    required String providerName,
    required String baseUrlText,
    required String modelId,
    required bool multimodalFlag,
    required String? effort,
    required int? window,
    required int? maxOut,
    required String typedApiKey,
  }) {
    if (typedApiKey.trim().isNotEmpty) return false;
    String trimSlash(String raw) {
      String out = raw.trim();
      while (out.endsWith('/')) {
        out = out.substring(0, out.length - 1);
      }
      return out;
    }

    return trimSlash(baseUrlText) == trimSlash(baseUrl.toString()) &&
        modelId.trim() == defaultModelId &&
        providerName.trim() == providerDisplayName &&
        multimodalFlag == multimodal &&
        effort == reasoningEffort &&
        window == contextWindow &&
        maxOut == maxOutputTokens;
  }

  RouterModelConfig copyWith({
    String? providerDisplayName,
    Uri? baseUrl,
    String? defaultModelId,
    String? reasoningEffort,
    bool clearReasoningEffort = false,
    int? contextWindow,
    bool clearContextWindow = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    List<String>? supportedEfforts,
    bool? multimodal,
    ImageInputSupport? imageInput,
    List<String>? outputModalities,
    bool? supportsTools,
    DshProviderApi? protocol,
  }) => RouterModelConfig(
    providerDisplayName: providerDisplayName ?? this.providerDisplayName,
    baseUrl: baseUrl ?? this.baseUrl,
    defaultModelId: defaultModelId ?? this.defaultModelId,
    reasoningEffort: clearReasoningEffort
        ? null
        : (reasoningEffort ?? this.reasoningEffort),
    contextWindow: clearContextWindow
        ? null
        : (contextWindow ?? this.contextWindow),
    maxOutputTokens: clearMaxOutputTokens
        ? null
        : (maxOutputTokens ?? this.maxOutputTokens),
    supportedEfforts: supportedEfforts ?? this.supportedEfforts,
    imageInput:
        imageInput ??
        (multimodal == null
            ? this.imageInput
            : (multimodal
                  ? ImageInputSupport.declared
                  : ImageInputSupport.unknown)),
    outputModalities: outputModalities ?? this.outputModalities,
    supportsTools: supportsTools ?? this.supportsTools,
    protocol: protocol ?? this.protocol,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'providerDisplayName': providerDisplayName,
    'baseUrl': baseUrl.toString(),
    'defaultModelId': defaultModelId,
    if (reasoningEffort != null && reasoningEffort!.isNotEmpty)
      'reasoningEffort': reasoningEffort,
    if (contextWindow != null) 'contextWindow': contextWindow,
    if (maxOutputTokens != null) 'maxOutputTokens': maxOutputTokens,
    if (supportedEfforts.isNotEmpty) 'supportedEfforts': supportedEfforts,
    'multimodal': multimodal,
    'supportsTools': ?supportsTools,
    'protocol': ?protocol?.wire,
    // 只写非默认值：升级前的记录读回来仍是同一份结论。
    if (imageInput != ImageInputSupport.unknown) 'imageInput': imageInput.name,
    if (outputModalities.length != 1 || outputModalities.first != 'text')
      'outputModalities': outputModalities,
  };

  /// 从 JSON 还原；字段缺失或格式非法返回 null，绝不抛异常。
  static RouterModelConfig? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? name = json['providerDisplayName'];
    final Object? urlRaw = json['baseUrl'];
    final Object? model = json['defaultModelId'];
    final Object? effort = json['reasoningEffort'];
    final Object? window = json['contextWindow'];
    final Object? maxOutput = json['maxOutputTokens'];
    final Object? effortsRaw = json['supportedEfforts'];
    final Object? multi = json['multimodal'];
    final Object? imageRaw = json['imageInput'];
    final Object? outputRaw = json['outputModalities'];
    final tools = json['supportsTools'];
    final api = DshProviderApi.tryParse(json['protocol']);
    if (tools is! bool? || (json['protocol'] != null && api == null)) {
      return null;
    }

    if (name is! String || name.isEmpty) return null;
    if (urlRaw is! String || urlRaw.isEmpty) return null;
    final Uri? url = Uri.tryParse(urlRaw);
    if (url == null || !url.hasScheme || url.host.isEmpty) return null;
    if (model is! String || model.isEmpty) return null;
    if (effort is! String?) return null;
    if (window is! int?) return null;
    if (maxOutput is! int?) return null;
    if (multi is! bool?) return null;
    if (imageRaw != null && ImageInputSupport.tryParse(imageRaw) == null) {
      return null;
    }
    final List<String> outputs;
    if (outputRaw == null) {
      outputs = const <String>['text'];
    } else if (outputRaw is List &&
        outputRaw.every((Object? e) => e is String && e.isNotEmpty)) {
      outputs = List<String>.unmodifiable(outputRaw.cast<String>());
    } else {
      return null;
    }

    final List<String> parsedEfforts;
    if (effortsRaw == null) {
      parsedEfforts = const <String>[];
    } else if (effortsRaw is List &&
        effortsRaw.every((Object? e) => e is String && e.isNotEmpty)) {
      parsedEfforts = List<String>.unmodifiable(effortsRaw.cast<String>());
    } else {
      return null;
    }

    return RouterModelConfig(
      providerDisplayName: name,
      baseUrl: url,
      defaultModelId: model,
      reasoningEffort: (effort == null || effort.isEmpty) ? null : effort,
      contextWindow: window,
      maxOutputTokens: maxOutput,
      supportedEfforts: parsedEfforts,
      // 旧记录只有布尔值：true 说明上游当时明确支持，false 只能算「没声明」。
      imageInput: imageRaw != null
          ? ImageInputSupport.tryParse(imageRaw)!
          : (multi == true
                ? ImageInputSupport.declared
                : ImageInputSupport.unknown),
      outputModalities: outputs,
      supportsTools: tools,
      protocol: api,
    );
  }

  @override
  bool operator ==(Object other) {
    if (other is! RouterModelConfig) return false;
    if (other.providerDisplayName != providerDisplayName ||
        other.baseUrl != baseUrl ||
        other.defaultModelId != defaultModelId ||
        other.reasoningEffort != reasoningEffort ||
        other.contextWindow != contextWindow ||
        other.maxOutputTokens != maxOutputTokens ||
        other.imageInput != imageInput ||
        other.protocol != protocol ||
        other.supportsTools != supportsTools ||
        other.outputModalities.length != outputModalities.length ||
        other.supportedEfforts.length != supportedEfforts.length) {
      return false;
    }
    for (int i = 0; i < supportedEfforts.length; i++) {
      if (other.supportedEfforts[i] != supportedEfforts[i]) return false;
    }
    for (int i = 0; i < outputModalities.length; i++) {
      if (other.outputModalities[i] != outputModalities[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    providerDisplayName,
    baseUrl,
    defaultModelId,
    reasoningEffort,
    contextWindow,
    maxOutputTokens,
    Object.hashAll(supportedEfforts),
    imageInput,
    protocol,
    supportsTools,
    Object.hashAll(outputModalities),
  );

  @override
  String toString() =>
      'RouterModelConfig(provider=$providerDisplayName, model=$defaultModelId, '
      'context=$contextWindow, maxOut=$maxOutputTokens, effort=$reasoningEffort, '
      'image=${imageInput.name}, output=$outputModalities)';
}
