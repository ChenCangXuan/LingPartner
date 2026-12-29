/// `partner.sync` 持久化增量同步客户端（契约 07 §7.6.8、§7.6.9）。
///
/// 核心职责：
/// 1. 宿主声明 `partnerCapabilities.sync == true` 时订阅 `partner.sync.subscribe` 并消费
///    `partner.sync.delta`；未声明（如旧版宿主 0.6.9）时保持静默降级，由旧同步链无缝接管；
/// 2. 仅对 `lastReportSeq > localReportCursor` 的会话按需增量拉取报告入库，
///    日常 50+ 静止任务零流槽占用、零轮询；
/// 3. 断线重连或跨 04:30 宿主重启时按 `(bootId, sinceRevision)` 调 `partner.sync.pull`；
///    遇日志窗口溢出（`truncated: true`）或 `bootId` 不匹配自动回退比对唯一
///    [HostSessionDirectory] 的 `updatedAt`，确保离线与重启期间零丢报；
/// 4. **先事务后游标**：仅在本地目录/镜像/报告入库全部提交成功后才持久化 `(bootId, revision)`
///    游标（游标独立落盘在 `lib/remote/` 管理的 JSON 文件，不碰 `lib/data/**`）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_remote/dsh_remote.dart'
    show RemoteEvent, RemoteHostSession, RemoteRpcClient;

import '../core/logging/app_logger.dart';
import 'partner_capabilities.dart';

/// 持久化的宿主增量同步游标。
class PartnerSyncCursor {
  const PartnerSyncCursor({
    required this.hostId,
    required this.bootId,
    required this.revision,
    required this.updatedAt,
  });

  final String hostId;
  final String bootId;
  final int revision;
  final DateTime updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'hostId': hostId,
    'bootId': bootId,
    'revision': revision,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  static PartnerSyncCursor? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? hostId = raw['hostId'];
    final Object? bootId = raw['bootId'];
    final Object? revision = raw['revision'];
    if (hostId is! String || hostId.isEmpty) return null;
    if (bootId is! String || bootId.isEmpty) return null;
    final int? rev = switch (revision) {
      final int n => n,
      final num n when n.isFinite => n.toInt(),
      _ => null,
    };
    if (rev == null || rev < 0) return null;
    final DateTime updatedAt =
        (raw['updatedAt'] is String
            ? DateTime.tryParse(raw['updatedAt'] as String)?.toUtc()
            : null) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    return PartnerSyncCursor(
      hostId: hostId,
      bootId: bootId,
      revision: rev,
      updatedAt: updatedAt,
    );
  }
}

/// 游标持久化抽象（仅在本地事务全部成功后调用 [save]）。
abstract interface class PartnerSyncCursorStore {
  Future<PartnerSyncCursor?> load(String hostId);
  Future<void> save(PartnerSyncCursor cursor);
  Future<void> delete(String hostId);
}

/// 内存游标存储（单测与无盘环境使用）。
class MemoryPartnerSyncCursorStore implements PartnerSyncCursorStore {
  final Map<String, PartnerSyncCursor> _byHost = <String, PartnerSyncCursor>{};
  int saveCount = 0;

  @override
  Future<PartnerSyncCursor?> load(String hostId) async => _byHost[hostId];

  @override
  Future<void> save(PartnerSyncCursor cursor) async {
    saveCount++;
    _byHost[cursor.hostId] = cursor;
  }

  @override
  Future<void> delete(String hostId) async {
    _byHost.remove(hostId);
  }
}

/// 独立 JSON 文件游标存储（原子临时文件替换写入，不碰 `lib/data/**`）。
class FilePartnerSyncCursorStore implements PartnerSyncCursorStore {
  FilePartnerSyncCursorStore(this._file);

  final File _file;

  @override
  Future<PartnerSyncCursor?> load(String hostId) async {
    final Map<String, PartnerSyncCursor> all = await _readAll();
    return all[hostId];
  }

  @override
  Future<void> save(PartnerSyncCursor cursor) async {
    final Map<String, PartnerSyncCursor> all = await _readAll();
    all[cursor.hostId] = cursor;
    await _writeAll(all);
  }

  @override
  Future<void> delete(String hostId) async {
    final Map<String, PartnerSyncCursor> all = await _readAll();
    if (all.remove(hostId) != null) {
      await _writeAll(all);
    }
  }

  Future<Map<String, PartnerSyncCursor>> _readAll() async {
    try {
      if (!await _file.exists()) return <String, PartnerSyncCursor>{};
      final String text = await _file.readAsString();
      if (text.trim().isEmpty) return <String, PartnerSyncCursor>{};
      final Object? decoded = jsonDecode(text);
      if (decoded is! Map) return <String, PartnerSyncCursor>{};
      final Map<String, PartnerSyncCursor> out = <String, PartnerSyncCursor>{};
      for (final MapEntry<Object?, Object?> entry in decoded.entries) {
        if (entry.key is! String) continue;
        final PartnerSyncCursor? parsed = PartnerSyncCursor.tryFromJson(
          entry.value,
        );
        if (parsed != null) out[entry.key as String] = parsed;
      }
      return out;
    } on Object {
      return <String, PartnerSyncCursor>{};
    }
  }

  Future<void> _writeAll(Map<String, PartnerSyncCursor> all) async {
    await _file.parent.create(recursive: true);
    final String encoded = jsonEncode(<String, Object?>{
      for (final MapEntry<String, PartnerSyncCursor> e in all.entries)
        e.key: e.value.toJson(),
    });
    final File tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(encoded, flush: true);
    if (await _file.exists()) {
      await _file.delete();
    }
    await tmp.rename(_file.path);
  }
}

/// 单条会话变更摘要。
class PartnerSyncSessionChange {
  const PartnerSyncSessionChange({
    required this.sessionId,
    required this.running,
    required this.waitingChildren,
    required this.updatedAt,
    this.tailSeq,
    this.lastReportSeq,
    this.title,
    this.removed = false,
  });

  final String sessionId;
  final bool running;
  final bool waitingChildren;
  final DateTime updatedAt;
  final int? tailSeq;
  final int? lastReportSeq;
  final String? title;
  final bool removed;

  static PartnerSyncSessionChange? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? rawId = raw['sessionId'] ?? raw['id'];
    if (rawId is! String || rawId.isEmpty) return null;
    return PartnerSyncSessionChange(
      sessionId: rawId,
      running: raw['running'] == true,
      waitingChildren: raw['waitingChildren'] == true,
      updatedAt: _parseTime(raw['updatedAt'] ?? raw['updatedAtMs']),
      tailSeq: _parseInt(raw['tailSeq']),
      lastReportSeq: _parseInt(raw['lastReportSeq']),
      title: raw['title'] is String ? raw['title'] as String : null,
      removed: raw['removed'] == true,
    );
  }

  static int? _parseInt(Object? v) {
    if (v is int) return v;
    if (v is num && v.isFinite) return v.toInt();
    return null;
  }

  static DateTime _parseTime(Object? v) {
    if (v is int) {
      return DateTime.fromMillisecondsSinceEpoch(v, isUtc: true);
    }
    if (v is num && v.isFinite) {
      return DateTime.fromMillisecondsSinceEpoch(v.toInt(), isUtc: true);
    }
    if (v is String && v.trim().isNotEmpty) {
      final DateTime? parsed = DateTime.tryParse(v.trim());
      if (parsed != null) return parsed.toUtc();
    }
    return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }
}

/// 桌面端通过 `partner.sync` 传回的单条已读/已处置水位线确认。
class PartnerSyncMissionAck {
  const PartnerSyncMissionAck({
    required this.rootSessionId,
    required this.uptoReportSeq,
    required this.action,
    required this.origin,
    required this.at,
  });

  final String rootSessionId;
  final int uptoReportSeq;
  final String action;
  final String origin;
  final DateTime at;

  static PartnerSyncMissionAck? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? rawRoot = raw['rootSessionId'] ?? raw['sessionId'];
    if (rawRoot is! String || rawRoot.trim().isEmpty) return null;
    final int? seq = PartnerSyncSessionChange._parseInt(
      raw['uptoReportSeq'] ?? raw['reportSeq'] ?? raw['seq'],
    );
    if (seq == null || seq < 0) return null;
    final String action =
        raw['action'] is String && (raw['action'] as String).trim().isNotEmpty
            ? (raw['action'] as String).trim()
            : 'read';
    final String origin =
        raw['origin'] is String && (raw['origin'] as String).trim().isNotEmpty
            ? (raw['origin'] as String).trim()
            : 'desktopSync';
    return PartnerSyncMissionAck(
      rootSessionId: rawRoot.trim(),
      uptoReportSeq: seq,
      action: action,
      origin: origin,
      at: PartnerSyncSessionChange._parseTime(raw['at'] ?? raw['updatedAt']),
    );
  }
}

/// 一批 `partner.sync.delta` 或 `partner.sync.pull` 返回载荷。
class PartnerSyncDelta {
  const PartnerSyncDelta({
    required this.bootId,
    required this.revision,
    this.truncated = false,
    this.sessions = const <PartnerSyncSessionChange>[],
    this.dispatchParents = const <String, String>{},
    this.dispatchStatus = const <String, String>{},
    this.handoffs = const <String, String>{},
    this.missionAcks = const <PartnerSyncMissionAck>[],
  });

  final String bootId;
  final int revision;
  final bool truncated;
  final List<PartnerSyncSessionChange> sessions;
  final Map<String, String> dispatchParents;
  final Map<String, String> dispatchStatus;
  final Map<String, String> handoffs;
  final List<PartnerSyncMissionAck> missionAcks;

  static PartnerSyncDelta? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final String bootId = raw['bootId'] is String ? raw['bootId'] as String : '';
    final int? revision = switch (raw['revision']) {
      final int n => n,
      final num n when n.isFinite => n.toInt(),
      _ => null,
    };
    if (revision == null || revision < 0) return null;
    final List<PartnerSyncSessionChange> sessions = <PartnerSyncSessionChange>[];
    final Object? rawSessions = raw['sessions'] ?? raw['changes'];
    if (rawSessions is List) {
      for (final Object? entry in rawSessions) {
        final PartnerSyncSessionChange? parsed =
            PartnerSyncSessionChange.tryParse(entry);
        if (parsed != null) sessions.add(parsed);
      }
    }
    final List<PartnerSyncMissionAck> missionAcks = <PartnerSyncMissionAck>[];
    final Object? rawAcks = raw['missionAcks'] ?? raw['acks'];
    if (rawAcks is List) {
      for (final Object? entry in rawAcks) {
        final PartnerSyncMissionAck? parsed =
            PartnerSyncMissionAck.tryParse(entry);
        if (parsed != null) missionAcks.add(parsed);
      }
    }
    return PartnerSyncDelta(
      bootId: bootId,
      revision: revision,
      truncated: raw['truncated'] == true || raw['fullSyncRequired'] == true,
      sessions: sessions,
      dispatchParents: _parseStringMap(raw['dispatchParents']),
      dispatchStatus: _parseStringMap(raw['dispatchStatus']),
      handoffs: _parseStringMap(raw['handoffs']),
      missionAcks: missionAcks,
    );
  }

  static Map<String, String> _parseStringMap(Object? raw) {
    if (raw is! Map) return const <String, String>{};
    final Map<String, String> out = <String, String>{};
    for (final MapEntry<Object?, Object?> entry in raw.entries) {
      if (entry.key is String &&
          entry.value is String &&
          (entry.key as String).isNotEmpty &&
          (entry.value as String).isNotEmpty) {
        out[entry.key as String] = entry.value as String;
      }
    }
    return out;
  }
}

/// 隧道顶层 `partner.sync.*` 传输抽象。
abstract interface class PartnerSyncTransport {
  Future<Object?> subscribe({String? bootId, int? sinceRevision});
  Future<Object?> pull({String? bootId, required int sinceRevision});
  Stream<Object?> get deltaEvents;
}

/// 生产实现：直接复用 [RemoteHostSession.rpc] 的顶层通道。
class RemoteTunnelSyncTransport implements PartnerSyncTransport {
  RemoteTunnelSyncTransport(this._session);

  static const String kSubscribeMethod = 'partner.sync.subscribe';
  static const String kPullMethod = 'partner.sync.pull';
  static const String kDeltaEventName = 'partner.sync.delta';

  final RemoteHostSession _session;

  RemoteRpcClient get _rpc => _session.rpc;

  @override
  Future<Object?> subscribe({String? bootId, int? sinceRevision}) =>
      _rpc.call(kSubscribeMethod, <String, Object?>{
        if (bootId != null && bootId.isNotEmpty) 'bootId': bootId,
        'sinceRevision': ?sinceRevision,
      });

  @override
  Future<Object?> pull({String? bootId, required int sinceRevision}) =>
      _rpc.call(kPullMethod, <String, Object?>{
        if (bootId != null && bootId.isNotEmpty) 'bootId': bootId,
        'sinceRevision': sinceRevision,
      });

  @override
  Stream<Object?> get deltaEvents => _rpc.events
      .where((RemoteEvent event) => event.event == kDeltaEventName)
      .map((RemoteEvent event) => event.data);
}

/// 同步客户端当前运行模式。
enum PartnerSyncMode {
  idle,
  active,
  legacyFallback,
}

/// 同步客户端统计计数（脱敏可观测性）。
class PartnerSyncStats {
  int subscribeCalls = 0;
  int pullCalls = 0;
  int deltasApplied = 0;
  int targetedReportPulls = 0;
  int skippedIdleSessions = 0;
  int fallbackReconciles = 0;
  int cursorCommits = 0;
  int failedTransactions = 0;
}

/// `partner.sync` 增量同步客户端。
class PartnerSyncClient {
  PartnerSyncClient({
    required this.hostId,
    required this.capabilities,
    required this.transport,
    required this.cursorStore,
    required this.readLocalReportCursor,
    required this.onPullSessionReports,
    required this.onApplyDelta,
    required this.onFallbackDirectoryReconcile,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final String hostId;
  final PartnerCapabilities capabilities;
  final PartnerSyncTransport transport;
  final PartnerSyncCursorStore cursorStore;

  /// 读取某会话本地已入库报告游标（`report_cursor.last_processed_seq`），无记录返回 -1。
  final Future<int> Function(String sessionId) readLocalReportCursor;

  /// 仅对 `lastReportSeq > localCursor` 的会话按需增量拉取报告并落库。
  final Future<void> Function(Map<String, int> sessionTargetReportSeqs)
      onPullSessionReports;

  /// 应用会话状态与血缘映射到本地目录/镜像库（事务提交失败时抛错，阻止游标前移）。
  final Future<void> Function(PartnerSyncDelta delta) onApplyDelta;

  /// 当日志超窗（`truncated`）或宿主重启换 `bootId` 时，回退比对唯一 `HostSessionDirectory` 的 `updatedAt`。
  final Future<void> Function({
    required DateTime? sinceUpdatedAt,
    required String reason,
  })
      onFallbackDirectoryReconcile;

  final DateTime Function() _clock;
  final PartnerSyncStats stats = PartnerSyncStats();

  PartnerSyncMode _mode = PartnerSyncMode.idle;
  PartnerSyncCursor? _cursor;
  StreamSubscription<Object?>? _deltaSub;
  Future<void> _serial = Future<void>.value();
  bool _stopped = false;

  PartnerSyncMode get mode => _mode;
  PartnerSyncCursor? get cursor => _cursor;

  /// 启动同步客户端：未声明 `sync` 能力时进入 [PartnerSyncMode.legacyFallback] 并不发任何 RPC。
  Future<void> start() async {
    _stopped = false;
    if (!capabilities.sync) {
      _mode = PartnerSyncMode.legacyFallback;
      return;
    }
    _mode = PartnerSyncMode.active;
    _cursor = await cursorStore.load(hostId);
    await _deltaSub?.cancel();
    _deltaSub = transport.deltaEvents.listen(_enqueueRawDelta);

    stats.subscribeCalls++;
    final Object? subResp = await transport.subscribe(
      bootId: _cursor?.bootId,
      sinceRevision: _cursor?.revision,
    );
    final PartnerSyncDelta? subDelta = PartnerSyncDelta.tryParse(subResp);
    if (subDelta != null) {
      await _enqueue(() => _processDelta(subDelta, fromPull: true));
    }
    await pullCatchup();
  }

  /// 断线重连或跨重启后按 `(bootId, sinceRevision)` 主动追平。
  Future<void> pullCatchup() async {
    if (_stopped || _mode != PartnerSyncMode.active) return;
    await _enqueue(() async {
      if (_stopped) return;
      final PartnerSyncCursor? current = _cursor ?? await cursorStore.load(hostId);
      _cursor = current;
      stats.pullCalls++;
      final Object? raw = await transport.pull(
        bootId: current?.bootId,
        sinceRevision: current?.revision ?? 0,
      );
      final PartnerSyncDelta? delta = PartnerSyncDelta.tryParse(raw);
      if (delta == null) return;
      await _processDelta(delta, fromPull: true);
    });
  }

  Future<void> stop() async {
    _stopped = true;
    await _deltaSub?.cancel();
    _deltaSub = null;
    _mode = PartnerSyncMode.idle;
  }

  void _enqueueRawDelta(Object? raw) {
    if (_stopped) return;
    final PartnerSyncDelta? delta = PartnerSyncDelta.tryParse(raw);
    if (delta == null) return;
    unawaited(_enqueue(() => _processDelta(delta, fromPull: false)));
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final Future<void> next = _serial.then((_) async {
      if (_stopped) return;
      await action();
    });
    _serial = next.catchError((Object error, StackTrace _) {
      AppLogger.instance.w(
        'partner.sync 处理异常 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
    });
    return next;
  }

  Future<void> _processDelta(
    PartnerSyncDelta delta, {
    required bool fromPull,
  }) async {
    final PartnerSyncCursor? prev = _cursor;
    final bool bootChanged =
        prev != null &&
        prev.bootId.isNotEmpty &&
        delta.bootId.isNotEmpty &&
        prev.bootId != delta.bootId;

    // 同 bootId 下已处理过的旧版本号直接幂等跳过。
    if (!bootChanged &&
        !delta.truncated &&
        prev != null &&
        delta.revision <= prev.revision &&
        delta.sessions.isEmpty &&
        delta.dispatchParents.isEmpty &&
        delta.dispatchStatus.isEmpty &&
        delta.handoffs.isEmpty &&
        delta.missionAcks.isEmpty) {
      return;
    }

    try {
      // 1. 宿主重启（bootId 变更）或同步日志超窗（truncated）：先回退比对唯一目录的 updatedAt。
      if (delta.truncated || bootChanged) {
        stats.fallbackReconciles++;
        await onFallbackDirectoryReconcile(
          sinceUpdatedAt: prev?.updatedAt,
          reason: bootChanged ? 'boot_id_changed' : 'journal_truncated',
        );
      }

      // 2. 先落本地目录/镜像与血缘映射。
      await onApplyDelta(delta);

      // 3. 仅对 lastReportSeq > localCursor 的会话按需增量拉取报告，静止任务零流槽零拉取。
      final Map<String, int> needReportPull = <String, int>{};
      for (final PartnerSyncSessionChange change in delta.sessions) {
        if (change.removed) continue;
        final int? lastReportSeq = change.lastReportSeq;
        if (lastReportSeq == null || lastReportSeq < 0) {
          stats.skippedIdleSessions++;
          continue;
        }
        final int localCursor = await readLocalReportCursor(change.sessionId);
        if (lastReportSeq > localCursor) {
          needReportPull[change.sessionId] = lastReportSeq;
        } else {
          stats.skippedIdleSessions++;
        }
      }
      if (needReportPull.isNotEmpty) {
        stats.targetedReportPulls += needReportPull.length;
        await onPullSessionReports(needReportPull);
      }

      // 4. 先事务后游标：所有本地入库完成后才持久化 (bootId, revision)。
      final String effectiveBootId =
          delta.bootId.isNotEmpty ? delta.bootId : (prev?.bootId ?? 'default');
      final PartnerSyncCursor committed = PartnerSyncCursor(
        hostId: hostId,
        bootId: effectiveBootId,
        revision: delta.revision,
        updatedAt: _clock().toUtc(),
      );
      await cursorStore.save(committed);
      _cursor = committed;
      stats.cursorCommits++;
      stats.deltasApplied++;
    } on Object {
      stats.failedTransactions++;
      // 事务失败绝不推进游标，确保下次重连或拉取无损补收。
      rethrow;
    }
  }
}
