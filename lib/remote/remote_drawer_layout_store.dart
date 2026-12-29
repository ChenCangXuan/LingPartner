/// 远控抽屉工作区布局存储（波次 B，方案 §4.1）。
///
/// 单键 [RemoteDrawerLayoutStore.kKey]，内层按 hostId 分 map，每个 hostId 只存两样
/// 东西：`order`（用户拖过的显式顺序）与 `collapsed`（被收起的工作区 id）。
///
/// 三条设计口径：
/// 1. **读一律容错**：键缺失、JSON 损坏、字段类型不对都落到空态——抽屉会在 7 个没调
///    `SharedPreferences.setMockInitialValues` 的既有用例里被 pump，`getInstance()`
///    会抛 `MissingPluginException`，不吞就直接判红。
/// 2. **写整份覆盖**：损坏的 JSON 由下一次写自愈；`workspaceId` 为空的兜底桶永不写入。
/// 3. **写队列串行**：连点折叠/展开时后一次写必须等前一次落盘，避免互相覆盖。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 单台电脑的抽屉布局：顺序 + 收起集合。
///
/// `order` 为空表示「没拖过，走系统默认排序」，`collapsed` 为空表示全部展开；
/// 存量用户升级后不写任何东西，行为与升级前完全一致。
@immutable
class RemoteDrawerLayout {
  const RemoteDrawerLayout({
    this.order = const <String>[],
    this.collapsed = const <String>[],
  });

  /// 空态。
  static const RemoteDrawerLayout empty = RemoteDrawerLayout();

  /// 用户拖过的显式顺序；只覆盖「非活跃、非兜底桶」那一段。
  final List<String> order;

  /// 用户收起的工作区 id；未列出的都是展开。
  final List<String> collapsed;

  bool get isEmpty => order.isEmpty && collapsed.isEmpty;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is RemoteDrawerLayout &&
        listEquals(other.order, order) &&
        listEquals(other.collapsed, collapsed);
  }

  @override
  int get hashCode => Object.hash(Object.hashAll(order), Object.hashAll(collapsed));
}

/// 抽屉布局的持久化层：只负责「按电脑读写 order 与 collapsed」，不排序、不渲染。
class RemoteDrawerLayoutStore {
  RemoteDrawerLayoutStore({SharedPreferences? prefs}) : _injected = prefs;

  /// 单键 + 内层 hostId map（与 `remote.unread.watermark.v1` 同构，避免主机多了键膨胀）。
  static const String kKey = 'remote.drawer.workspaceLayout.v1';

  final SharedPreferences? _injected;

  /// 写队列：前一次 `await` 完再写下一次，连点不丢也不互相覆盖。
  Future<void> _queue = Future<void>.value();

  int _queuedWrites = 0;

  /// 落盘修订号：任意实例每成功写完一次就自增，进程内全局共享。
  ///
  /// 必须全局而不是按实例记：工作区管理页与抽屉各自 `new` 自己的 store，
  /// 按实例记的话抽屉永远看不到管理页「恢复默认顺序」那一次写。
  static int _revision = 0;

  /// 当前修订号；抽屉内存态靠它发现「持久层被别的写入方改过」。
  int get revision => _revision;

  /// 已排入写队列的次数（含失败与空 id 的早退）。
  ///
  /// 供测试断言「这条路径一次都没写」——例如总览态进出与取消不得触碰持久层；
  /// `scripts/check_no_source_grep_tests.py` 禁止用读源码字符串的方式断言这类事实。
  @visibleForTesting
  int get queuedWriteCount => _queuedWrites;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读指定电脑的布局；从未写过、读不到、内容损坏一律返回空态。
  Future<RemoteDrawerLayout> read(String hostId) async {
    if (hostId.isEmpty) return RemoteDrawerLayout.empty;
    try {
      final Map<String, RemoteDrawerLayout> all = await _readAll();
      return all[hostId] ?? RemoteDrawerLayout.empty;
    } on Object {
      return RemoteDrawerLayout.empty;
    }
  }

  /// 写入显式顺序（`collapsed` 原样保留）。
  Future<void> writeOrder(String hostId, List<String> order) => _mutate(
    hostId,
    (RemoteDrawerLayout current) =>
        RemoteDrawerLayout(order: order, collapsed: current.collapsed),
  );

  /// 写入收起集合（`order` 原样保留）。
  Future<void> writeCollapsed(String hostId, Iterable<String> collapsed) => _mutate(
    hostId,
    (RemoteDrawerLayout current) =>
        RemoteDrawerLayout(order: current.order, collapsed: collapsed.toList()),
  );

  /// 恢复默认顺序：只清 `order`，收起集合不动。
  Future<void> resetOrder(String hostId) => _mutate(
    hostId,
    (RemoteDrawerLayout current) => RemoteDrawerLayout(
      order: const <String>[],
      collapsed: current.collapsed,
    ),
  );

  /// 惰性清理：把当前清单里已不存在的工作区 id 从两个字段里剔掉。
  ///
  /// 只在调用方确实读到真实工作区清单时调用（清单降级为空时清理会把用户整理好的
  /// 顺序与收起态一次清空）。
  Future<void> prune(String hostId, Set<String> existingWorkspaceIds) {
    if (hostId.isEmpty) return Future<void>.value();
    return _mutate(hostId, (RemoteDrawerLayout current) {
      final List<String> order = <String>[
        for (final String id in current.order)
          if (existingWorkspaceIds.contains(id)) id,
      ];
      final List<String> collapsed = <String>[
        for (final String id in current.collapsed)
          if (existingWorkspaceIds.contains(id)) id,
      ];
      return RemoteDrawerLayout(order: order, collapsed: collapsed);
    });
  }

  /// 等排队的写全部落盘（测试与 dispose 前用）。
  Future<void> flush() => _queue;

  Future<Map<String, RemoteDrawerLayout>> _readAll() async {
    final SharedPreferences prefs = await _prefs;
    return decode(prefs.getString(kKey));
  }

  /// 损坏 JSON 一律当空态：单条损坏只跳过该主机，整份损坏则整份当空。
  @visibleForTesting
  static Map<String, RemoteDrawerLayout> decode(String? raw) {
    if (raw == null || raw.isEmpty) return const <String, RemoteDrawerLayout>{};
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on Object {
      return const <String, RemoteDrawerLayout>{};
    }
    if (decoded is! Map<String, dynamic>) return const <String, RemoteDrawerLayout>{};
    final Map<String, RemoteDrawerLayout> out = <String, RemoteDrawerLayout>{};
    for (final MapEntry<String, dynamic> entry in decoded.entries) {
      if (entry.key.trim().isEmpty) continue;
      final Object? value = entry.value;
      if (value is! Map<String, dynamic>) continue;
      out[entry.key] = RemoteDrawerLayout(
        order: _idsOf(value['order']),
        collapsed: _idsOf(value['collapsed']),
      );
    }
    return out;
  }

  /// 字段必须是字符串数组；空串与重复项一并剔掉（空 id 永不写入、也不参与排序）。
  static List<String> _idsOf(Object? value) {
    if (value is! List) return const <String>[];
    final List<String> out = <String>[];
    for (final Object? item in value) {
      if (item is! String || item.trim().isEmpty) continue;
      if (out.contains(item)) continue;
      out.add(item);
    }
    return List<String>.unmodifiable(out);
  }

  /// 读-改-写：空 hostId 直接早退，读改写全部排进同一条串行队列。
  Future<void> _mutate(
    String hostId,
    RemoteDrawerLayout Function(RemoteDrawerLayout current) update,
  ) {
    if (hostId.isEmpty) return Future<void>.value();
    return _enqueue(() async {
      // 读出来的可能是一份 const 空表（空态/损坏自愈），改之前必须先拷成可写副本。
      final Map<String, RemoteDrawerLayout> all =
          Map<String, RemoteDrawerLayout>.of(await _readAll());
      final RemoteDrawerLayout next = _normalize(
        update(all[hostId] ?? RemoteDrawerLayout.empty),
      );
      if (next.isEmpty) {
        if (!all.containsKey(hostId)) return;
        all.remove(hostId);
      } else {
        all[hostId] = next;
      }
      final SharedPreferences prefs = await _prefs;
      await prefs.setString(
        kKey,
        jsonEncode(<String, Object?>{
          for (final MapEntry<String, RemoteDrawerLayout> entry in all.entries)
            entry.key: <String, Object?>{
              'order': entry.value.order,
              'collapsed': entry.value.collapsed,
            },
        }),
      );
      // 落盘成功才自增：写失败不改修订号，抽屉不会为一次没写进去的变更白重读。
      _revision += 1;
    });
  }

  static RemoteDrawerLayout _normalize(RemoteDrawerLayout layout) {
    final List<String> order = _idsOf(layout.order);
    final List<String> collapsed = _idsOf(layout.collapsed);
    if (listEquals(order, layout.order) && listEquals(collapsed, layout.collapsed)) {
      return layout;
    }
    return RemoteDrawerLayout(order: order, collapsed: collapsed);
  }

  Future<void> _enqueue(Future<void> Function() task) {
    _queuedWrites += 1;
    final Future<void> next = _queue.then((_) async {
      try {
        await task();
      } on Object {
        // 写失败不回滚界面：折叠与顺序是增强项，写不进去也不能让抽屉报错。
      }
    });
    _queue = next;
    return next;
  }
}

/// 折叠记忆与用户顺序的内存态：读写都走 [RemoteDrawerLayoutStore]，只管「当前这台电脑」。
///
/// 只记工作区文件夹这一层：时间分区、父子会话展开水位都不进这里。键沿用
/// `ws:<workspaceId>`，与抽屉既有渲染键一致。抽屉把这层当纯状态用——
/// 它不认识 widget，也不认识快照结构，只收「当前工作区清单 + 活跃工作区」两个集合。
class RemoteDrawerWorkspaceLayoutMemory {
  RemoteDrawerWorkspaceLayoutMemory({
    required this.store,
    required this.onChanged,
  });

  final RemoteDrawerLayoutStore store;

  /// 内存态变了以后请求重绘（抽屉实现为 `if (mounted) setState`）。
  final VoidCallback onChanged;

  static const String _prefix = 'ws:';

  static String keyOf(String workspaceId) => '$_prefix$workspaceId';

  List<String> _order = const <String>[];
  final Set<String> _collapsed = <String>{};
  final Set<String> _autoExpanded = <String>{};
  Set<String> _lastActive = <String>{};
  Set<String> _lastWorkspaceIds = <String>{};
  String? _hostId;
  bool _loaded = false;

  /// 上一次读/写之后认定的修订号：与 [RemoteDrawerLayoutStore.revision] 不一致
  /// 说明持久层被别的写入方（工作区管理页「恢复默认顺序」等）改过。
  int _lastSeenRevision = 0;

  /// 自己在途的写次数：在途期间不做外部重读，否则会把还没落盘的内存态换掉。
  int _pendingOwnWrites = 0;

  /// 用户拖过的显式顺序（工作区原始 id）。
  List<String> get order => List<String>.unmodifiable(_order);

  /// 持久收起集合（真源，键形如 `ws:<id>`）。
  ///
  /// 交接链的可见根会话与呼吸名额都按它算——总览态里不能换成「全部收起」的渲染
  /// 集合，否则可见根会话清空、名额按错的集合算。
  Set<String> get persistedCollapsedKeys => <String>{
    for (final String id in _collapsed) keyOf(id),
  };

  /// 已读到布局的那台电脑。
  String? get hostId => _hostId;

  /// 渲染集合：总览态 = 每个工作区都收起；否则 = 持久集合减去本次活跃自动展开的。
  Set<String> renderCollapsedGroups({
    required bool overview,
    required Iterable<String> presentIds,
  }) {
    if (overview) {
      return <String>{for (final String id in presentIds) keyOf(id)};
    }
    return <String>{
      for (final String id in _collapsed)
        if (!_autoExpanded.contains(id)) keyOf(id),
    };
  }

  /// 同步一次：换电脑（已连接主机 id 变化）重读、活跃跃迁自动展开、惰性清理。
  ///
  /// 拖拽总览态期间不得调用——冻结态的排序输入不能被换掉。
  Future<void> sync({
    required String? hostId,
    required Set<String> workspaceIds,
    required Set<String> activeWorkspaceIds,
  }) async {
    final String host = (hostId ?? '').trim();
    if (host.isEmpty) {
      // 过渡期拿不到主机 id：既不算换机也不落盘，只做活跃跃迁。
      if (_syncActivity(activeWorkspaceIds)) onChanged();
      return;
    }
    if (host != _hostId || !_loaded) {
      _hostId = host;
      _loaded = true;
      await _readFromStore();
      final bool changed = _syncActivity(activeWorkspaceIds);
      final bool pruned = _pruneIfNeeded(workspaceIds);
      if (changed || pruned) onChanged();
      return;
    }
    if (_externalWritePending) {
      // 外部写入（管理页恢复默认顺序等）：重读持久层，与换电脑同一条路径。
      await _readFromStore();
      final bool changed = _syncActivity(activeWorkspaceIds);
      final bool pruned = _pruneIfNeeded(workspaceIds);
      if (changed || pruned) onChanged();
      return;
    }
    if (_syncActivity(activeWorkspaceIds)) onChanged();
    if (_pruneIfNeeded(workspaceIds)) onChanged();
  }

  /// 持久层是否被别的写入方改过：自己在途的写不算（那是我们自己的内存态）。
  bool get _externalWritePending =>
      _pendingOwnWrites == 0 && store.revision != _lastSeenRevision;

  /// 自己发起的写：写完把认定的修订号对齐，下一次 `sync` 不会把自己的写当外部写入。
  ///
  /// 只认「这一次写」造成的那一格（`before + 1`）：期间若还夹着别人的写，
  /// 修订号会走得更远，差值留着让下一次 `sync` 重读，不把外部变更吞掉。
  Future<void> _ownWrite(Future<void> Function() task) async {
    _pendingOwnWrites += 1;
    final int before = store.revision;
    try {
      await task();
    } finally {
      _pendingOwnWrites -= 1;
      final int after = store.revision;
      _lastSeenRevision = after > before + 1 ? before + 1 : after;
    }
  }

  /// 点击折叠/展开：写回持久集合（活跃期内点收起就是真收起）。
  Future<void> toggle(String wsKey) async {
    final String id = wsKey.startsWith(_prefix)
        ? wsKey.substring(_prefix.length)
        : wsKey;
    if (id.isEmpty || !_loaded) return;
    if (_autoExpanded.contains(id)) {
      // 这一次是「活跃跃迁自动展开」：用户点收起 = 真收起，写进记忆。
      _autoExpanded.remove(id);
      _collapsed.add(id);
    } else if (_collapsed.contains(id)) {
      _collapsed.remove(id);
    } else {
      _collapsed.add(id);
    }
    onChanged();
    final String? host = _hostId;
    if (host == null) return;
    await _ownWrite(() => store.writeCollapsed(host, _collapsed));
  }

  /// 落位后的顺序写回。
  Future<void> saveOrder(List<String> order) async {
    _order = List<String>.unmodifiable(order);
    onChanged();
    final String? host = _hostId;
    if (host == null) return;
    await _ownWrite(() => store.writeOrder(host, _order));
  }

  /// 恢复默认顺序：只清 `order`，收起集合不动。
  Future<void> resetOrder() async {
    _order = const <String>[];
    onChanged();
    final String? host = _hostId;
    if (host == null) return;
    await _ownWrite(() => store.resetOrder(host));
  }

  Future<void> _readFromStore() async {
    final String? host = _hostId;
    // 读之前先取修订号：读期间落下的写算「之后发生的」，留给下一次 `sync` 重读。
    final int before = store.revision;
    final RemoteDrawerLayout layout = host == null
        ? RemoteDrawerLayout.empty
        : await store.read(host);
    _lastSeenRevision = before;
    _order = layout.order;
    _collapsed
      ..clear()
      ..addAll(layout.collapsed);
    _autoExpanded.clear();
    _lastActive = <String>{};
    _lastWorkspaceIds = <String>{};
  }

  /// 活跃跃迁：空闲→活跃展开一次（不写记忆），活跃→空闲回到记忆态。
  bool _syncActivity(Set<String> active) {
    bool changed = false;
    for (final String id in active) {
      if (_lastActive.contains(id)) continue;
      if (_collapsed.contains(id)) {
        _autoExpanded.add(id);
        changed = true;
      }
    }
    for (final String id in _autoExpanded.toList()) {
      if (active.contains(id)) continue;
      _autoExpanded.remove(id);
      changed = true;
    }
    _lastActive = active;
    return changed;
  }

  /// 惰性清理：只在清单确实换过、且读到真实工作区时才剔（清单降级为空时不动手）。
  bool _pruneIfNeeded(Set<String> ids) {
    if (ids.isEmpty) return false;
    if (ids.length == _lastWorkspaceIds.length &&
        ids.containsAll(_lastWorkspaceIds)) {
      return false;
    }
    _lastWorkspaceIds = ids;
    final List<String> order = <String>[
      for (final String id in _order)
        if (ids.contains(id)) id,
    ];
    final List<String> collapsed = <String>[
      for (final String id in _collapsed)
        if (ids.contains(id)) id,
    ];
    if (order.length == _order.length && collapsed.length == _collapsed.length) {
      return false;
    }
    _order = List<String>.unmodifiable(order);
    _collapsed
      ..clear()
      ..addAll(collapsed);
    final String? host = _hostId;
    if (host != null) unawaited(_ownWrite(() => store.prune(host, ids)));
    return true;
  }
}
