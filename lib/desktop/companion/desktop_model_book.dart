part of 'desktop_model.dart';

typedef _Values = Map<String, Object?>;

// 展示名只属于目录。同名的模型仍按来源和完整标识区分。
_Values _publicModel(RouterModelConfig model, Map<String, String> labels) => {
  ...model.toJson(),
  'modelLabel': ?labels[model.defaultModelId],
};

/// 每个来源保留自己的模型和密钥。给手机和表单的投影从允许字段重建。
final class _Source {
  const _Source(
    this.id,
    this.api,
    this.key,
    this.models,
    this.revision, {
    this.magpie = false,
    this.labels = const {},
    this.manualIds = const {},
  });

  final String id;
  final DshProviderApi api;
  final String key;
  final List<RouterModelConfig> models;
  final int revision;
  final bool magpie;
  final Map<String, String> labels;
  final Set<String> manualIds;
  Uri get url => models.first.baseUrl;
  String get name => models.first.providerDisplayName;

  _Values public() => {
    'id': id,
    'name': name,
    'protocol': api.wire,
    'hasKey': key.isNotEmpty,
    'revision': revision,
    'models': [for (final m in models) _publicModel(m, labels)],
    if (manualIds.isNotEmpty) 'manualIds': manualIds.toList(),
    if (magpie) 'magpie': true,
  };

  factory _Source.decode(_Values data, String key) {
    final api = DshProviderApi.tryParse(data['protocol']);
    final models = <RouterModelConfig>[];
    final labels = <String, String>{};
    for (final raw in (data['models'] as List).cast<_Values>()) {
      final model = RouterModelConfig.tryParse(raw)!;
      models.add(model);
      final label = raw['modelLabel'] as String?;
      if (label != null) labels[model.defaultModelId] = label;
    }
    final manualIds =
        (data['manualIds'] as List?)?.cast<String>().toSet() ?? <String>{};
    final ids = models.map((m) => m.defaultModelId).toSet();
    if (api == null ||
        models.isEmpty ||
        !_validKey(key) ||
        models.any(
          (m) => m.baseUrl != models.first.baseUrl || !_validModel(m),
        ) ||
        (key.isEmpty && !_loopback(models.first.baseUrl)) ||
        ids.length != models.length ||
        !ids.containsAll(manualIds)) {
      throw const FormatException();
    }
    return _Source(
      data['id'] as String,
      api,
      key,
      models,
      data['revision'] as int,
      magpie: data['magpie'] == true,
      labels: labels,
      manualIds: manualIds,
    );
  }
}

bool _validModel(RouterModelConfig m) =>
    _baseUrl(m.baseUrl.toString()) == m.baseUrl &&
    m.defaultModelId.trim().isNotEmpty &&
    !m.mediaOnly &&
    !RegExp(r'[\x00-\x1f]').hasMatch(m.defaultModelId);

final class _Book {
  const _Book(
    this.sources,
    this.current,
    this.selected,
    this.version, {
    int? selectionVersion,
  }) : selectionVersion = selectionVersion ?? version;
  final int selectionVersion;
  final List<_Source> sources;
  final String? current;
  final RouterModelConfig? selected;
  final int version;

  _Source? source(String? id) => sources.where((s) => s.id == id).firstOrNull;
  _Source? get active => source(current);

  _Values view() => {
    'version': version,
    'current': current,
    'selected': selected == null
        ? null
        : _publicModel(selected!, active!.labels),
    'sources': [for (final s in sources) s.public()],
  };

  _Values encrypted() => {
    'selectionVersion': selectionVersion,
    'version': version,
    'current': current,
    'sources': [
      for (final s in sources)
        {...s.public(), if (s.id != current) 'secret': s.key},
    ],
  };

  List<_Source> replacing(_Source? old, _Source? updated) => [
    for (final item in sources)
      if (item.id != old?.id) item else ?updated,
    if (old == null && updated != null) updated,
  ];

  static Future<_Book> read(RouterSettings settings) async {
    final record = await settings.readModelLibrary();
    if (record == null) return const _Book([], null, null, 0);
    final m = record.config;
    final key = record.key;
    final data = record.library;
    if (m != null &&
        (!_validModel(m) ||
            key == null ||
            !_validKey(key) ||
            (key.isEmpty && !_loopback(m.baseUrl)))) {
      throw const FormatException();
    }
    if (data == null) {
      if (m == null || key == null) throw const FormatException();
      return _Book(
        [
          _Source(
            'legacy',
            m.protocol ?? DshProviderApi.openaiCompletions,
            key,
            [m],
            1,
          ),
        ],
        'legacy',
        m,
        1,
      );
    }
    final current = data['current'] as String?;
    final sources = [
      for (final s in (data['sources'] as List).cast<_Values>())
        _Source.decode(s, s['id'] == current ? key! : s['secret'] as String),
    ];
    final result = _Book(
      sources,
      current,
      m,
      data['version'] as int,
      selectionVersion: data['selectionVersion'] as int?,
    );
    final active = result.active;
    if (sources.map((s) => s.id).toSet().length != sources.length ||
        (m != null &&
            (active == null ||
                active.url != m.baseUrl ||
                !active.models.any(
                  (x) => x.defaultModelId == m.defaultModelId,
                )))) {
      throw const FormatException();
    }
    return result;
  }
}

class _ModelProblem implements Exception {
  const _ModelProblem(this.message);
  final String message;
}

const _stale = _ModelProblem('电脑上的选择已改变，请重新查看后再决定。');
const _invalid = _ModelProblem('请检查模型、地址和密钥。');
const _empty = _ModelProblem('未找到可用的对话模型。');

/// 同一来源按完整标识合并。目录已声明的能力和协议优先于手填项。
final class _Catalog {
  _Catalog(this.url, this.api, this.provider, this.magpie);

  final Uri url;
  final DshProviderApi api;
  final String provider;
  final bool magpie;
  final _items = <String, RouterModelConfig>{};
  final labels = <String, String>{};
  final manualIds = <String>{};
  final _excluded = <String>{};

  List<RouterModelConfig> get models => _items.values.toList();
  bool get isEmpty => _items.isEmpty;

  Future<void> discover(
    http.Client client,
    String key, {
    required bool requireComplete,
    required Duration timeout,
  }) async {
    const failed = _ModelProblem('获取模型失败，请检查服务地址、协议和凭据。');
    final CatalogParse result;
    try {
      final response = await client
          .get(
            UpstreamModelDiscovery.buildModelsUri(url),
            headers: {
              'Accept': 'application/json',
              'User-Agent': UpstreamModelDiscovery.defaultUserAgent,
              if (api == DshProviderApi.anthropicMessages) ...{
                'anthropic-version': '2023-06-01',
                if (key.isNotEmpty) 'x-api-key': key,
              } else if (key.isNotEmpty)
                'Authorization': 'Bearer $key',
            },
          )
          .timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) throw failed;
      // 有些目录同时返回内部 name 和对用户展示的 display_name。
      // 仅在桌面目录读取时调整优先级，能力与协议仍由共用解析器判断。
      final payload = jsonDecode(
        utf8.decode(response.bodyBytes),
        reviver: (_, value) {
          if (value is Map && value['display_name'] is String) {
            final label = (value['display_name'] as String).trim();
            if (label.isNotEmpty) value['name'] = label;
          }
          return value;
        },
      );
      result = UpstreamModelDiscovery.parseCatalog(payload);
    } on Object {
      throw failed;
    } finally {
      client.close();
    }
    if (requireComplete && result.skipped > 0) {
      throw const _ModelProblem('获取的模型目录不完整，请重新获取。');
    }
    // 同一网关明确支持选定协议时，按各模型声明的原生协议调用。未声明的行沿用选择。
    final declaredGateway = result.models.any(
      (m) => m.chatCapable && m.endpoints.contains(api),
    );
    for (final m in result.models) {
      final differentProtocol =
          m.endpoints.isNotEmpty && !m.endpoints.contains(api);
      if (!m.chatCapable ||
          (!magpie && !declaredGateway && differentProtocol)) {
        _excluded.add(m.id);
        continue;
      }
      final item = RouterModelConfig(
        providerDisplayName: provider,
        baseUrl: url,
        defaultModelId: m.id,
        contextWindow: m.contextWindow,
        maxOutputTokens: m.maxOutputTokens,
        supportedEfforts: m.supportedEfforts,
        reasoningEffort: m.effectiveEffort,
        imageInput: m.imageInput,
        outputModalities: m.outputModalities,
        supportsTools: m.supportsTools,
        protocol: differentProtocol ? m.endpoints.first : api,
      );
      if (!_validModel(item)) {
        if (requireComplete) throw const _ModelProblem('获取的模型目录不完整，请重新获取。');
        continue;
      }
      _items[m.id] = item;
      if (m.displayName != m.id) labels[m.id] = m.displayName;
    }
  }

  void retain(Set<String> ids) {
    _items.removeWhere((id, _) => !ids.contains(id));
    labels.removeWhere((id, _) => !ids.contains(id));
  }

  void includePrevious(_Source? previous) {
    if (previous == null) return;
    for (final m in previous.models) {
      _items[m.defaultModelId] = m.copyWith(providerDisplayName: provider);
    }
    labels.addAll(previous.labels);
    manualIds.addAll(previous.manualIds);
  }

  void addManual(
    Iterable<Object?> ids,
    _Source? previous, {
    required bool refresh,
  }) {
    final known = <String, RouterModelConfig>{
      if (previous != null && !refresh)
        for (final m in previous.models) m.defaultModelId: m,
    };
    for (final raw in ids) {
      if (raw is! String) throw _invalid;
      final id = raw.trim();
      if (_items.containsKey(id)) continue;
      final existing = known[id];
      if (_excluded.contains(id) || (magpie && existing == null)) {
        throw const _ModelProblem('请检查补录的模型是否支持此连接。');
      }
      final model =
          existing?.copyWith(providerDisplayName: provider) ??
          RouterModelConfig(
            providerDisplayName: provider,
            baseUrl: url,
            defaultModelId: id,
          );
      if (!_validModel(model)) throw _invalid;
      _items[id] = model;
      final label = previous?.labels[id];
      if (existing != null && label != null) labels[id] = label;
      if (existing == null || previous?.manualIds.contains(id) == true) {
        manualIds.add(id);
      }
    }
  }

  List<_Values> checkedModels() {
    if (_items.isEmpty) throw _empty;
    final rows = [for (final m in _items.values) _publicModel(m, labels)];
    if (utf8.encode(jsonEncode(rows)).length > 190 * 1024) {
      throw const _ModelProblem('目录太大，请手动填写要用的模型。');
    }
    return rows;
  }
}

/// 先读取和探测，再在短事务中复核来源及当前选择。不同来源的更新不会覆盖。
extension DesktopModelManager on DesktopModelAccess {
  Future<_Book> _book() => _Book.read(_settings());

  static final _writes = <String, Future<void>>{};
  Future<_Book> _commit(
    _Book Function(_Book) update,
    Future<void> Function()? check,
  ) {
    final operation = (_writes[_slot] ?? Future<void>.value()).then((_) async {
      RandomAccessFile? lock;
      try {
        if (_secrets is _WindowsSecrets) {
          final directory = WindowsPartnerLinkSecretStore.deviceDirectory();
          await directory.create(recursive: true);
          lock = await File('${directory.path}/$_slot.lock')
              .open(mode: FileMode.append);
          await lock.lock(FileLock.exclusive);
        }
        final next = update(await _book());
        await check?.call();
        if (!await _settings().writeModelLibrary(
          next.selected,
          next.active?.key,
          next.encrypted(),
        )) {
          throw const _ModelProblem('未能确认模型设置已保存。请重试，或重新打开检查设置。');
        }
        return next;
      } finally {
        await lock?.close();
      }
    });
    final tail = operation.then<void>((_) {}, onError: (Object _) {});
    _writes[_slot] = tail;
    return operation.whenComplete(() {
      if (identical(_writes[_slot], tail)) _writes.remove(_slot);
    });
  }

  Future<ModelValues> manage(
    ModelValues request, {
    Future<void> Function()? recheck,
    bool fromPhone = false,
  }) async {
    try {
      await recheck?.call();
      final book = await _book();
      final action = request['action'];
      if (action == 'read') {
        if (request['ifVersion'] == book.version) {
          return {'version': book.version, 'unchanged': true};
        }
        return book.view();
      }
      final sourceId = request['source'] as String?;
      final old = book.source(sourceId);
      if (sourceId != null &&
          (old == null || request['revision'] != old.revision)) {
        throw _stale;
      }
      if (action == 'select') {
        if (old == null) throw _invalid;
        final model = _pick(old.models, request);
        return (await _commit((latest) {
          _verify(latest, book, old, request);
          return _Book(latest.sources, old.id, model, latest.version + 1);
        }, recheck)).view();
      }
      final editingProvider = action == 'provider';
      if (editingProvider || action == 'removeProvider') {
        final version = request['version'];
        if (version is! int ||
            version < 0 ||
            version > book.version ||
            (old == null && request['revision'] != null) ||
            (old != null && request['revision'] is! int) ||
            (old != null &&
                book.current == old.id &&
                version < book.selectionVersion)) {
          throw _stale;
        }
        if (action == 'removeProvider') {
          if (old == null) throw _invalid;
          return (await _commit(
            (latest) => _changeProvider(latest, book, request, old, null),
            recheck,
          )).view();
        }
      } else if (!const {'fetch', 'save', 'test'}.contains(action)) {
        throw _invalid;
      }
      final url = _baseUrl(request['address'] as String? ?? '');
      final api = DshProviderApi.tryParse(request['protocol']);
      if (url == null || api == null || url.toString().length > 2048) {
        throw _invalid;
      }
      final connection = old != null && old.url == url && old.api == api
          ? old
          : null;
      final provided = request['key'] as String?;
      if (provided == null &&
          old?.key.isNotEmpty == true &&
          connection == null) {
        throw const _ModelProblem('服务或协议已变更，请重新授权。');
      }
      final key = provided ?? connection?.key ?? '';
      if (key.length > 8192 ||
          !_validKey(key) ||
          (key.isEmpty && !_loopback(url))) {
        throw _invalid;
      }
      final magpie =
          !fromPhone && request['magpie'] == true ||
          old?.magpie == true && old?.url == url;
      if (magpie && !_loopback(url)) throw _invalid;
      final name = (request['name'] as String?)?.trim();
      if (name != null && RegExp(r'[\x00-\x1f]').hasMatch(name)) {
        throw const _ModelProblem('请检查供应商名称。');
      }
      final provider = name != null && name.isNotEmpty
          ? name
          : connection?.name ?? (magpie ? 'Magpie' : url.host);
      final discover = action == 'fetch' || request['discover'] == true;
      final previous = connection?.magpie == magpie ? connection : null;
      final catalog = _Catalog(url, api, provider, magpie);
      if (discover) {
        await recheck?.call();
        await catalog.discover(
          _http(url, key),
          key,
          requireComplete: editingProvider || action == 'fetch',
          timeout: Duration(seconds: action == 'test' ? 4 : 10),
        );
        String? preferred;
        // 用户明确提供了此服务的密钥时，目录由服务授权。免密发现沿用本机可见范围。
        if (magpie && key.isEmpty) {
          final match = await _matchMagpie(url, catalog.models);
          catalog.retain(match.routes.values.toSet());
          preferred = match.preferredServiceId;
        }
        if (catalog.isEmpty) throw _empty;
        if (action == 'fetch') {
          return {'preferred': ?preferred, 'models': catalog.checkedModels()};
        }
      }

      if (editingProvider) {
        // 仅手填时提交整批标识。刷新时允许另附补录项，未传则沿用同一连接的补录。
        final ids = request['manualIds'];
        if (ids != null && ids is! List) throw _invalid;
        final Iterable<Object?> manual;
        if (ids is List) {
          manual = ids;
        } else if (discover && previous != null) {
          manual = previous.manualIds;
        } else {
          manual = const [];
        }
        catalog.addManual(manual, previous, refresh: discover);
      } else if (!discover) {
        catalog.includePrevious(previous);
        catalog.addManual([request['model']], previous, refresh: false);
      }
      if (discover || editingProvider) catalog.checkedModels();
      final models = catalog.models;
      if (action == 'test') {
        final selected = _pick(models, request);
        await recheck?.call();
        final cancel = ModelCancellation();
        try {
          final response = await _client(selected, key, api, probe: true)
              .complete(
                ModelRequest(
                  messages: const [ModelMessage.user('请只回答 OK。')],
                  cancellation: cancel,
                ),
              )
              .timeout(const Duration(seconds: 12));
          if (response.interrupted || response.content.trim().isEmpty) {
            throw _invalid;
          }
          return {'tested': true};
        } on Object {
          throw const _ModelProblem('对话测试失败，请核对凭据、协议和模型。');
        } finally {
          cancel.cancel();
        }
      }

      final updated = _Source(
        old?.id ?? const Uuid().v4(),
        api,
        key,
        models,
        (old?.revision ?? 0) + 1,
        magpie: magpie,
        labels: catalog.labels,
        manualIds: catalog.manualIds,
      );
      if (editingProvider) {
        return (await _commit(
          (latest) => _changeProvider(latest, book, request, old, updated),
          recheck,
        )).view();
      }
      final selected = _pick(models, request);
      return (await _commit((latest) {
        final saveOnly = request['saveOnly'] == true;
        if (saveOnly) {
          // 其他来源更新不影响本项。若此项已被另一端选中，则先请用户重新核对。
          if (old == null ||
              latest.current == old.id ||
              latest.source(old.id)?.revision != old.revision) {
            throw _stale;
          }
        } else {
          _verify(latest, book, old, request);
        }
        final entries = latest.replacing(old, updated);
        if (saveOnly) {
          return _Book(
            entries,
            latest.current,
            latest.selected,
            latest.version + 1,
            selectionVersion: latest.selectionVersion,
          );
        }
        return _Book(entries, updated.id, selected, latest.version + 1);
      }, recheck)).view();
    } on _ModelProblem catch (e) {
      return {'error': e.message};
    } on Object {
      return {'error': '无法确认电脑上的模型设置，请重新打开后检查。'};
    }
  }

  // 编辑供应商不接受请求里的模型或档位。提交时只从最新选择恢复原值，
  // 其余来源的修改与选择可并行进行。
  _Book _changeProvider(
    _Book latest,
    _Book prior,
    _Values request,
    _Source? old,
    _Source? updated,
  ) {
    if (old != null && latest.source(old.id)?.revision != old.revision) {
      throw _stale;
    }
    final entries = latest.replacing(old, updated);
    final version = latest.version + 1;
    if (old == null || (old.id != prior.current && old.id != latest.current)) {
      return _Book(
        entries,
        latest.current,
        latest.selected,
        version,
        selectionVersion: latest.selectionVersion,
      );
    }
    _verify(latest, prior, old, request);
    if (updated == null) return _Book(entries, null, null, version);
    final selected = latest.selected!;
    final effort = selected.reasoningEffort;
    final model = updated.models
        .where((m) => m.defaultModelId == selected.defaultModelId)
        .firstOrNull;
    // 旧单模型记录可能只存了已用档位。同一连接手工编辑仍可保留原值，
    // 刷新得到的新规格则只接受目录明确列出的档位。
    if (model == null ||
        (effort != null &&
            model.reasoningEffort != effort &&
            !model.supportedEfforts.contains(effort))) {
      throw const _ModelProblem('新目录缺少当前模型或推理档位，未保存。请先切换选择。');
    }
    return _Book(
      entries,
      updated.id,
      model.copyWith(
        reasoningEffort: effort,
        clearReasoningEffort: effort == null,
      ),
      version,
    );
  }

  RouterModelConfig _pick(List<RouterModelConfig> models, _Values request) {
    final model = models
        .where((m) => m.defaultModelId == request['model'])
        .firstOrNull;
    final effort = request['effort'] as String?;
    if (model == null ||
        (effort != null && !model.supportedEfforts.contains(effort))) {
      throw const _ModelProblem('模型或推理档位已不可用，请重新获取。');
    }
    if (request['automatic'] == true) {
      if (effort != null) throw _invalid;
      return model.copyWith(clearReasoningEffort: true);
    }
    return effort == null ? model : model.copyWith(reasoningEffort: effort);
  }

  void _verify(_Book latest, _Book prior, _Source? source, _Values request) {
    final expected = request['version'];
    if (latest.source(source?.id)?.revision != source?.revision ||
        latest.current != prior.current ||
        latest.selected != prior.selected ||
        expected is! int ||
        expected < latest.selectionVersion ||
        expected > prior.version) {
      throw _stale;
    }
  }
}
