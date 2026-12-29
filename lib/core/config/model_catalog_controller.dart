/// 全 App 共用的一份上游模型目录（后台刷新 + 页面读同一份）。
///
/// ## 一次刷新不改变选择
///
/// 刷新只更新目录，**绝不写回选择**。用户选过的模型只有在「整份目录都解析
/// 成功、且这条模型确实不在里面」时才被判为失效；空响应、超时、鉴权失败、
/// 分页没结束、有条目解析失败，全部不构成失效证据。判失效之后也只给一次
/// 「去选择」提示，不自动换模型。
///
/// ## 迟到请求不能污染新状态
///
/// 每次请求带三样东西一起比对：来源（渠道身份 + 服务地址）、配置修订号、
/// 请求序号。三者任一在返回时已经变了，这次结果就只当没发生过。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../bootstrap/edition_ports.dart';
import 'model_catalog_cache.dart';
import 'router_model_config.dart';
import 'router_settings.dart';
import 'upstream_model_discovery.dart';

/// 当前选择相对目录的结论。
enum SelectionAvailability {
  /// 还没有能下结论的目录（没刷新过、刷新失败、目录不完整）。
  unknown,

  /// 目录里确实有这条模型。
  available,

  /// 完整目录里确实没有这条模型——这是唯一可以提示用户重选的依据。
  unavailable,
}

/// 一条渠道的目录状态。
class ChannelCatalogState {
  const ChannelCatalogState({
    required this.route,
    required this.baseUrl,
    this.models = const <DiscoveredUpstreamModel>[],
    this.loading = false,
    this.errorMessage,
    this.complete = false,
    this.refreshedAtMs,
  });

  final String route;
  final Uri baseUrl;
  final List<DiscoveredUpstreamModel> models;
  final bool loading;
  final String? errorMessage;

  /// 这份目录是否完整（可以用来判失效）。
  final bool complete;
  final int? refreshedAtMs;

  bool get hasModels => models.isNotEmpty;

  DiscoveredUpstreamModel? byId(String modelId) {
    for (final DiscoveredUpstreamModel m in models) {
      if (m.id == modelId) return m;
    }
    return null;
  }

  ChannelCatalogState copyWith({
    List<DiscoveredUpstreamModel>? models,
    bool? loading,
    String? errorMessage,
    bool clearError = false,
    bool? complete,
    int? refreshedAtMs,
  }) => ChannelCatalogState(
    route: route,
    baseUrl: baseUrl,
    models: models ?? this.models,
    loading: loading ?? this.loading,
    errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    complete: complete ?? this.complete,
    refreshedAtMs: refreshedAtMs ?? this.refreshedAtMs,
  );
}

/// 目录与选择的唯一协调者。
class ModelCatalogController {
  ModelCatalogController({
    required this.settings,
    ModelCatalogCache? cache,
    UpstreamModelsDiscoverer? discoverer,
    Future<ModelCatalog?> Function()? catalogLoader,
    this.versionCodeProvider,
  }) : cache = cache ?? ModelCatalogCache(),
       discoverer = discoverer ?? _defaultDiscover,
       // ignore: prefer_initializing_formals
       _catalogLoader = catalogLoader {
    RouterSettings.addConfigChangeListener(_configChanged);
  }

  static ModelCatalogController? _shared;
  static ModelCatalogController? get instance => _shared;
  static void installForTest(ModelCatalogController? controller) =>
      _shared = controller;

  final RouterSettings settings;
  final ModelCatalogCache cache;
  final UpstreamModelsDiscoverer discoverer;
  final Future<ModelCatalog?> Function()? _catalogLoader;
  final int Function()? versionCodeProvider;

  /// 目录内容变化时自增（页面据此重画，不做业务判断）。
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  // null 是手填来源。授权渠道的 route 可以恰好叫 manual，不能借此覆盖手填目录。
  final _channels = <String?, ChannelCatalogState>{};
  final _requests = <String?, int>{};
  int _serial = 0;
  int _batch = 0;
  bool _disposed = false;
  String? _activeRoute;
  String? _scope = EditionPorts.owner?.catalogScope;

  Map<String, ChannelCatalogState> get channels {
    _syncAuthority();
    return Map.unmodifiable({
      'manual': ?_channels[null],
      for (final entry in _channels.entries)
        if (entry.key != null) entry.key!: entry.value,
    });
  }

  void _syncAuthority() {
    final next = EditionPorts.owner?.catalogScope;
    if (next == _scope) return;
    _scope = next;
    _channels.removeWhere((route, _) => route != null);
    notifySelectionChanged();
  }

  void _configChanged() {
    if (_disposed) return;
    _syncAuthority();
    _batch++;
    _requests.clear();
    _channels.remove(null);
    _channels.updateAll((_, value) => value.copyWith(loading: false));
    _activeRoute = null;
    notifySelectionChanged();
    revision.value++;
  }

  bool _bootRefreshed = false;

  /// 已经提示过的失效项（同一项只提示一次，直到它恢复或被重新选中）。
  String? _promptedFor;

  /// 最近一次判定失效的模型标识（供界面显示「这个模型已经不在目录里」）。
  String? _unavailableModelId;
  String? get unavailableModelId => _unavailableModelId;

  /// 选择仍在下线之外的问题：模型还在，但存着的强度不在上游声明的档位里。
  bool _effortStale = false;
  bool get effortStale => _effortStale;

  /// 「去选择」提示的投递口。生产由壳层接上 AppToast；测试可换成记录器。
  void Function()? onSelectionUnavailable;

  ChannelCatalogState? ownerChannelOf(String route) {
    _syncAuthority();
    return _channels[route];
  }

  ChannelCatalogState? get manualChannel => _channels[null];

  ChannelCatalogState? channelOf(String route) =>
      ownerChannelOf(route) ?? (route == 'manual' ? manualChannel : null);

  List<DiscoveredUpstreamModel> modelsOf(String route) =>
      channelOf(route)?.models ?? const <DiscoveredUpstreamModel>[];

  /// 冷启后的一次后台刷新。
  ///
  /// 每次进程启动只跑一次：首屏、会话切回、设置页进出都不再各拉一遍。
  /// 刷新只更新目录，不写选择；用户上次选的那条照常服务。
  Future<void> ensureBootRefresh() async {
    if (_bootRefreshed) return;
    _bootRefreshed = true;
    await refreshAll();
  }

  /// 拉取全部已配置渠道的目录，当前在用的那条排在最前。
  Future<void> refreshAll({String? preferRoute}) async {
    if (_disposed) return;
    final batch = ++_batch;
    final revision = RouterSettings.changeRevision.value;
    final start = _serial;
    bool current() =>
        !_disposed &&
        batch == _batch &&
        revision == RouterSettings.changeRevision.value;
    final source = await settings.readModelSource();
    if (!current()) return;
    // 手填连接独立于个人授权。临时无法读取个人目录也不能把个人密钥当手填发送。
    if (source.route == null &&
        source.config != null &&
        (_requests[null] ?? 0) <= start) {
      await refreshManual();
    }
    if (!current()) return;
    final catalog = await _loadCatalog();
    if (!current()) return;
    _syncAuthority();
    final channels = [...?catalog?.providers];
    final visible = {for (final channel in channels) channel.route};
    for (final route in _channels.keys.whereType<String>().toList()) {
      if (!current()) return;
      if (!visible.contains(route) && (_requests[route] ?? 0) <= start) {
        _remove(route);
      }
    }
    final preferred = preferRoute ?? source.route;
    final ordered = [
      ...channels.where((c) => c.route == preferred),
      ...channels.where((c) => c.route != preferred),
    ];
    for (final channel in ordered) {
      if (!current()) return;
      if ((_requests[channel.route] ?? 0) <= start) {
        await refreshChannel(channel.route);
      }
    }
  }

  Future<void> refreshChannel(String route) async {
    final owner = EditionPorts.owner;
    if (_disposed || owner == null) return;
    final current = _begin(route);
    final catalog = await _loadCatalog();
    if (!current()) return;
    final channel = _findChannel(catalog, route);
    final baseUrl = channel == null ? null : Uri.tryParse(channel.baseUrl);
    if (baseUrl == null || !baseUrl.hasScheme || baseUrl.host.isEmpty) {
      _remove(route);
      return;
    }
    await _refresh(
      route: route,
      baseUrl: baseUrl,
      current: current,
      request: () => owner.discoverChannel(
        route: route,
        baseUrl: baseUrl,
        discoverer: discoverer,
      ),
    );
  }

  Future<void> refreshManual() async {
    if (_disposed) return;
    final current = _begin(null);
    final access = await settings.readModelSource();
    if (!current()) return;
    final config = access.config;
    final key = access.apiKey;
    if (access.route != null || config == null || key == null || key.isEmpty) {
      _remove(null);
      return;
    }
    await _refresh(
      route: null,
      baseUrl: config.baseUrl,
      current: current,
      request: () => discoverer(
        baseUrl: config.baseUrl,
        apiKey: key,
        protocol: 'openai-completions',
      ),
    );
  }

  // 序号在第一次异步读取之前分配。不同渠道可同时刷新，不互相卡住。
  bool Function() _begin(String? route) {
    _syncAuthority();
    final seq = _requests[route] = ++_serial;
    final scope = _scope;
    final revision = RouterSettings.changeRevision.value;
    return () =>
        !_disposed &&
        _requests[route] == seq &&
        (route == null || scope == EditionPorts.owner?.catalogScope) &&
        RouterSettings.changeRevision.value == revision;
  }

  void _remove(String? route) {
    if (_channels.remove(route) != null) revision.value++;
  }

  Future<void> _refresh({
    required String? route,
    required Uri baseUrl,
    required bool Function() current,
    required Future<UpstreamDiscoveryResult?> Function() request,
  }) async {
    final old = _channels[route];
    final previous = old != null && old.baseUrl == baseUrl
        ? old
        : ChannelCatalogState(route: route ?? 'manual', baseUrl: baseUrl);
    _put(route, previous.copyWith(loading: true, clearError: true));
    if (!current()) return;
    UpstreamDiscoveryResult? result;
    try {
      result = await request();
    } catch (_) {
      result = const UpstreamDiscoveryResult(ok: false, errorMessage: '刷新失败');
    }
    if (!current()) return;
    if (result == null) {
      _remove(route);
      return;
    }
    if (!result.ok) {
      _put(
        route,
        previous.copyWith(
          loading: false,
          errorMessage: result.errorMessage ?? '刷新失败',
        ),
      );
      return;
    }
    final models = result.models
        .where((m) => m.chatCapable)
        .toList(growable: false);
    final complete =
        result.complete &&
        models.isNotEmpty &&
        models.length == result.models.length;
    _put(
      route,
      ChannelCatalogState(
        route: route ?? 'manual',
        baseUrl: baseUrl,
        models: List.unmodifiable(models),
        complete: complete,
        refreshedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (!current()) return;
    if (route != null) {
      await cache.write(
        route: route,
        baseUrl: baseUrl,
        models: models,
        complete: complete,
        versionCode: versionCodeProvider?.call() ?? 0,
        stillCurrent: current,
      );
    }
    if (current()) await _evaluateSelection(current);
  }

  Future<void> hydrateFromCache() async {
    if (_disposed) return;
    final revision = RouterSettings.changeRevision.value;
    final seq = _serial;
    final catalog = await _loadCatalog();
    _syncAuthority();
    final scope = _scope;
    bool current() =>
        !_disposed &&
        revision == RouterSettings.changeRevision.value &&
        scope == EditionPorts.owner?.catalogScope;
    if (!current()) return;
    final access = await settings.readModelSource();
    if (!current()) return;
    _activeRoute = access.route;
    for (final channel in catalog?.providers ?? const <ModelChannel>[]) {
      final url = Uri.tryParse(channel.baseUrl);
      final route = channel.route;
      if (url == null || !current()) continue;
      final cached = await cache.read(route: route, baseUrl: url);
      if (!current()) return;
      if (cached == null ||
          (_requests[route] ?? 0) > seq ||
          _channels[route]?.loading == true ||
          (_channels[route]?.refreshedAtMs ?? 0) >= cached.refreshedAtMs) {
        continue;
      }
      _put(
        route,
        ChannelCatalogState(
          route: route,
          baseUrl: url,
          models: cached.models,
          complete: cached.complete,
          refreshedAtMs: cached.refreshedAtMs,
        ),
      );
    }
  }

  Future<SelectionAvailability> _evaluateSelection(
    bool Function() current,
  ) async {
    final access = await settings.readModelSource();
    if (!current()) return SelectionAvailability.unknown;
    _activeRoute = access.route;
    final config = access.config;
    if (config == null || config.defaultModelId.isEmpty) {
      return SelectionAvailability.unknown;
    }
    final state = _stateFor(config.baseUrl);
    if (state == null || !state.complete) return SelectionAvailability.unknown;
    final DiscoveredUpstreamModel? live = state.byId(config.defaultModelId);
    if (live != null) {
      if (_unavailableModelId != null) {
        // 失效解除：撤销旧提示，下次再失效可以重新提示一次。
        _unavailableModelId = null;
        _promptedFor = null;
        revision.value = revision.value + 1;
      }
      // 模型还在，但存着的强度已经不在上游声明的档位里：同样要请用户重选，
      // 否则请求会带着一个上游不认的档位发出去，回一个看不懂的错误。
      final String? stored = config.reasoningEffort;
      final bool stale =
          stored != null &&
          stored.isNotEmpty &&
          live.supportedEfforts.isNotEmpty &&
          !live.supportedEfforts.contains(stored);
      if (stale != _effortStale) {
        _effortStale = stale;
        revision.value = revision.value + 1;
      }
      if (stale) {
        final String promptKey = '${state.route}|effort|$stored';
        if (_promptedFor != promptKey) {
          _promptedFor = promptKey;
          onSelectionUnavailable?.call();
        }
      }
      return SelectionAvailability.available;
    }
    _effortStale = false;
    _unavailableModelId = config.defaultModelId;
    final String promptKey = '${state.route}|${config.defaultModelId}';
    if (_promptedFor != promptKey) {
      _promptedFor = promptKey;
      onSelectionUnavailable?.call();
    }
    revision.value = revision.value + 1;
    return SelectionAvailability.unavailable;
  }

  /// 当前选择的可用性（同步读，界面直接用）。
  SelectionAvailability availabilityOf(RouterModelConfig? config) {
    if (config == null || config.defaultModelId.isEmpty) {
      return SelectionAvailability.unknown;
    }
    final ChannelCatalogState? state = _stateFor(config.baseUrl);
    if (state == null || !state.complete) return SelectionAvailability.unknown;
    return state.models.any(
          (DiscoveredUpstreamModel m) => m.id == config.defaultModelId,
        )
        ? SelectionAvailability.available
        : SelectionAvailability.unavailable;
  }

  /// 选择变化后调用：失效项一旦恢复就撤掉旧提示。
  void notifySelectionChanged() {
    _promptedFor = null;
    _unavailableModelId = null;
    _effortStale = false;
  }

  ChannelCatalogState? _stateFor(Uri baseUrl) {
    _syncAuthority();
    final state = _channels[_activeRoute];
    return state?.baseUrl == baseUrl ? state : null;
  }

  void _put(String? route, ChannelCatalogState state) {
    if (_disposed) return;
    _channels[route] = state;
    revision.value++;
  }

  Future<ModelCatalog?> _loadCatalog() async {
    final owner = EditionPorts.owner;
    if (owner == null) return null;
    final loader = _catalogLoader ?? owner.loadCatalog;
    try {
      return await loader();
    } catch (_) {
      return null;
    }
  }

  static ModelChannel? _findChannel(ModelCatalog? catalog, String route) {
    for (final ModelChannel channel
        in catalog?.providers ?? const <ModelChannel>[]) {
      if (channel.route == route) return channel;
    }
    return null;
  }

  static Future<UpstreamDiscoveryResult> _defaultDiscover({
    required Uri baseUrl,
    required String apiKey,
    String protocol = 'openai-completions',
  }) => UpstreamModelDiscovery.discover(
    baseUrl: baseUrl,
    apiKey: apiKey,
    protocol: protocol,
  );

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    RouterSettings.removeConfigChangeListener(_configChanged);
    _requests.clear();
    _channels.clear();
    revision.dispose();
  }
}
