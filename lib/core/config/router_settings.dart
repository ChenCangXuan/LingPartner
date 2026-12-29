/// 壳侧模型配置的持久化（契约 `01` §1.6.2）。
///
/// ## 与密钥分开存
///
/// 配置（供应商名 / baseUrl / 模型 id / 推理档位 / 上下文窗口 / 多模态标记）
/// 是**非敏感**信息，走 SharedPreferences 明文即可；`apiKey` 是敏感信息，
/// 走 [KeystoreSecretStore] 加密落盘。两者的存储介质不同是**契约要求**，
/// 不是实现偷懒：把密钥塞进配置对象会让它随 `toJson()` 进日志与导出包。
///
/// ## 为什么要有 [RouterSettings]
///
/// `RouterModelConfig` 是**值对象**（不可变、可序列化、无 IO）。加上「怎么读、
/// 怎么存、读取失败怎么办」之后就是 [RouterSettings]——它是一个**服务**，
/// 有存储、有默认值、有失败语义。把两者混在一起会让测试必须碰真实的
/// SharedPreferences。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show VoidCallback, ValueNotifier;
import 'package:shared_preferences/shared_preferences.dart';

import '../logging/app_logger.dart';

import 'package:dshpartner/bootstrap/edition_ports.dart';

import 'keystore_secret_store.dart' show KeystoreSecretStore;
import 'router_model_config.dart';
import 'router_secret_store.dart';

/// 配置的读写口（**唯一入口**）。
class RouterSettings {
  RouterSettings({
    required this.secrets,
    SharedPreferences? prefs,
    this.secretKey = 'router.apiKey',
  }) : _injected = prefs;

  /// 密钥存取（Keystore）。
  final RouterSecretStore secrets;

  /// 密钥在 store 里的键名。
  final String secretKey;

  final SharedPreferences? _injected;

  /// 配置在 SharedPreferences 里的键名。
  static const String kConfigKey = 'router.model.config';
  String get _pairKey => 'router.settings.atomic.v1.$secretKey';
  String get _directKey => 'router.settings.atomic.v1.direct.$secretKey';
  static const phoneRoute = 'phone.direct.local';

  /// The phone's explicitly entered key is never paired with a subsequent
  /// desktop catalog refresh. The original manual/profile record stays intact.
  static bool acceptsPhoneEndpoint(Uri base) =>
      base.scheme == 'https' &&
      base.host.isNotEmpty &&
      base.userInfo.isEmpty &&
      !base.hasQuery &&
      !base.hasFragment &&
      !{'localhost', '127.0.0.1', '::1', '0.0.0.0'}.contains(base.host);

  Future<bool> setPhoneDirect(RouterModelConfig config, String key) {
    final token = key.trim();
    if (!acceptsPhoneEndpoint(config.baseUrl) ||
        token.isEmpty ||
        token.length > 4096 ||
        config.defaultModelId.isEmpty ||
        RouterModelConfig.tryParse(config.toJson()) == null) {
      return Future.value(false);
    }
    return _replaceDirect(
      jsonEncode({'v': 1, 'config': config.toJson(), 'apiKey': token}),
    );
  }

  Future<bool> clearPhoneDirect() => _replaceDirect(null);

  Future<bool> _replaceDirect(String? next) {
    final current = beginModelSelection();
    return _serialize(() async {
      final previous = await secrets.read(_directKey);
      if (!current()) return false;
      try {
        if (next == null) {
          await secrets.delete(_directKey);
        } else {
          await secrets.write(_directKey, next);
        }
        if (await secrets.read(_directKey) != next || !current()) {
          throw StateError('unconfirmed');
        }
      } on Object {
        if (previous == null) {
          await secrets.delete(_directKey);
        } else {
          await secrets.write(_directKey, previous);
        }
        if (await secrets.read(_directKey) != previous) {
          throw StateError('手机连接状态需重新核实');
        }
        return false;
      }
      notifyConfigChanged();
      if (next != null && AppLogger.instance.isInitialized) {
        AppLogger.instance.i('model-selection saved', tag: LogTag.model);
      }
      return true;
    });
  }

  // 兼容旧接口在同一对象、同一次设置中先填密钥再填地址。
  // 单独从旧存储读到的密钥不具备这种来源证明。
  int? _newKeyRevision;
  static const _needsKey = 'requiresExplicitKey';
  static final _writes = <String, Future<void>>{};

  // 同一持久槽可能由多个页面或壳层对象使用。在探测之前登记意图，
  // 保持与写入队列相同的范围，不把选择绑定到某次构建出来的页面。
  static final _selections = <String, Object>{};

  bool Function() beginModelSelection() {
    final token = Object();
    _selections[secretKey] = token;
    return () => identical(_selections[secretKey], token);
  }

  Future<T> _serialize<T>(Future<T> Function() body) {
    final run = (_writes[secretKey] ?? Future<void>.value()).then(
      (_) => body(),
    );
    late final Future<void> tail;
    tail = run.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_writes[secretKey], tail)) _writes.remove(secretKey);
    });
    _writes[secretKey] = tail;
    return run;
  }

  Future<
    ({
      RouterModelConfig? config,
      String? apiKey,
      String? route,
      Map<String, Object?>? library,
    })?
  >
  _readPair() async {
    final payload = await secrets.read(_pairKey);
    if (payload == null) return null;
    final raw = jsonDecode(payload);
    if (raw is! Map || raw['v'] != 1) {
      throw StateError('Unreadable atomic model settings');
    }
    final config = RouterModelConfig.tryParse(raw['config']);
    final key = raw['apiKey'];
    final route = raw['profileRoute'];
    final library = raw['library'];
    if (key is! String? ||
        library is! Map<String, Object?>? ||
        (config == null &&
            (!raw.containsKey('config') || raw['config'] != null)) ||
        !_validPair(config, key, library)) {
      throw StateError('Unreadable atomic model settings');
    }
    if (route != null &&
        (route is! String || route.isEmpty || key != null || library != null)) {
      throw StateError('Unreadable profile reference');
    }
    return (
      config: config,
      apiKey: key,
      route: route as String?,
      library: library,
    );
  }

  // 只有带目录且明确未选来源的记录可以没有配置。这种记录不携带活动密钥，
  // 也不能当作从未配置过，回退到旧偏好或个人授权。
  static bool _validPair(
    RouterModelConfig? config,
    String? apiKey,
    Map<String, Object?>? library,
  ) {
    if (library == null) return config != null;
    if (!library.containsKey('current') || library['sources'] is! List) {
      return false;
    }
    if (library['current'] == null) return config == null && apiKey == null;
    return library['current'] is String && config != null && apiKey != null;
  }

  Future<bool> _putPair(
    RouterModelConfig? config,
    String? apiKey, {
    String? route,
    Map<String, Object?>? library,
    bool preservePrevious = true,
    bool selectionOnly = false,
    bool Function()? stillCurrent,
  }) async {
    if (!_validPair(config, apiKey, library)) return false;
    String? previous;
    bool attempted = false;
    try {
      if (preservePrevious) previous = await secrets.read(_pairKey);
      if (stillCurrent?.call() == false) return false;
      final value = jsonEncode({
        'v': 1,
        'config': config?.toJson(),
        'apiKey': apiKey,
        'profileRoute': ?route,
        'library': ?library,
      });
      attempted = true;
      await secrets.write(_pairKey, value);
      if (await secrets.read(_pairKey) != value ||
          stillCurrent?.call() == false) {
        throw StateError('Model settings mismatch');
      }
      // 桌面每次发起工作都会重读加密目录。正在使用旧选择的一轮仍要能完成，
      // 不能用手机本地配置的全局失效信号取消它。
      if (library == null) {
        _announceChange(selectionOnly: selectionOnly);
        if (config != null && AppLogger.instance.isInitialized) {
          AppLogger.instance.i('model-selection saved', tag: LogTag.model);
        }
      }
      return true;
    } catch (_) {
      if (attempted && preservePrevious) {
        // 写入可能已生效，只是回执丢失。复查只用于恢复旧值，绝不据此报成功。
        try {
          if (await secrets.read(_pairKey) == previous) return false;
        } catch (_) {
          // 暂时无法读取时仍尝试还原已经确认过的旧值。
        }
        try {
          if (previous == null) {
            await secrets.delete(_pairKey);
          } else {
            await secrets.write(_pairKey, previous);
          }
        } catch (_) {
          // 回滚也可能丢应答，下方仅确认旧值是否已经恢复。
        }
        try {
          if (await secrets.read(_pairKey) == previous) return false;
        } catch (_) {
          // 不传播底层异常中的存储细节。
        }
        throw StateError('无法确认模型配置，请解锁后检查');
      }
      return false;
    }
  }

  /// 桌面把来源、凭据和当前选择写入同一份受保护记录。旧的单模型记录没有
  /// library，仍按原选项读取。此返回值仅供设备侧凭据管理，不能直接转发。
  Future<
    ({RouterModelConfig? config, String? key, Map<String, Object?>? library})?
  >
  readModelLibrary() => _serialize(() async {
    final pair = await _readPair();
    if (pair == null) return null;
    if (pair.route != null || (pair.config != null && pair.apiKey == null)) {
      throw const FormatException();
    }
    return (config: pair.config, key: pair.apiKey, library: pair.library);
  });

  Future<bool> writeModelLibrary(
    RouterModelConfig? config,
    String? key,
    Map<String, Object?> library,
  ) => _serialize(() => _putPair(config, key, library: library));

  /// One device-side encrypted record, one durable change, one notification.
  /// Legacy prefs/key are untouched and cannot leak to the new endpoint.
  Future<bool> writeModelAccess(RouterModelConfig config, String apiKey) {
    // 显式传入的完整记录逐笔串行。原生原子替换的拒绝不能再用热缓存确认。
    return _serialize(
      () => _putPair(
        config,
        apiKey,
        preservePrevious: secrets is! KeystoreSecretStore,
      ),
    );
  }

  /// Callers that invoke a provider must take the URL and key from this one
  /// snapshot, even when another user action switches channels concurrently.
  Future<({RouterModelConfig? config, String? apiKey})>
  readModelAccess() async {
    final source = await readModelSource();
    return (config: source.config, apiKey: source.apiKey);
  }

  /// 地址相同也可能是手填或不同授权渠道，来源和连接信息必须一起读取。
  Future<({RouterModelConfig? config, String? apiKey, String? route})>
  readModelSource() => _serialize(() async {
    final revision = changeRevision.value;
    final selected = await _readModelSource();
    if (revision == changeRevision.value) {
      _observedModel = selected.config?.defaultModelId;
    }
    return selected;
  });

  // Comparison only. Request routing never consults this transient observation.
  // Forget it on every configuration change. Never retain a credential or URL.
  static String? _observedModel;
  static void recordModelUse(
    int revision,
    String? model, {
    bool explicit = false,
    bool displayed = false,
  }) {
    final expected = _observedModel;
    if (!AppLogger.instance.isInitialized ||
        expected == null ||
        model == null ||
        revision != changeRevision.value) {
      return;
    }
    final stage = displayed ? 'displayed' : 'request';
    final result = model == expected
        ? 'match'
        : explicit
        ? 'override'
        : 'mismatch';
    AppLogger.instance.i('model-selection $stage $result', tag: LogTag.model);
  }

  // 写入有回读确认和回滚阶段。外部读必须排在它们之后，不能取到临时记录。
  Future<({RouterModelConfig? config, String? apiKey, String? route})>
  _readModelSource() async {
    final direct = await secrets.read(_directKey);
    if (direct != null) {
      final decoded = jsonDecode(direct);
      final cfg = decoded is Map && decoded['v'] == 1
          ? RouterModelConfig.tryParse(decoded['config'])
          : null;
      final key = decoded is Map ? decoded['apiKey'] : null;
      if (cfg == null ||
          key is! String ||
          key.trim().isEmpty ||
          !acceptsPhoneEndpoint(cfg.baseUrl)) {
        throw StateError('手机直连配置无法读取');
      }
      return (config: cfg, apiKey: key, route: phoneRoute);
    }
    final pair = await _readPair();
    if (pair != null) {
      if (pair.route == null) {
        return (config: pair.config, apiKey: pair.apiKey, route: null);
      }
      final active = await EditionPorts.owner?.fallbackModel(
        route: pair.route,
        selection: pair.config,
        recoverReference: true,
      );
      return (
        config: active?.config,
        apiKey: active?.apiKey,
        route: active?.route,
      );
    }
    final legacy = await _readLegacy();
    final oldConfig = legacy.config;
    final oldKey = legacy.bound || oldConfig == null
        ? await secrets.read(secretKey)
        : null;
    if (oldConfig != null ||
        oldKey != null ||
        !EditionPorts.personal ||
        (await _prefs()).containsKey(kConfigKey)) {
      return (
        config: oldConfig,
        apiKey: legacy.bound ? oldKey : null,
        route: null,
      );
    }
    return EditionPorts.owner!.fallbackModel();
  }

  /// 个人渠道仅保存来源及模型，二维码轮换或移除后不留下第二份密钥。
  Future<bool> writeProfileSelection(
    RouterModelConfig config,
    ModelChannel provider, {
    bool Function()? stillCurrent,
  }) {
    final latest = stillCurrent ?? beginModelSelection();
    final revision = changeRevision.value;
    bool current() => latest() && revision == changeRevision.value;
    return _serialize(() async {
      if (!current()) return false;
      final owner = EditionPorts.owner;
      if (owner == null || Uri.tryParse(provider.baseUrl) != config.baseUrl) {
        return false;
      }
      final access = await owner.fallbackModel(
        route: provider.route,
        selection: config,
      );
      if (access.apiKey == null || access.apiKey!.isEmpty) return false;
      return _putPair(
        config,
        null,
        route: provider.route,
        selectionOnly: true,
        stillCurrent: current,
      );
    });
  }

  Future<String?> readApiKeyFor(Uri endpoint) async {
    final revision = changeRevision.value;
    final access = await readModelAccess();
    if (access.config?.baseUrl != endpoint ||
        revision != changeRevision.value) {
      return null;
    }
    return access.apiKey;
  }

  /// 从手填连接自己的目录选择，只沿用当前同一连接的凭据。
  Future<bool> selectManualModel(RouterModelConfig config, int revision) {
    if (changeRevision.value != revision) return Future.value(false);
    final latest = beginModelSelection();
    bool current() => latest() && changeRevision.value == revision;
    return _serialize(() async {
      if (!current()) return false;
      final access = await _readModelSource();
      if (!current() ||
          access.route != null ||
          access.config?.baseUrl != config.baseUrl ||
          access.apiKey?.isNotEmpty != true) {
        return false;
      }
      return _putPair(
        config,
        access.apiKey,
        selectionOnly: true,
        stillCurrent: current,
      );
    });
  }

  Future<bool> saveManual(RouterModelConfig config, String plaintext) {
    if (plaintext.trim().isEmpty) return writeConfig(config);
    final current = beginModelSelection();
    return _serialize(() => _putPair(config, plaintext, stillCurrent: current));
  }

  /// 进程级热更新通知修订号（写配置 / 写删密钥成功后自增）。
  static final ValueNotifier<int> changeRevision = ValueNotifier<int>(0);

  static void addConfigChangeListener(VoidCallback listener) =>
      changeRevision.addListener(listener);

  static void removeConfigChangeListener(VoidCallback listener) =>
      changeRevision.removeListener(listener);

  // 仅区分在途回复能否等到完成。两类变动都增加修订号，
  // 已过期的模型客户端始终不能发起新请求。
  static int? _selectionRevision;
  static bool get lastChangeWasSelection =>
      _selectionRevision == changeRevision.value;

  static void notifyConfigChanged() => _announceChange(selectionOnly: false);

  static void _announceChange({required bool selectionOnly}) {
    _observedModel = null;
    final next = changeRevision.value + 1;
    _selectionRevision = selectionOnly ? next : null;
    changeRevision.value = next;
  }

  Future<SharedPreferences> _prefs() async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读配置。**没配过返回 null**（不是返回一套假配置）。
  ///
  /// 为什么不能返回默认值：一套编出来的默认 baseUrl + 空 modelId 会让
  /// `RouterService` 构造成功、请求时才炸，用户看到的是「发了消息没回复」。
  /// 返回 null 让上层能明确说「还没配置」。
  ///
  /// **先确保 DevPack 资产已加载**：`DevModelChannel` 的配置是异步从资产读的，
  /// 而本方法可能在用户点「写入模型通道」之前就被启动期与对话页调用。
  /// 不先 `ensureLoaded()`，下面的回落在冷启第一轮恒为 false。
  Future<RouterModelConfig?> readConfig() async =>
      (await readModelAccess()).config;

  Future<RouterModelConfig?> readUserConfig() => _serialize(() async {
    final pair = await _readPair();
    if (pair == null) return (await _readLegacy()).config;
    return pair.route == null ? pair.config : (await _readModelSource()).config;
  });

  Future<({RouterModelConfig? config, bool bound})> _readLegacy() async {
    const empty = (config: null, bound: false);
    try {
      final prefs = await _prefs();
      final raw = prefs.getString(kConfigKey);
      if (raw == null || raw.isEmpty) return empty;
      final decoded = jsonDecode(raw);
      final config = RouterModelConfig.tryParse(decoded);
      if (config == null || decoded is! Map) return empty;
      return (config: config, bound: decoded[_needsKey] != true);
    } catch (error) {
      // 坏 JSON 当作「没配过」：用户重填一次即可，不该让设置页崩。
      AppLogger.instance.w(
        '模型配置解析失败 type=${error.runtimeType}',
        tag: LogTag.model,
      );
      return empty;
    }
  }

  /// 写配置（覆盖）并广播全链路热更新。
  Future<bool> writeConfig(RouterModelConfig config) {
    final latest = beginModelSelection();
    final revision = changeRevision.value;
    bool current() => latest() && revision == changeRevision.value;
    return _serialize(() => _writeConfig(config, current));
  }

  Future<bool> _writeConfig(
    RouterModelConfig config,
    bool Function() current,
  ) async {
    if (!current()) return false;
    try {
      final selected = await _readPair();
      if (selected != null) {
        final previousConfig = selected.config;
        if (previousConfig == null) return false;
        if (selected.route != null) {
          // Late device authorization may have replaced the paired catalog.
          // Save a reference to the effective channel, never a copy of its key.
          final active = await EditionPorts.owner?.fallbackModel(
            route: selected.route,
            selection: selected.config,
            recoverReference: true,
          );
          if (active?.config?.baseUrl == config.baseUrl &&
              active?.route != null) {
            return await _putPair(
              config,
              null,
              route: active!.route,
              stillCurrent: current,
            );
          }
          if (config.baseUrl == previousConfig.baseUrl) return false;
        }
        return await _putPair(
          config,
          config.baseUrl == previousConfig.baseUrl ? selected.apiKey : null,
          stillCurrent: current,
        );
      }
      final legacy = await _readLegacy();
      final prior = legacy.config;
      final prefs = await _prefs();
      final entered = _newKeyRevision == changeRevision.value;
      if (prior == null &&
          !entered &&
          EditionPorts.personal &&
          !prefs.containsKey(kConfigKey) &&
          await secrets.read(secretKey) == null) {
        final owner = EditionPorts.owner!;
        final fallback = await owner.fallbackModel();
        final route = fallback.route;
        if (fallback.config?.baseUrl == config.baseUrl && route != null) {
          return await _putPair(
            config,
            null,
            route: route,
            stillCurrent: current,
          );
        }
      }
      if (prior != null && prior.baseUrl != config.baseUrl) {
        return await _putPair(config, null, stillCurrent: current);
      }
      // 未知来源的旧密钥不能在下一次解锁后自动配给这个地址。
      final needsKey = prior == null ? !entered : !legacy.bound;
      if (!current()) return false;
      final previous = prefs.get(kConfigKey);
      if (previous != null && previous is! String) {
        return await _putPair(config, null, stillCurrent: current);
      }
      final bool ok = await prefs.setString(
        kConfigKey,
        jsonEncode({...config.toJson(), if (needsKey) _needsKey: true}),
      );
      if (!ok || !current()) {
        if (previous is String) {
          await prefs.setString(kConfigKey, previous);
        } else {
          await prefs.remove(kConfigKey);
        }
        return false;
      }
      notifyConfigChanged();
      return true;
    } catch (error) {
      AppLogger.instance.w(
        '模型配置写入失败 type=${error.runtimeType}',
        tag: LogTag.model,
      );
      return false;
    }
  }

  /// 读密钥（没配过返回 null）。
  ///
  /// **DevPack 通道回落**：否则「有内置配置但没有 key」会让装配器判
  /// `not-configured`，回落就形同虚设。判定顺序与 [readConfig] 一致：
  /// 用户配过就用用户的，没配过才用 DevPack 通道。
  ///
  /// 与 [readConfig] 同样先加载资产：冷启第一次装配时用户尚未点
  /// 「写入模型通道」，`DevModelChannel` 的进程内缓存还是空的。
  Future<String?> readApiKey() async => (await readModelAccess()).apiKey;

  Future<String?> readUserApiKey() => _serialize(() async {
    final selected = await _readPair();
    if (selected != null) {
      if (selected.route == null) return selected.apiKey;
      return (await EditionPorts.owner?.fallbackModel(
        route: selected.route,
        selection: selected.config,
      ))?.apiKey;
    }
    return (await _readLegacy()).bound ? await secrets.read(secretKey) : null;
  });

  Future<void> writeApiKey(String plaintext) {
    _selections.remove(secretKey);
    return _serialize(() async {
      final pair = await _readPair();
      if (pair != null) {
        if (!await _putPair(pair.config, plaintext)) {
          throw StateError('Cannot save model credentials');
        }
        return;
      }
      final prefs = await _prefs();
      final legacy = await _readLegacy();
      await secrets.write(secretKey, plaintext);
      if (await secrets.read(secretKey) != plaintext) {
        throw StateError('Cannot confirm model credentials');
      }
      if (legacy.config != null &&
          !legacy.bound &&
          !await prefs.setString(
            kConfigKey,
            jsonEncode(legacy.config!.toJson()),
          )) {
        throw StateError('Cannot bind model credentials');
      }
      _newKeyRevision = !prefs.containsKey(kConfigKey)
          ? changeRevision.value + 1
          : null;
      notifyConfigChanged();
    });
  }

  Future<void> clearApiKey() {
    // 撤回立即作废尚未确认的选择，不能先让它替换要移除的连接。
    _selections.remove(secretKey);
    return _serialize(() async {
      final pair = await _readPair();
      if (pair != null) {
        if (!await _putPair(pair.config, null)) {
          throw StateError('Cannot clear model credentials');
        }
        return;
      }
      await secrets.delete(secretKey);
      notifyConfigChanged();
    });
  }

  /// 是否已配置到「能发请求」的程度：有端点、有模型 id、有非空密钥。
  ///
  /// **不含 `multimodal`**：能聊天与能当伙伴底座是两件事（§1.6.2 的准入条件
  /// 约束的是后者）。禁止多模态模型当底座不意味着不能先用它对话。
  Future<bool> isReady() async {
    final access = await readModelAccess();
    return (access.config?.defaultModelId.isNotEmpty ?? false) &&
        (access.apiKey?.isNotEmpty ?? false);
  }
}
