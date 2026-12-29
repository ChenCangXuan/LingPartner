/// DSH（Worker）侧供应商 profile（契约 `01` §1.6.3）。
///
/// DSH 侧的手动供应商 = 内置 `llm-pi-ai` 适配器的一条 route。
/// 设置段 `llm-pi-ai` 是 runtime-editable（volatile），写后下一次请求即生效，无需重启。
///
/// **与壳侧的边界**：这里只存 `apiKeyEnv`（凭据**引用名**），明文密钥走
/// `credentials/set` 落到 `$DSH_HOME/.credentials.yaml`（契约 §1.6.3 末段）。
/// 把明文塞进本对象，等于它会随 `toSettingsJson()` 进入 settings 段并可能被导出。
library;

/// 线协议（对应 `providers_api.dart` 的三个字面量）。
enum DshProviderApi {
  openaiCompletions('openai-completions'),
  openaiResponses('openai-responses'),
  anthropicMessages('anthropic-messages');

  const DshProviderApi(this.wire);

  final String wire;

  static DshProviderApi? tryParse(Object? value) {
    if (value is! String) return null;
    for (final DshProviderApi api in values) {
      if (api.wire == value) return api;
    }
    return null;
  }
}

/// 单个模型声明（`providers_api.dart`）。
class DshModelSpec {
  const DshModelSpec({
    required this.id,
    required this.name,
    this.contextWindow,
    this.maxTokens,
    this.input = const <String>['text'],
    this.reasoningEfforts = const <String>[],
  });

  final String id;
  final String name;
  final int? contextWindow;
  final int? maxTokens;

  /// `text` / `image`。含 `image` 才能接收观察拼图。
  final List<String> input;
  final List<String> reasoningEfforts;

  bool get acceptsImages => input.contains('image');

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    if (contextWindow != null) 'contextWindow': contextWindow,
    if (maxTokens != null) 'maxTokens': maxTokens,
    'input': input,
    if (reasoningEfforts.isNotEmpty) 'reasoningEfforts': reasoningEfforts,
  };

  static DshModelSpec? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['id'];
    final Object? name = json['name'];
    if (id is! String || id.isEmpty) return null;
    if (name is! String || name.isEmpty) return null;
    final Object? window = json['contextWindow'];
    if (window != null && window is! int) return null;
    final Object? maxTokens = json['maxTokens'];
    if (maxTokens != null && maxTokens is! int) return null;
    final Object? input = json['input'];
    final List<String> inputs;
    if (input == null) {
      inputs = const <String>['text'];
    } else if (input is List && input.every((Object? e) => e is String)) {
      inputs = input.cast<String>();
    } else {
      return null;
    }
    final Object? efforts = json['reasoningEfforts'];
    final List<String> effortList;
    if (efforts == null) {
      effortList = const <String>[];
    } else if (efforts is List && efforts.every((Object? e) => e is String)) {
      effortList = efforts.cast<String>();
    } else {
      return null;
    }
    return DshModelSpec(
      id: id,
      name: name,
      contextWindow: window as int?,
      maxTokens: maxTokens as int?,
      input: inputs,
      reasoningEfforts: effortList,
    );
  }
}

/// 一条 llm-pi-ai 供应商 profile。
class DshProviderProfile {
  const DshProviderProfile({
    required this.route,
    required this.displayName,
    required this.api,
    required this.baseUrl,
    required this.apiKeyEnv,
    this.models = const <DshModelSpec>[],
    this.headers = const <String, String>{},
    this.defaultContextWindow = defaultContextWindowFallback,
    this.defaultMaxTokens = defaultMaxTokensFallback,
  });

  /// 未声明模型的兜底值（`providers_api.dart`）。
  static const int defaultContextWindowFallback = 262144;
  static const int defaultMaxTokensFallback = 32768;

  /// 路由 id。必须匹配 `providers_api.dart` 的 `providerRoutePattern`。
  final String route;
  final String displayName;
  final DshProviderApi api;
  final Uri baseUrl;

  /// 凭据**引用名**，不是密钥本身（如 `CUSTOM_MY_GW_API_KEY`）。
  final String apiKeyEnv;
  final List<DshModelSpec> models;
  final Map<String, String> headers;
  final int defaultContextWindow;
  final int defaultMaxTokens;

  /// 官方推导规则：`custom-my-gw` → `CUSTOM_MY_GW_API_KEY`（`providers_api.dart`）。
  static String deriveApiKeyEnv(String route) {
    final String upper = route.toUpperCase().replaceAll('-', '_');
    return '${upper}_API_KEY';
  }

  /// 路由此处只判形态；真正的权威正则在 `providers_api.dart`，
  /// 升级 DSH 时若那边改了，这里要跟着改（测试里有对照用例）。
  ///
  /// 形态：小写字母开头，允许小写字母/数字，段间单连字符。
  static final RegExp _routePattern = RegExp(r'^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$');

  static bool isValidRoute(String route) =>
      route.isNotEmpty && _routePattern.hasMatch(route);

  /// 凭据引用名形态：全大写字母、数字、下划线，且以 `_API_KEY` 结尾。
  static final RegExp _keyEnvPattern = RegExp(r'^[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)*_API_KEY$');

  static bool isValidApiKeyEnv(String value) =>
      value.isNotEmpty && _keyEnvPattern.hasMatch(value);

  Map<String, Object?> toSettingsJson() => <String, Object?>{
    'route': route,
    'displayName': displayName,
    'api': api.wire,
    'baseURL': baseUrl.toString(),
    'apiKeyEnv': apiKeyEnv,
    'models': models.map((DshModelSpec m) => m.toJson()).toList(),
    if (headers.isNotEmpty) 'headers': headers,
    'defaultContextWindow': defaultContextWindow,
    'defaultMaxTokens': defaultMaxTokens,
  };

  static DshProviderProfile? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? route = json['route'];
    if (route is! String || !isValidRoute(route)) return null;
    final Object? displayName = json['displayName'];
    if (displayName is! String || displayName.isEmpty) return null;
    final DshProviderApi? api = DshProviderApi.tryParse(json['api']);
    if (api == null) return null;
    final Object? baseUrl = json['baseURL'];
    if (baseUrl is! String) return null;
    final Uri? parsedUrl = Uri.tryParse(baseUrl);
    if (parsedUrl == null || !parsedUrl.hasScheme || parsedUrl.host.isEmpty) {
      return null;
    }
    final Object? keyEnv = json['apiKeyEnv'];
    if (keyEnv is! String || !isValidApiKeyEnv(keyEnv)) return null;

    final Object? rawModels = json['models'];
    final List<DshModelSpec> models;
    if (rawModels == null) {
      models = const <DshModelSpec>[];
    } else if (rawModels is List) {
      final List<DshModelSpec> parsed = <DshModelSpec>[];
      for (final Object? item in rawModels) {
        final DshModelSpec? spec = DshModelSpec.tryParse(item);
        if (spec == null) return null;
        parsed.add(spec);
      }
      models = parsed;
    } else {
      return null;
    }

    final Object? rawHeaders = json['headers'];
    final Map<String, String> headers;
    if (rawHeaders == null) {
      headers = const <String, String>{};
    } else if (rawHeaders is Map &&
        rawHeaders.entries.every(
          (MapEntry<Object?, Object?> e) => e.key is String && e.value is String,
        )) {
      headers = rawHeaders.map(
        (Object? k, Object? v) => MapEntry<String, String>(k! as String, v! as String),
      );
    } else {
      return null;
    }

    final Object? defaultWindow = json['defaultContextWindow'];
    if (defaultWindow != null && defaultWindow is! int) return null;
    final Object? defaultMax = json['defaultMaxTokens'];
    if (defaultMax != null && defaultMax is! int) return null;

    return DshProviderProfile(
      route: route,
      displayName: displayName,
      api: api,
      baseUrl: parsedUrl,
      apiKeyEnv: keyEnv,
      models: models,
      headers: headers,
      defaultContextWindow: defaultWindow as int? ?? defaultContextWindowFallback,
      defaultMaxTokens: defaultMax as int? ?? defaultMaxTokensFallback,
    );
  }
}
