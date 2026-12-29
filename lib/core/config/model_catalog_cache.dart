/// 手机私有的上游目录缓存（只存必要的模型标识、能力与刷新状态）。
///
/// ## 为什么必须落盘
///
/// 修前「发现到的模型」只存在设置页的 State 里：退出页面就没了，冷启第一屏
/// 只能拿静态兜底，用户看到的下拉与实际可用目录经常对不上。旧版把目录只放
/// 内存，等于每次重启都退回「首项」。
///
/// ## 存什么、不存什么
///
/// 只存模型标识、能力、上下文与输出上限、刷新时间与完整性结论。**不存密钥、
/// 不存请求正文、不存原始响应**——缓存不是凭据的第二个副本，泄露它也不该
/// 泄露任何能发请求的东西。缓存按「渠道身份 + 服务地址」分键，跨账号不复用。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../../bootstrap/edition_ports.dart';
import 'upstream_model_discovery.dart';

/// 一次缓存的目录快照。
class CachedModelCatalog {
  const CachedModelCatalog({
    required this.models,
    required this.refreshedAtMs,
    required this.complete,
    this.versionCode = 0,
  });

  final List<DiscoveredUpstreamModel> models;
  final int refreshedAtMs;

  /// 上次拿到的目录是否完整（见 [CatalogParse.complete]）。
  final bool complete;

  /// 写入这份缓存时的应用构建号。
  ///
  /// 只作记录，不参与判定：刷新策略是「每次进程启动刷一次」，与构建号无关；
  /// 存下来是为了排查时能说清这份目录是哪个版本写进去的。
  final int versionCode;

  bool has(String modelId) {
    for (final DiscoveredUpstreamModel m in models) {
      if (m.id == modelId) return true;
    }
    return false;
  }

  DiscoveredUpstreamModel? byId(String modelId) {
    for (final DiscoveredUpstreamModel m in models) {
      if (m.id == modelId) return m;
    }
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'v': 1,
    'at': refreshedAtMs,
    'complete': complete,
    'build': versionCode,
    'models': <Object?>[
      for (final DiscoveredUpstreamModel m in models)
        <String, Object?>{
          'id': m.id,
          'name': m.displayName,
          if (m.contextWindow != null) 'ctx': m.contextWindow,
          if (m.maxOutputTokens != null) 'out': m.maxOutputTokens,
          'image': m.imageInput.name,
          'output': m.outputModalities,
          if (m.supportsReasoning) 'reasoning': true,
          if (m.supportedEfforts.isNotEmpty) 'efforts': m.supportedEfforts,
          if (m.defaultEffort != null) 'defaultEffort': m.defaultEffort,
        },
    ],
  };

  static CachedModelCatalog? tryParse(Object? json) {
    if (json is! Map || json['v'] != 1) return null;
    final Object? rawModels = json['models'];
    final Object? at = json['at'];
    if (rawModels is! List || at is! int || at <= 0) return null;
    final List<DiscoveredUpstreamModel> models = <DiscoveredUpstreamModel>[];
    for (final Object? item in rawModels) {
      if (item is! Map) continue;
      final Object? id = item['id'];
      if (id is! String || id.isEmpty) continue;
      final Object? output = item['output'];
      final Object? efforts = item['efforts'];
      models.add(
        DiscoveredUpstreamModel(
          id: id,
          displayName: item['name'] is String && (item['name'] as String).isNotEmpty
              ? item['name'] as String
              : id,
          contextWindow: item['ctx'] is int ? item['ctx'] as int : null,
          maxOutputTokens: item['out'] is int ? item['out'] as int : null,
          imageInput: ImageInputSupport.tryParse(item['image']) ??
              ImageInputSupport.unknown,
          outputModalities:
              output is List && output.every((Object? e) => e is String)
                  ? List<String>.unmodifiable(output.cast<String>())
                  : const <String>['text'],
          supportsReasoning: item['reasoning'] == true,
          supportedEfforts:
              efforts is List && efforts.every((Object? e) => e is String)
                  ? List<String>.unmodifiable(efforts.cast<String>())
                  : const <String>[],
          defaultEffort: item['defaultEffort'] is String
              ? item['defaultEffort'] as String
              : null,
        ),
      );
    }
    if (models.isEmpty) return null;
    return CachedModelCatalog(
      models: List<DiscoveredUpstreamModel>.unmodifiable(models),
      refreshedAtMs: at,
      complete: json['complete'] == true,
      versionCode: json['build'] is int ? json['build'] as int : 0,
    );
  }
}

/// 目录缓存的读写口。
class ModelCatalogCache {
  ModelCatalogCache({SharedPreferences? prefs}) : _injected = prefs;

  static const String keyPrefix = 'model.catalog.v1.';
  static String get _scope => EditionPorts.owner?.catalogScope ?? 'community';
  final SharedPreferences? _injected;

  Future<SharedPreferences> _prefs() async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 缓存键：渠道身份 + 服务地址（含路径）。
  ///
  /// 地址含路径是刻意的：同一个域名下的 `/v1` 与 `/proxy/v1` 可能是两套
  /// 目录，混用会让用户看到不属于这个地址的模型。
  static String keyFor({required String route, required Uri baseUrl}) {
    final String raw = baseUrl.toString().trim();
    final String trimmed =
        raw.endsWith('/') ? raw.substring(0, raw.length - 1) : raw;
    final String seed = '$route|$trimmed';
    // 不引第三方依赖：稳定短哈希即可，键本身不需要可逆。
    int hash = 0x811c9dc5;
    for (final int unit in utf8.encode(seed)) {
      hash = (hash ^ unit) & 0xffffffff;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return '$keyPrefix${hash.toRadixString(16).padLeft(8, '0')}';
  }

  Future<CachedModelCatalog?> read({
    required String route,
    required Uri baseUrl,
  }) async {
    final scope = _scope;
    try {
      final prefs = await _prefs();
      final String? raw = prefs.getString(
        keyFor(route: route, baseUrl: baseUrl),
      );
      if (raw == null || raw.isEmpty || scope != _scope) return null;
      final payload = jsonDecode(raw);
      if (payload is! Map || payload['scope'] != scope) return null;
      return CachedModelCatalog.tryParse(payload);
    } catch (_) {
      return null;
    }
  }

  Future<bool> write({
    required String route,
    required Uri baseUrl,
    required List<DiscoveredUpstreamModel> models,
    required bool complete,
    required int versionCode,
    int? nowMs,
    bool Function()? stillCurrent,
  }) async {
    if (models.isEmpty) return false;
    final scope = _scope;
    try {
      final prefs = await _prefs();
      if (scope != _scope || stillCurrent?.call() == false) return false;
      final CachedModelCatalog snapshot = CachedModelCatalog(
        models: List<DiscoveredUpstreamModel>.unmodifiable(models),
        refreshedAtMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
        complete: complete,
        versionCode: versionCode,
      );
      return await prefs.setString(
        keyFor(route: route, baseUrl: baseUrl),
        jsonEncode({...snapshot.toJson(), 'scope': scope}),
      );
    } catch (_) {
      return false;
    }
  }

  /// 清掉全部缓存（个人配置被移除、社区版隔离检查用）。
  Future<void> clear() async {
    try {
      final prefs = await _prefs();
      for (final String key in prefs.getKeys().toList()) {
        if (key.startsWith(keyPrefix)) await prefs.remove(key);
      }
    } catch (_) {}
  }
}
