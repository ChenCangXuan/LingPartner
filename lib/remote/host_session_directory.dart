/// 远端会话查询共享目录和 2 MiB 缓存，超限先驱逐最旧的静止会话。
/// 同一连接合并并发刷新，支持增量时按水位线取变更，接收事件并按需加载归档。
/// 切换连接使所有旧请求失效，旧的列表、分页和归档响应不能更新新连接。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart'
    show RemoteHostSession, RemoteTunnelCarrier;

import 'partner_capabilities.dart';
import 'partner_sync_client.dart';

/// 2 MiB 有界会话目录内存缓存。
class ReadListCache {
  ReadListCache({this.maxBytes = kMaxCacheBytes});

  /// 默认字节上限：2 MiB（契约 §1.4 #2）。
  static const int kMaxCacheBytes = 2 * 1024 * 1024;

  final int maxBytes;
  final Map<String, SessionSummary> _items = <String, SessionSummary>{};
  final Map<String, int> _sizes = <String, int>{};
  int _totalBytes = 0;
  int _evictedCount = 0;

  int get totalBytes => _totalBytes;
  int get length => _items.length;
  bool get isEmpty => _items.isEmpty;
  int get evictedCount => _evictedCount;

  SessionSummary? operator [](String sessionId) => _items[sessionId];

  List<SessionSummary> snapshotSorted() {
    final List<SessionSummary> list = _items.values.toList(growable: false);
    list.sort((SessionSummary a, SessionSummary b) {
      final int cmp = b.updatedAt.compareTo(a.updatedAt);
      return cmp != 0 ? cmp : a.sessionId.compareTo(b.sessionId);
    });
    return list;
  }

  /// 插入或更新一条会话摘要，并在超限时按最旧静止优先原则驱逐至 `totalBytes <= maxBytes`。
  void upsert(SessionSummary summary) {
    if (summary.sessionId.isEmpty) return;
    final int nextSize = estimateSummaryBytes(summary);
    final int? prevSize = _sizes[summary.sessionId];
    if (prevSize != null) {
      _totalBytes -= prevSize;
    }
    _items[summary.sessionId] = summary;
    _sizes[summary.sessionId] = nextSize;
    _totalBytes += nextSize;
    _evictIfNeeded(protectId: summary.sessionId);
  }

  void upsertAll(Iterable<SessionSummary> summaries) {
    for (final SessionSummary s in summaries) {
      upsert(s);
    }
  }

  /// 用完整列表替换缓存（仅在全量重拉时调用）。
  void replaceAll(Iterable<SessionSummary> summaries) {
    clear();
    // 先按更新时间降序装入，确保超 2 MiB 时优先留住最新会话。
    final List<SessionSummary> ordered = summaries
        .where((SessionSummary s) => s.sessionId.isNotEmpty)
        .toList()
      ..sort((SessionSummary a, SessionSummary b) => b.updatedAt.compareTo(a.updatedAt));
    for (final SessionSummary s in ordered) {
      final int size = estimateSummaryBytes(s);
      if (_totalBytes + size > maxBytes && _items.isNotEmpty) {
        _evictedCount++;
        continue;
      }
      _items[s.sessionId] = s;
      _sizes[s.sessionId] = size;
      _totalBytes += size;
    }
  }

  bool remove(String sessionId) {
    final SessionSummary? removed = _items.remove(sessionId);
    final int? size = _sizes.remove(sessionId);
    if (size != null) _totalBytes -= size;
    return removed != null;
  }

  void clear() {
    _items.clear();
    _sizes.clear();
    _totalBytes = 0;
  }

  void _evictIfNeeded({String? protectId}) {
    while (_totalBytes > maxBytes && _items.length > 1) {
      String? victimId;
      SessionSummary? victim;
      for (final SessionSummary candidate in _items.values) {
        if (candidate.sessionId == protectId) continue;
        if (victim == null || _shouldEvictFirst(candidate, victim)) {
          victim = candidate;
          victimId = candidate.sessionId;
        }
      }
      if (victimId == null) break;
      remove(victimId);
      _evictedCount++;
    }
  }

  /// 驱逐顺序：静止会话优先于运行中会话；同态下 `updatedAt` 更老者先出。
  static bool _shouldEvictFirst(SessionSummary a, SessionSummary b) {
    if (a.running != b.running) return !a.running;
    return a.updatedAt.isBefore(b.updatedAt);
  }

  /// 估算单条 `SessionSummary` 内存占用字节（保守上界，含 UTF-8 文本与字段开销）。
  static int estimateSummaryBytes(SessionSummary s) {
    int bytes = 192;
    bytes += utf8.encode(s.sessionId).length;
    if (s.cwd != null) bytes += utf8.encode(s.cwd!).length;
    if (s.parentSessionId != null) bytes += utf8.encode(s.parentSessionId!).length;
    if (s.origin != null) bytes += utf8.encode(s.origin!).length;
    if (s.title != null) bytes += utf8.encode(s.title!).length;
    if (s.raw.isNotEmpty) {
      try {
        bytes += utf8.encode(jsonEncode(s.raw)).length;
      } on Object {
        bytes += s.raw.length * 48;
      }
    }
    return bytes;
  }
}

/// `partner.sessions.delta` 的结构化返回帧。
class SessionsDeltaResponse {
  const SessionsDeltaResponse({
    required this.items,
    required this.removedIds,
    this.watermarkUpdatedAt,
    this.hasMore = false,
    this.fullSyncRequired = false,
    this.truncated = false,
    this.totalMatched,
    this.totalCatalog,
    this.nextSinceUpdatedAt,
    this.nextUntilUpdatedAt,
    this.dispatchParents = const <String, String>{},
    this.handoffs = const <String, String>{},
  });

  final List<SessionSummary> items;
  final List<String> removedIds;
  final DateTime? watermarkUpdatedAt;
  final bool hasMore;
  final bool fullSyncRequired;
  final bool truncated;
  final int? totalMatched;
  final int? totalCatalog;
  final DateTime? nextSinceUpdatedAt;
  final DateTime? nextUntilUpdatedAt;
  final Map<String, String> dispatchParents;
  final Map<String, String> handoffs;

  static SessionsDeltaResponse? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? rawItems = raw['items'] ?? raw['sessions'];
    final List<SessionSummary> items = <SessionSummary>[];
    if (rawItems is List) {
      for (final Object? entry in rawItems) {
        if (entry is Map) {
          final SessionSummary parsed = SessionSummary.fromJson(entry);
          if (parsed.sessionId.isNotEmpty) items.add(parsed);
        }
      }
    }
    final List<String> removedIds = <String>[];
    final Object? rawRemoved = raw['removedIds'] ?? raw['removed'];
    if (rawRemoved is List) {
      for (final Object? id in rawRemoved) {
        if (id is String && id.isNotEmpty) removedIds.add(id);
      }
    }
    final DateTime? watermark = _parseTimestamp(
      raw['watermarkUpdatedAt'] ?? raw['latestUpdatedAt'] ?? raw['sinceUpdatedAt'],
    );
    return SessionsDeltaResponse(
      items: items,
      removedIds: removedIds,
      watermarkUpdatedAt: watermark,
      hasMore: raw['hasMore'] == true,
      fullSyncRequired: raw['fullSyncRequired'] == true,
      truncated: raw['truncated'] == true || raw['hasMore'] == true,
      totalMatched: raw['totalMatched'] is int
          ? raw['totalMatched'] as int
          : raw['totalMatched'] is num
              ? (raw['totalMatched'] as num).toInt()
              : null,
      totalCatalog: raw['totalCatalog'] is int
          ? raw['totalCatalog'] as int
          : raw['totalCatalog'] is num
              ? (raw['totalCatalog'] as num).toInt()
              : null,
      nextSinceUpdatedAt: _parseTimestamp(raw['nextSinceUpdatedAt']),
      nextUntilUpdatedAt: _parseTimestamp(raw['nextUntilUpdatedAt']),
      dispatchParents: _parseStringMap(raw['dispatchParents']),
      handoffs: _parseStringMap(raw['handoffs']),
    );
  }

  static Map<String, String> _parseStringMap(Object? raw) {
    if (raw is! Map) return const <String, String>{};
    final Map<String, String> out = <String, String>{};
    for (final MapEntry<Object?, Object?> e in raw.entries) {
      if (e.key is String && e.value is String) {
        final String k = (e.key! as String).trim();
        final String v = (e.value! as String).trim();
        if (k.isNotEmpty && v.isNotEmpty) out[k] = v;
      }
    }
    return out;
  }

  static DateTime? _parseTimestamp(Object? value) {
    if (value is int) {
      return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
    }
    if (value is num && value.isFinite) {
      return DateTime.fromMillisecondsSinceEpoch(value.toInt(), isUtc: true);
    }
    if (value is String && value.trim().isNotEmpty) {
      return DateTime.tryParse(value.trim())?.toUtc();
    }
    return null;
  }
}

/// 顶层 `partner.sessions.delta` RPC 签名（测试可注入，生产直连隧道 RPC）。
typedef SessionsDeltaRpc =
    Future<Object?> Function(Map<String, Object?> params);

/// 目录观测计数（仅计数，不含会话正文与路径）。
class HostSessionDirectoryStats {
  int fullListCalls = 0;
  int deltaCalls = 0;
  int coalescedCalls = 0;
  int cacheHits = 0;
  int eventUpdates = 0;
  int syncUpdates = 0;
  int archivedLazyLoads = 0;

  Map<String, Object?> snapshot(ReadListCache cache) => <String, Object?>{
    'fullListCalls': fullListCalls,
    'deltaCalls': deltaCalls,
    'coalescedCalls': coalescedCalls,
    'cacheHits': cacheHits,
    'eventUpdates': eventUpdates,
    'syncUpdates': syncUpdates,
    'archivedLazyLoads': archivedLazyLoads,
    'cacheCount': cache.length,
    'cacheBytes': cache.totalBytes,
    'evictions': cache.evictedCount,
  };
}

/// 全进程唯一宿主会话目录。
class HostSessionDirectory {
  HostSessionDirectory({
    required DshClient? Function() clientProvider,
    required PartnerCapabilities Function() capabilitiesProvider,
    SessionsDeltaRpc? deltaRpcOverride,
    DateTime Function()? clock,
    this.freshnessWindow = const Duration(seconds: 15),
    this.initialDeltaLimit = kDefaultInitialDeltaLimit,
    int maxCacheBytes = ReadListCache.kMaxCacheBytes,
  }) : _clientProvider = clientProvider, // ignore: prefer_initializing_formals
       _capabilitiesProvider = capabilitiesProvider, // ignore: prefer_initializing_formals
       _deltaRpcOverride = deltaRpcOverride, // ignore: prefer_initializing_formals
       _clock = clock ?? DateTime.now,
       cache = ReadListCache(maxBytes: maxCacheBytes);

  static const String kSessionsDeltaMethod = 'partner.sessions.delta';
  static const int kDefaultInitialDeltaLimit = 500;

  /// 增量补齐循环的页数上限；5 页乘每页至多 500 行已高于套件 2048 行的行预算。
  static const int kMaxDeltaPages = 5;

  final DshClient? Function() _clientProvider;
  final PartnerCapabilities Function() _capabilitiesProvider;
  final SessionsDeltaRpc? _deltaRpcOverride;
  final DateTime Function() _clock;
  final Duration freshnessWindow;
  final int initialDeltaLimit;

  final ReadListCache cache;
  final HostSessionDirectoryStats stats = HostSessionDirectoryStats();

  final StreamController<List<SessionSummary>> _changes =
      StreamController<List<SessionSummary>>.broadcast();

  StreamSubscription<HostEvent>? _hostEventsSub;
  DshClient? _boundClient;
  String? _boundHostId;
  Future<List<SessionSummary>>? _inFlight;
  int _generation = 0;

  void _invalidateRequests() {
    _generation++;
    _inFlight = null;
  }

  void _checkSource(DshClient client, int generation) {
    if (generation != _generation || !identical(client, _clientProvider())) {
      throw StateError('连接目标已变化');
    }
  }
  DateTime? _lastSyncedAt;
  DateTime? _watermarkUpdatedAt;
  bool _hasInitialSync = false;
  bool _archivedLoaded = false;
  final Map<String, String> _latestDispatchParents = <String, String>{};
  final Map<String, String> _latestHandoffs = <String, String>{};

  /// 最近一次会话增量携带的派发父子映射（`childSessionId -> parentSessionId`）。
  Map<String, String> get latestDispatchParents =>
      Map<String, String>.unmodifiable(_latestDispatchParents);

  /// 最近一次会话增量携带的主控交接前向映射（`oldSessionId -> newSessionId`）。
  Map<String, String> get latestHandoffs =>
      Map<String, String>.unmodifiable(_latestHandoffs);
  ({int delivered, int? totalMatched, bool truncated})? _lastTruncation;

  /// 目录变更广播流（`$events` / `partner.sync` / 刷新后推送）。
  Stream<List<SessionSummary>> get changes => _changes.stream;

  /// 最近一次增量水位线时间戳。
  DateTime? get watermarkUpdatedAt => _watermarkUpdatedAt;

  /// 最近一次默认视图增量的截断摘要；归档视图不写入。
  ({int delivered, int? totalMatched, bool truncated})? get lastDeltaTruncation =>
      _lastTruncation;

  /// 当前内存快照（零网络、按 `updatedAt` 降序）。
  List<SessionSummary> get currentSnapshot => cache.snapshotSorted();

  /// 按 `sessionId` 读取当前缓存条目。
  SessionSummary? sessionOf(String sessionId) => cache[sessionId];

  /// 绑定到当前连接的 [DshClient]，订阅 `$events` 原地增量更新。
  ///
  /// 切换宿主（`hostId` 变化）时清空旧宿主缓存，避免跨宿主串目录；
  /// 同宿主重连保留内存快照与水位线，使重连后继续增量刷新且不闪空。
  void attachClient(DshClient? client, {String? hostId}) {
    final bool hostChanged =
        hostId != null &&
        _boundHostId != null &&
        _boundHostId!.isNotEmpty &&
        hostId != _boundHostId;
    if (hostChanged) {
      reset();
    }
    if (hostId != null && hostId.isNotEmpty) {
      _boundHostId = hostId;
    }
    if (identical(_boundClient, client)) return;
    _invalidateRequests();
    unawaited(_hostEventsSub?.cancel());
    _hostEventsSub = null;
    _boundClient = client;
    if (client != null) {
      _hostEventsSub = client.hostEvents.listen(_onHostEvent);
    }
  }

  /// 读取会话列表（所有 6 条调用链的唯一入口）。
  ///
  /// - 缓存仍在 [freshnessWindow] 内且 `!forceRefresh` 时零 RPC 命中返回；
  /// - 并发调用单飞合并为一次网络往返；
  /// - 支持 `sessions.delta` 时走 `partner.sessions.delta`，否则无缝降级 `session/list`。
  Future<List<SessionSummary>> listSessions({
    bool forceRefresh = false,
    bool includeArchived = false,
    Duration? maxAge,
  }) {
    final Duration effectiveMaxAge = maxAge ?? freshnessWindow;
    if (!forceRefresh &&
        _hasInitialSync &&
        _lastSyncedAt != null &&
        (!includeArchived || _archivedLoaded) &&
        _clock().difference(_lastSyncedAt!) < effectiveMaxAge) {
      stats.cacheHits++;
      return Future<List<SessionSummary>>.value(cache.snapshotSorted());
    }
    final Future<List<SessionSummary>>? running = _inFlight;
    if (running != null) {
      stats.coalescedCalls++;
      return running;
    }
    final Future<List<SessionSummary>> task = _refresh(
      includeArchived: includeArchived,
    );
    _inFlight = task;
    return task.whenComplete(() {
      if (identical(_inFlight, task)) _inFlight = null;
    });
  }

  /// 归档会话懒加载：仅在用户切入归档视图或显式查归档时拉取。
  Future<List<SessionSummary>> loadArchivedSessions() async {
    final generation = _generation;
    final DshClient? client = _clientProvider();
    if (client == null) return cache.snapshotSorted();
    if (_capabilitiesProvider().sessionsDelta) {
      final SessionsDeltaResponse? resp = await _callSessionsDelta(
        client,
        <String, Object?>{
          'archivedOnly': true,
          'includeArchived': true,
        },
      );
      _checkSource(client, generation);
      if (resp != null) {
        stats.archivedLazyLoads++;
        _applyDeltaResponse(resp, advanceWatermark: false);
        _archivedLoaded = true;
        _emitChanges();
        return cache.snapshotSorted();
      }
    }
    return listSessions(forceRefresh: true, includeArchived: true);
  }

  /// 消费来自 `partner.sync` 的会话增量，原地更新目录内存快照（零 RPC）。
  void applySyncDelta(PartnerSyncDelta delta) {
    if (delta.sessions.isEmpty) return;
    bool mutated = false;
    for (final PartnerSyncSessionChange change in delta.sessions) {
      if (change.sessionId.isEmpty) continue;
      if (change.removed) {
        if (cache.remove(change.sessionId)) mutated = true;
        continue;
      }
      final SessionSummary? existing = cache[change.sessionId];
      final SessionProjections nextProjections =
          (change.title != null && change.title!.isNotEmpty)
          ? SessionProjections(
              change.tailSeq ?? existing?.projections.asOfSeq ?? 0,
              <String, Object?>{
                ...?existing?.projections.values,
                'title': change.title,
              },
            )
          : (existing?.projections ?? SessionProjections.empty);
      final SessionSummary merged = existing != null
          ? existing.copyWith(
              running: change.running,
              updatedAt: change.updatedAt.isAfter(existing.updatedAt)
                  ? change.updatedAt
                  : existing.updatedAt,
              projections: nextProjections,
            )
          : SessionSummary(
              sessionId: change.sessionId,
              updatedAt: change.updatedAt,
              running: change.running,
              blank: (change.tailSeq ?? 0) <= 0,
              agentAvailable: true,
              projections: nextProjections,
            );
      cache.upsert(merged);
      _advanceWatermark(merged.updatedAt);
      mutated = true;
    }
    if (mutated) {
      stats.syncUpdates++;
      _lastSyncedAt = _clock();
      _hasInitialSync = true;
      _emitChanges();
    }
  }

  /// 找出在给定时间点之后有更新的会话集合（用于 `partner.sync` 超窗/重启回退比对）。
  Future<List<SessionSummary>> sessionsUpdatedSince(DateTime? since) async {
    final List<SessionSummary> all = await listSessions(forceRefresh: true);
    if (since == null) return all;
    return all
        .where((SessionSummary s) => s.updatedAt.isAfter(since))
        .toList(growable: false);
  }

  /// 重置目录状态与缓存（换宿主或断开清理时调用）。
  void reset() {
    _invalidateRequests();
    cache.clear();
    _lastSyncedAt = null;
    _watermarkUpdatedAt = null;
    _hasInitialSync = false;
    _archivedLoaded = false;
    _lastTruncation = null;
    _boundHostId = null;
    _latestDispatchParents.clear();
    _latestHandoffs.clear();
  }

  /// 释放事件订阅与流控制器。
  Future<void> close() async {
    await _hostEventsSub?.cancel();
    _hostEventsSub = null;
    _boundClient = null;
    reset();
    if (!_changes.isClosed) {
      await _changes.close();
    }
  }

  Future<List<SessionSummary>> _refresh({required bool includeArchived}) async {
    final generation = _generation;
    final DshClient? client = _clientProvider();
    if (client == null) {
      throw StateError('HOST_NOT_CONNECTED');
    }
    final bool supportsDelta = _capabilitiesProvider().sessionsDelta;
    if (supportsDelta) {
      final Map<String, Object?> params = <String, Object?>{
        if (_watermarkUpdatedAt != null)
          'sinceUpdatedAt': _watermarkUpdatedAt!.toUtc().toIso8601String(),
        if (_watermarkUpdatedAt == null) 'limit': initialDeltaLimit,
        'includeArchived': includeArchived,
      };
      SessionsDeltaResponse? pendingDelta = await _callSessionsDelta(client, params);
      _checkSource(client, generation);
      if (pendingDelta != null && !pendingDelta.fullSyncRequired) {
        // 补齐循环：每页只并缓存不推水印，取完才一次性把主水印推到本轮最大值。
        // 页数上限 5 页（每页至多 500 行）已高于套件 2048 行的行预算。
        SessionsDeltaResponse delta = pendingDelta;
        DateTime? maxSeen;
        final Set<String> seenSessionIds = <String>{};
        int? totalMatched = delta.totalMatched;
        bool completed = false;
        for (int page = 0; page < kMaxDeltaPages; page += 1) {
          _applyDeltaResponse(delta, advanceWatermark: false);
          if (page == 0 && delta.totalMatched != null) {
            totalMatched = delta.totalMatched;
          }
          int pageAdded = 0;
          for (final SessionSummary item in delta.items) {
            if (seenSessionIds.add(item.sessionId)) {
              pageAdded += 1;
            }
            if (maxSeen == null || item.updatedAt.isAfter(maxSeen)) {
              maxSeen = item.updatedAt;
            }
          }
          if (!delta.truncated) {
            completed = true;
            break;
          }
          if (page > 0 && pageAdded == 0) break;
          final DateTime? until = delta.nextUntilUpdatedAt;
          if (until == null) break;
          final SessionsDeltaResponse? next = await _callSessionsDelta(
            client,
            <String, Object?>{
              if (_watermarkUpdatedAt != null)
                'sinceUpdatedAt': _watermarkUpdatedAt!.toUtc().toIso8601String(),
              'untilUpdatedAt': until.millisecondsSinceEpoch,
              'limit': initialDeltaLimit,
              'includeArchived': includeArchived,
            },
          );
          _checkSource(client, generation);
          if (next == null || next.fullSyncRequired) break;
          delta = next;
        }
        if (completed && maxSeen != null) {
          _advanceWatermark(maxSeen);
        }
        _lastTruncation = (
          delivered: seenSessionIds.length,
          totalMatched: totalMatched,
          truncated: !completed,
        );
        if (includeArchived) _archivedLoaded = true;
        _hasInitialSync = true;
        _lastSyncedAt = _clock();
        _emitChanges();
        return cache.snapshotSorted();
      }
    }

    stats.fullListCalls++;
    final List<SessionSummary> sessions = await client.listSessions();
    _checkSource(client, generation);
    cache.replaceAll(sessions);
    for (final SessionSummary s in sessions) {
      _advanceWatermark(s.updatedAt);
    }
    _hasInitialSync = true;
    _archivedLoaded = true;
    _lastSyncedAt = _clock();
    _emitChanges();
    return cache.snapshotSorted();
  }

  Future<SessionsDeltaResponse?> _callSessionsDelta(
    DshClient client,
    Map<String, Object?> params,
  ) async {
    try {
      final Object? raw;
      if (_deltaRpcOverride != null) {
        stats.deltaCalls++;
        raw = await _deltaRpcOverride(params);
      } else {
        final Object carrier = client.carrier;
        if (carrier is! RemoteTunnelCarrier) return null;
        final RemoteHostSession? session = carrier.session;
        if (session == null || session.isClosed) return null;
        stats.deltaCalls++;
        raw = await session.rpc.call(kSessionsDeltaMethod, params);
      }
      return SessionsDeltaResponse.tryParse(raw);
    } on Object {
      // 增量接口不可用或失败时自动回退标准 session/list，零报错阻断。
      return null;
    }
  }

  /// 把一帧增量并入缓存。
  ///
  /// [advanceWatermark] 为假时只并缓存、一次都不推主水印：归档视图与补齐循环的
  /// 中间页都传假，避免把主游标推过还没下发的行。
  void _applyDeltaResponse(
    SessionsDeltaResponse resp, {
    bool advanceWatermark = true,
  }) {
    if (resp.dispatchParents.isNotEmpty) {
      _latestDispatchParents.addAll(resp.dispatchParents);
    }
    if (resp.handoffs.isNotEmpty) {
      _latestHandoffs.addAll(resp.handoffs);
    }
    for (final String removedId in resp.removedIds) {
      cache.remove(removedId);
    }
    for (final SessionSummary item in resp.items) {
      final bool nativeSubagent =
          item.isSubagent ||
          item.projections.values['subagentIdentity'] is Map ||
          (item.parentSessionId != null &&
              item.parentSessionId!.isNotEmpty &&
              item.origin != 'fork' &&
              !_latestDispatchParents.containsKey(item.sessionId));
      if (nativeSubagent) {
        cache.remove(item.sessionId);
        continue;
      }
      final SessionSummary merged = _mergeSessionSummary(
        cache[item.sessionId],
        item,
      );
      cache.upsert(merged);
      if (advanceWatermark) {
        _advanceWatermark(merged.updatedAt);
      }
    }
    if (advanceWatermark && resp.watermarkUpdatedAt != null) {
      _advanceWatermark(resp.watermarkUpdatedAt!);
    }
  }

  /// 合并新到达的增量/事件摘要与已有缓存，避免精简帧把已有标题、目录、血缘或投影冲掉。
  static SessionSummary _mergeSessionSummary(
    SessionSummary? existing,
    SessionSummary incoming,
  ) {
    if (existing == null) return incoming;
    final Map<String, Object?> mergedValues = <String, Object?>{
      ...existing.projections.values,
      ...incoming.projections.values,
    };
    final String? incomingTitle = incoming.title?.trim();
    final String? existingTitle = existing.title?.trim();
    if ((incomingTitle == null || incomingTitle.isEmpty) &&
        existingTitle != null &&
        existingTitle.isNotEmpty) {
      mergedValues['title'] = existingTitle;
    }
    final int mergedAsOf = incoming.projections.asOfSeq >= 0
        ? (incoming.projections.asOfSeq > existing.projections.asOfSeq
              ? incoming.projections.asOfSeq
              : existing.projections.asOfSeq)
        : existing.projections.asOfSeq;
    final bool hasExplicitBlank = incoming.raw.containsKey('blank');
    final bool mergedBlank = hasExplicitBlank
        ? incoming.blank
        : (mergedAsOf > 0 || (mergedValues['title'] is String && (mergedValues['title'] as String).trim().isNotEmpty))
            ? false
            : existing.blank;
    final bool mergedAgentAvailable = incoming.raw.containsKey('agentAvailable')
        ? incoming.agentAvailable
        : existing.agentAvailable;
    final DateTime mergedUpdatedAt =
        incoming.updatedAt.isAfter(existing.updatedAt)
        ? incoming.updatedAt
        : existing.updatedAt;
    return SessionSummary(
      sessionId: incoming.sessionId,
      updatedAt: mergedUpdatedAt,
      running: incoming.running,
      blank: mergedBlank,
      agentAvailable: mergedAgentAvailable,
      cwd: (incoming.cwd != null && incoming.cwd!.isNotEmpty)
          ? incoming.cwd
          : existing.cwd,
      parentSessionId:
          (incoming.parentSessionId != null &&
                  incoming.parentSessionId!.isNotEmpty)
              ? incoming.parentSessionId
              : existing.parentSessionId,
      origin: (incoming.origin != null && incoming.origin!.isNotEmpty)
          ? incoming.origin
          : existing.origin,
      projections: SessionProjections(mergedAsOf, mergedValues),
      projectionsKind: incoming.projectionsKind ?? existing.projectionsKind,
      raw: incoming.raw.isNotEmpty ? incoming.raw : existing.raw,
    );
  }

  void _onHostEvent(HostEvent event) {
    bool mutated = false;
    switch (event) {
      case SessionAddedEvent(:final summary):
        final SessionSummary merged = _mergeSessionSummary(
          cache[summary.sessionId],
          summary,
        );
        cache.upsert(merged);
        _advanceWatermark(merged.updatedAt);
        mutated = true;
      case SessionRemovedEvent(:final sessionId):
        mutated = cache.remove(sessionId);
      case SessionStatusEvent(:final sessionId, :final running):
        final SessionSummary? existing = cache[sessionId];
        if (existing != null) {
          final DateTime now = _clock().toUtc();
          cache.upsert(
            existing.copyWith(
              running: running,
              updatedAt: now.isAfter(existing.updatedAt) ? now : existing.updatedAt,
            ),
          );
          _advanceWatermark(now);
          mutated = true;
        }
      case SessionActivityEvent(:final sessionId, :final updatedAt):
        final SessionSummary? existing = cache[sessionId];
        if (existing != null) {
          cache.upsert(
            existing.copyWith(
              updatedAt: updatedAt.isAfter(existing.updatedAt)
                  ? updatedAt
                  : existing.updatedAt,
            ),
          );
          _advanceWatermark(updatedAt);
          mutated = true;
        }
      default:
        break;
    }
    if (mutated) {
      stats.eventUpdates++;
      _emitChanges();
    }
  }

  void _advanceWatermark(DateTime candidate) {
    final DateTime utc = candidate.toUtc();
    if (_watermarkUpdatedAt == null || utc.isAfter(_watermarkUpdatedAt!)) {
      _watermarkUpdatedAt = utc;
    }
  }

  void _emitChanges() {
    if (!_changes.isClosed) {
      _changes.add(cache.snapshotSorted());
    }
  }
}
