/// T10 会话工具的生产适配器（契约 docs/spec/06-工具面.md §6.2.3）。
///
/// 将远程宿主会话能力翻译为 Router 工具面所需的等价结构，不 import `lib/router/**`：
/// - [SessionHostGateway]：七个真实宿主调用的窄接口，供测试替换；
/// - [SessionToolPort]：签名与 Router 侧 SessionPort 一致，失败统一抛 [SessionHostGatewayException]；
/// - [RemoteSessionHostGateway] 复用 [RemoteSessionPort] 已有连接，不自建连接链。
///
/// 异常约定：复合码整串进 `code`（如 `no_port:T10`）；参数/存在性类拆 `code` + `detail`
/// （如 `bad_argument:cursor`、`not_found:session`）。
///
/// `read_session` 仅支持尾窗向前回翻，`throughSeq < 0` 哨兵表示先通过 `session/projections`
/// 解析当前尾部游标再调 `session/page`；[sharedSessionToolPort] 首次调用记住 `portProvider`。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;

import 'package:dsh_client/dsh_client.dart';

import '../core/logging/app_logger.dart';
import 'remote_session_port.dart';

/// 未接端口 / 未连宿主时的稳定码（与 Router 侧 AbsentSessionPort 同码）。
const String kSessionNoPortCode = 'no_port:T10';

/// 拿不到归档集合（workspace/follow 首帧超时、流报错、流关闭）。
const String kSessionArchiveStateLostCode =
    'capability_lost:session_archive_state';

/// 归档调用回了集合，但集合里没有该 id：不假装归档成功。
const String kSessionArchiveConfirmLostCode =
    'capability_lost:session_archive_confirm';

/// 宿主不支持永久删除，或删除调用失败。
const String kSessionDeletionLostCode = 'capability_lost:session_deletion';

/// 会话列表 RPC 失败或超时（宿主可达但读不到）。
const String kSessionListLostCode = 'capability_lost:session_list';

/// 会话消息窗口读不到。
const String kSessionReadLostCode = 'capability_lost:session_read';

/// 归档动作本身失败（RPC 抛异常），与「归档集合拿不到」区分开。
const String kSessionArchiveLostCode = 'capability_lost:session_archive';

/// 会话标题读不到（session/projections 失败）。
const String kSessionTitleLostCode = 'capability_lost:session_title';

/// 取 workspace/follow 首帧的上限，与 supportsSessionDeletion 默认超时同量级。
const Duration kSessionArchiveProbeTimeout = Duration(seconds: 8);

/// 永久删除的超时（宿主侧同一上限）。
const Duration kSessionDeleteTimeout = Duration(seconds: 30);

/// 会话列表的超时（远处宿主冷启慢）。
const Duration kSessionListTimeout = Duration(seconds: 20);

/// 网关内部信号：code 取本文件的稳定码，detail 是机器可读的子标。
final class SessionHostGatewayException implements Exception {
  const SessionHostGatewayException(this.code, [this.detail]);

  /// 稳定码（可能自带冒号，如 'no_port:T10'）。
  final String code;

  /// 可选的机器可读子标（如 'cursor' / 'confirmTitle'），不含用户正文。
  final String? detail;

  String get message =>
      detail == null || detail!.isEmpty ? code : '$code:$detail';

  @override
  String toString() => message;
}

/// 宿主会话能力的窄接口（七个方法，测试从这里替换）。
///
/// 为什么要有这一层：DshClient 是具体类，没有可 implements 的接口，测试
/// 无法直接伪造；把真实调用收进窄网关后，SessionToolPort 的全部行为都能
/// 用假网关覆盖。
abstract class SessionHostGateway {
  /// 链路是否活着（只看 mux 状态，不看宿主在线标记）。
  bool get isConnected;

  /// 会话摘要列表（宿主侧含归档与子会话，过滤在端口里做）。
  Future<List<SessionSummary>> listSessions();

  /// 当前归档会话 id 集合（workspace/follow 首帧里的 archivedSessionIds）。
  Future<List<String>> readArchivedSessionIds({required Duration timeout});

  /// 归档一场会话，返回归档后的**完整**集合。
  Future<List<String>> archiveSession(String sessionId, {bool? stopActivity});

  /// 宿主是否真的支持永久删除（每次真探，不按版本推断）。
  Future<bool> supportsPermanentDelete({required Duration timeout});

  /// 永久删除一场会话（不可逆，不重试、不回退归档）。
  Future<void> deleteSessionPermanently(
    String sessionId, {
    required Duration timeout,
  });

  /// 读一页历史。[throughSeq] 为负时表示「取该会话当前尾部游标」。
  Future<HistoryPage> readHistory(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int? maxMessages,
  });

  /// 会话当前标题；未知会话为 null。
  Future<String?> readTitle(String sessionId);
}

/// 宿主增量会话变更条目（来自 HostKit `sessionSyncSnapshot` 或增量端点）。
final class HostSessionDeltaItem {
  const HostSessionDeltaItem({
    required this.sessionId,
    required this.running,
    required this.updatedAt,
    this.title,
    this.parentSessionId,
  });

  final String sessionId;
  final String? title;
  final String? parentSessionId;
  final bool running;
  final DateTime updatedAt;

  /// 将增量变更合入已缓存的 [SessionSummary]，保留未在增量中下发的投影字段。
  SessionSummary mergeInto(SessionSummary? existing) {
    final String? cleanTitle =
        title != null && title!.trim().isNotEmpty ? title!.trim() : null;
    final String? cleanParent =
        parentSessionId != null && parentSessionId!.trim().isNotEmpty
            ? parentSessionId!.trim()
            : existing?.parentSessionId;
    final Map<String, Object?> mergedValues = <String, Object?>{
      ...?existing?.projections.values,
      'title': ?cleanTitle,
    };
    return SessionSummary(
      sessionId: sessionId,
      updatedAt: updatedAt,
      running: running,
      blank: existing?.blank ?? false,
      agentAvailable: existing?.agentAvailable ?? true,
      cwd: existing?.cwd,
      parentSessionId: cleanParent,
      origin: existing?.origin,
      projections: SessionProjections(
        existing?.projections.asOfSeq ?? 0,
        mergedValues,
      ),
      projectionsKind: existing?.projectionsKind,
      raw: existing?.raw ?? const <String, Object?>{},
    );
  }
}

/// 宿主增量会话同步批次（基于 monotonic revision 游标，向下兼容旧宿主全量回退）。
final class HostSessionDeltaBatch {
  const HostSessionDeltaBatch({
    required this.revision,
    required this.cursor,
    required this.baseRevision,
    required this.updatedAt,
    required this.fullSyncRequired,
    this.items = const <HostSessionDeltaItem>[],
    this.removedIds = const <String>[],
    this.dispatchParents = const <String, String>{},
    this.dispatchStatus = const <String, String>{},
    this.handoffs = const <String, String>{},
  });

  final int revision;
  final String cursor;
  final int baseRevision;
  final DateTime updatedAt;
  final bool fullSyncRequired;
  final List<HostSessionDeltaItem> items;
  final List<String> removedIds;

  /// 常驻父子派发边映射（`childSessionId -> parentSessionId`，来自 host_kit 2.4.0）。
  ///
  /// 即使 [fullSyncRequired] 为 true 也完整解析，防止冷启或全量回退时丢失血缘。
  final Map<String, String> dispatchParents;

  /// 常驻子会话派发态映射（`childSessionId -> working|reported-idle|closed|timed-out`）。
  final Map<String, String> dispatchStatus;

  /// 常驻线性换壳交接边映射（`oldSessionId -> newSessionId`，与父子派发边严格分离）。
  final Map<String, String> handoffs;

  static Map<String, String> _parseStringMap(
    Object? raw, {
    bool dropSelfLoop = false,
  }) {
    if (raw is! Map) return const <String, String>{};
    final Map<String, String> out = <String, String>{};
    for (final MapEntry<Object?, Object?> entry in raw.entries) {
      final Object? k = entry.key;
      final Object? v = entry.value;
      if (k is! String || v is! String) continue;
      final String ck = k.trim();
      final String cv = v.trim();
      if (ck.isEmpty || cv.isEmpty) continue;
      if (dropSelfLoop && ck == cv) continue;
      out[ck] = cv;
    }
    return Map<String, String>.unmodifiable(out);
  }

  /// 解析游标字符串（`r:<rev>` 或非负整数），非法输入返回 null。
  static int? parseCursorRevision(String? raw) {
    if (raw == null) return null;
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final RegExpMatch? match = RegExp(r'^(?:r:)?(\d+)$').firstMatch(trimmed);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  /// 从 HostKit volatile 标量 `sessionSyncSnapshot` JSON 解析出相对于 [sinceCursor] 的增量批次。
  ///
  /// 旧版宿主无该字段或为 `{}` 时返回 null，调用方自动回退全量 `listSessions()`。
  static HostSessionDeltaBatch? tryParseSnapshotJson(
    String? raw, {
    String? sinceCursor,
  }) {
    if (raw == null) return null;
    final String trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == '{}') return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final Object? rawRev = decoded['revision'];
    if (rawRev is! num || rawRev < 0) return null;
    final int revision = rawRev.toInt();
    final String cursor =
        (decoded['cursor'] is String && (decoded['cursor'] as String).isNotEmpty)
            ? decoded['cursor'] as String
            : 'r:$revision';
    final int baseRevision = decoded['baseRevision'] is num
        ? (decoded['baseRevision'] as num).toInt()
        : 0;
    final DateTime updatedAt = decoded['updatedAtMs'] is num &&
            (decoded['updatedAtMs'] as num) > 0
        ? DateTime.fromMillisecondsSinceEpoch(
            (decoded['updatedAtMs'] as num).toInt(),
            isUtc: true,
          )
        : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

    final Map<String, String> dispatchParents = _parseStringMap(
      decoded['dispatchParents'],
      dropSelfLoop: true,
    );
    final Map<String, String> dispatchStatus = _parseStringMap(
      decoded['dispatchStatus'],
    );
    final Map<String, String> handoffs = _parseStringMap(
      decoded['handoffs'],
      dropSelfLoop: true,
    );

    final int? sinceRev = parseCursorRevision(sinceCursor);
    if (sinceRev == null || sinceRev > revision || sinceRev < baseRevision) {
      return HostSessionDeltaBatch(
        revision: revision,
        cursor: cursor,
        baseRevision: baseRevision,
        updatedAt: updatedAt,
        fullSyncRequired: true,
        dispatchParents: dispatchParents,
        dispatchStatus: dispatchStatus,
        handoffs: handoffs,
      );
    }
    if (sinceRev == revision) {
      return HostSessionDeltaBatch(
        revision: revision,
        cursor: cursor,
        baseRevision: baseRevision,
        updatedAt: updatedAt,
        fullSyncRequired: false,
        dispatchParents: dispatchParents,
        dispatchStatus: dispatchStatus,
        handoffs: handoffs,
      );
    }

    final Object? rawChanges = decoded['changes'];
    if (rawChanges is! List) {
      return HostSessionDeltaBatch(
        revision: revision,
        cursor: cursor,
        baseRevision: baseRevision,
        updatedAt: updatedAt,
        fullSyncRequired: true,
        dispatchParents: dispatchParents,
        dispatchStatus: dispatchStatus,
        handoffs: handoffs,
      );
    }

    final Map<String, Map<Object?, Object?>> latestById =
        <String, Map<Object?, Object?>>{};
    for (final Object? entry in rawChanges) {
      if (entry is! Map) continue;
      final Object? entryRev = entry['r'] ?? entry['revision'];
      if (entryRev is! num || entryRev.toInt() <= sinceRev) continue;
      final Object? rawId = entry['id'] ?? entry['sessionId'];
      if (rawId is! String || rawId.trim().isEmpty) continue;
      latestById[rawId.trim()] = entry;
    }

    final List<HostSessionDeltaItem> items = <HostSessionDeltaItem>[];
    final List<String> removedIds = <String>[];
    for (final MapEntry<String, Map<Object?, Object?>> pair
        in latestById.entries) {
      final Map<Object?, Object?> entry = pair.value;
      if (entry['removed'] == true) {
        removedIds.add(pair.key);
        continue;
      }
      final Object? rawUpdatedAt = entry['updatedAt'];
      final DateTime entryTime = rawUpdatedAt is String
          ? (DateTime.tryParse(rawUpdatedAt) ?? updatedAt)
          : updatedAt;
      final Object? rawTitle = entry['title'];
      final Object? rawParent = entry['parentSessionId'];
      items.add(
        HostSessionDeltaItem(
          sessionId: pair.key,
          title: rawTitle is String ? rawTitle : null,
          parentSessionId: rawParent is String && rawParent.trim().isNotEmpty
              ? rawParent.trim()
              : null,
          running: entry['running'] == true,
          updatedAt: entryTime,
        ),
      );
    }
    return HostSessionDeltaBatch(
      revision: revision,
      cursor: cursor,
      baseRevision: baseRevision,
      updatedAt: updatedAt,
      fullSyncRequired: false,
      items: List<HostSessionDeltaItem>.unmodifiable(items),
      removedIds: List<String>.unmodifiable(removedIds),
      dispatchParents: dispatchParents,
      dispatchStatus: dispatchStatus,
      handoffs: handoffs,
    );
  }
}

/// 可选增量会话同步能力接口（不破坏既有 [SessionHostGateway] 七方法契约与测试替身）。
abstract interface class IncrementalSessionHostGateway {
  /// 尝试按 [sinceCursor] 拉取增量会话变更；宿主不支持或链路不可用时返回 null，
  /// 调用方自动回退全量 `listSessions()`。
  Future<HostSessionDeltaBatch?> fetchSessionDelta({String? sinceCursor});
}

/// 真实宿主实现：只借 RemoteSessionPort 已有的 client 与判活结果。
final class RemoteSessionHostGateway
    implements SessionHostGateway, IncrementalSessionHostGateway {
  RemoteSessionHostGateway({required this.portProvider});

  static const String _kHostKitNamespace = 'dsh-partner-host-kit';
  static const Duration _kDeltaDescribeTimeout = Duration(seconds: 4);

  /// 持「取端口的函数」而不是端口快照：启动期未配置时为 null，
  /// 用户后来连上时同一个网关实例仍然可用。
  final RemoteSessionPort? Function() portProvider;

  @override
  bool get isConnected => portProvider()?.isHostConnected ?? false;

  @override
  Future<HostSessionDeltaBatch?> fetchSessionDelta({String? sinceCursor}) async {
    final RemoteSessionPort? port = portProvider();
    final DshClient? client = port?.client;
    if (port == null || !port.isHostConnected || client == null) return null;
    try {
      SettingsSection? section = await client
          .settingsSection(_kHostKitNamespace)
          .timeout(_kDeltaDescribeTimeout);
      if (section == null) {
        final SettingsDescription desc =
            await client.describeSettings().timeout(_kDeltaDescribeTimeout);
        for (final SettingsNamespaceView view in desc.namespaces.values) {
          if (view.ns.startsWith(_kHostKitNamespace)) {
            section = view.section;
            break;
          }
        }
      }
      final Object? rawSnapshot = section?.value['sessionSyncSnapshot'];
      if (rawSnapshot is! String) return null;
      return HostSessionDeltaBatch.tryParseSnapshotJson(
        rawSnapshot,
        sinceCursor: sinceCursor,
      );
    } on Object {
      // 增量读失败静默回退全量 listSessions，不影响主观察循环。
      return null;
    }
  }

  @override
  Future<List<SessionSummary>> listSessions() async {
    final RemoteSessionPort? port = portProvider();
    if (port == null || !port.isHostConnected) {
      throw const SessionHostGatewayException(kSessionNoPortCode);
    }
    return port.listSessions();
  }

  @override
  Future<List<String>> readArchivedSessionIds({
    required Duration timeout,
  }) async {
    final RemoteSessionPort port = _requirePort();
    final Completer<List<String>> completer = Completer<List<String>>();
    StreamSubscription<WorkspaceUpdate>? subscription;
    subscription = port.watchWorkspaces().listen(
      (WorkspaceUpdate update) {
        final List<String>? ids = _archivedIdsOf(update);
        if (ids != null && !completer.isCompleted) completer.complete(ids);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(
            const SessionHostGatewayException(kSessionArchiveStateLostCode),
          );
        }
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.completeError(
            const SessionHostGatewayException(kSessionArchiveStateLostCode),
          );
        }
      },
      cancelOnError: false,
    );
    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () => throw const SessionHostGatewayException(
          kSessionArchiveStateLostCode,
        ),
      );
    } finally {
      // 超时、报错、正常拿到首帧三条路径都要收掉订阅，否则每探一次泄漏一条流。
      await subscription.cancel();
    }
  }

  @override
  Future<List<String>> archiveSession(
    String sessionId, {
    bool? stopActivity,
  }) async {
    final DshClient client = _requireClient();
    return client.archiveSession(sessionId, stopActivity: stopActivity);
  }

  @override
  Future<bool> supportsPermanentDelete({required Duration timeout}) async {
    final DshClient client = _requireClient();
    return client.supportsSessionDeletion(timeout: timeout);
  }

  @override
  Future<void> deleteSessionPermanently(
    String sessionId, {
    required Duration timeout,
  }) async {
    final DshClient client = _requireClient();
    await client.deleteSessionPermanently(sessionId, timeout: timeout);
  }

  @override
  Future<HistoryPage> readHistory(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int? maxMessages,
  }) async {
    final DshClient client = _requireClient();
    int cut = throughSeq;
    if (cut < 0) {
      // 尾部游标：投影快照的 asOfSeq 是该会话最近一次提交事件的 seq。
      // 未知会话在这里就回 null，直接按「不存在」失败，不发出注定 404 的
      // session/page。
      final SessionProjections? projections = await client.projections(
        sessionId,
      );
      if (projections == null) {
        throw const SessionHostGatewayException('not_found', 'session');
      }
      cut = projections.asOfSeq < 0 ? 0 : projections.asOfSeq;
    }
    try {
      return await client.history(
        sessionId,
        throughSeq: cut,
        beforeSeq: beforeSeq,
        maxMessages: maxMessages,
      );
    } on DshRemoteException catch (error) {
      if (error.code == 'session/not-found' || error.code == 'subagent/not-found') {
        throw const SessionHostGatewayException('not_found', 'session');
      }
      rethrow;
    }
  }

  @override
  Future<String?> readTitle(String sessionId) async {
    final DshClient client = _requireClient();
    final SessionProjections? projections;
    try {
      projections = await client.projections(sessionId);
    } on DshRemoteException catch (error) {
      if (error.code == 'session/not-found' ||
          error.code == 'subagent/not-found') {
        return null;
      }
      rethrow;
    }
    if (projections == null) return null;
    return projections.title ?? '';
  }

  /// 取已连接端口与 client；未连上统一抛 kSessionNoPortCode。
  RemoteSessionPort _requirePort() {
    final RemoteSessionPort? port = portProvider();
    if (port == null || !port.isHostConnected || port.client == null) {
      throw const SessionHostGatewayException(kSessionNoPortCode);
    }
    return port;
  }

  DshClient _requireClient() => _requirePort().client!;

  /// 从一帧 workspace/follow 里解出归档集合；解不出返回 null（继续等下一帧）。
  ///
  /// 两路都要接：type == 'baseline' 会被解析成 WorkspaceBaseline；type ==
  /// 'replace' 不在 fromJson 的已识别分支里，只会落到 UnknownWorkspaceUpdate，
  /// 要靠 workspaceReplaceFrame 再解一次。只写其中一路会让另一路永远等不到。
  List<String>? _archivedIdsOf(WorkspaceUpdate update) {
    if (update is WorkspaceBaseline) return update.archivedSessionIds;
    if (update is UnknownWorkspaceUpdate) {
      return workspaceReplaceFrame(update)?.archivedSessionIds;
    }
    return null;
  }
}

/// 会话工具的端口实现（五个方法，形状对齐 Router 侧 SessionPort）。
final class SessionToolPort {
  SessionToolPort({required this.gateway, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final SessionHostGateway gateway;

  /// 本机回执时钟：归档/删除返回的时间戳是本机收到成功回执的时刻，
  /// 不是宿主的业务时间（宿主不回时间戳）。
  final DateTime Function() _clock;

  /// 列会话摘要。scope 闭集 active|archived|all；cursor 形如 `o:` 加下标的偏移串。
  Future<Map<String, Object?>> listSessions({
    required String scope,
    required int limit,
    String? cursor,
  }) async {
    _requireConnected();
    if (scope != 'active' && scope != 'archived' && scope != 'all') {
      throw const SessionHostGatewayException('bad_argument', 'scope');
    }
    if (limit < 1) {
      throw const SessionHostGatewayException('bad_argument', 'limit');
    }
    final int offset = _parseCursor(cursor);

    final List<SessionSummary> all;
    try {
      all = await gateway.listSessions().timeout(kSessionListTimeout);
    } on Object catch (error) {
      AppLogger.instance.w(
        '会话列表读取失败 scope=$scope ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
      throw const SessionHostGatewayException(kSessionListLostCode);
    }

    List<String>? archived;
    try {
      archived = await gateway.readArchivedSessionIds(
        timeout: kSessionArchiveProbeTimeout,
      );
    } on Object catch (error) {
      AppLogger.instance.w(
        '归档会话集合探测失败 scope=$scope ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
      // 归档集合未知不拦整张列表：只在 scope=archived 时失败（见下）。
      archived = null;
    }
    if (scope == 'archived' && archived == null) {
      throw const SessionHostGatewayException(kSessionArchiveStateLostCode);
    }

    // 按最近活跃时间倒序稳定排序：同时间戳保持原始顺序（不打乱既有测试夹具），
    // 真实电脑端有上千场历史会话时，正在运行或刚活跃的会话排在首页最前。
    final List<({int index, SessionSummary session})> ordered =
        <({int index, SessionSummary session})>[
          for (int i = 0; i < all.length; i++) (index: i, session: all[i]),
        ]..sort((a, b) {
          final int byUpdated = b.session.updatedAt.compareTo(
            a.session.updatedAt,
          );
          if (byUpdated != 0) return byUpdated;
          return a.index.compareTo(b.index);
        });

    final List<Map<String, Object?>> rows = <Map<String, Object?>>[];
    for (final ({int index, SessionSummary session}) entry in ordered) {
      final SessionSummary session = entry.session;
      // 子会话一律不进列表：契约没有 includeSubagents 参数，不新增参数。
      if (session.isSubagent) continue;
      final bool inArchive =
          archived != null && archived.contains(session.sessionId);
      switch (scope) {
        case 'active':
          if (archived != null && inArchive) continue;
          rows.add(
            _sessionRow(session, archived == null ? 'unknown' : 'active'),
          );
        case 'archived':
          if (!inArchive) continue;
          rows.add(_sessionRow(session, 'archived'));
        default:
          rows.add(
            _sessionRow(
              session,
              archived == null
                  ? 'unknown'
                  : (inArchive ? 'archived' : 'active'),
            ),
          );
      }
    }

    final int total = rows.length;
    final int from = min(offset, total);
    final int to = min(from + limit, total);
    final String? nextCursor = to < total ? 'o:$to' : null;
    return <String, Object?>{
      'sessions': rows.sublist(from, to),
      'nextCursor': nextCursor,
      'archiveState': archived == null ? 'unknown' : 'known',
    };
  }

  /// 读一场会话的消息窗口。返回 null 表示会话不存在（不是空会话）。
  Future<Map<String, Object?>?> readSession(
    String sessionId, {
    required int fromSeq,
    required int maxMessages,
    required bool includeToolResults,
  }) async {
    _requireConnected();
    final HistoryPage page;
    try {
      page = await gateway.readHistory(
        sessionId,
        throughSeq: -1,
        maxMessages: maxMessages,
      );
    } on SessionHostGatewayException catch (error) {
      if (error.code == 'not_found') return null;
      AppLogger.instance.w(
        '读取电脑会话失败 session=$sessionId code=${error.message}',
        tag: LogTag.ipc,
      );
      throw SessionHostGatewayException(kSessionReadLostCode, error.detail);
    } on Object catch (error) {
      AppLogger.instance.w(
        '读取电脑会话失败 session=$sessionId ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
      throw const SessionHostGatewayException(kSessionReadLostCode);
    }

    // 尾部窗口的最早一条：fromSeq 比它还早时，不能把整页消息丢成空列表，
    // 否则长会话（首条 seq 远大于 0）首次 read_session 永远返回空消息；
    // 如实保留窗口内最新可读消息，并用 truncated=true 与 windowStartSeq 标明前段已截断。
    final int windowStart = page.events.isEmpty ? -1 : page.events.first.seq;
    final bool windowOutOfRange = page.events.isNotEmpty && fromSeq < windowStart;

    final List<SessionLogEvent> eligible = <SessionLogEvent>[];
    for (final SessionLogEvent event in page.events) {
      if (event.seq < fromSeq) continue;
      if (!_isMessageEvent(event, includeToolResults)) continue;
      eligible.add(event);
    }
    final bool moreInPage = eligible.length > maxMessages;
    final List<SessionLogEvent> kept = (fromSeq == 0 && moreInPage)
        ? eligible.sublist(eligible.length - maxMessages)
        : eligible.take(maxMessages).toList(growable: false);
    final List<Map<String, Object?>> messages = <Map<String, Object?>>[
      for (final SessionLogEvent event in kept)
        _messageItem(event, includeToolResults),
    ];
    final String? nextCursor = (fromSeq > 0 && moreInPage && kept.isNotEmpty)
        ? 's:${kept.last.seq + 1}'
        : null;
    return <String, Object?>{
      'sessionId': sessionId,
      'messages': messages,
      'nextCursor': nextCursor,
      'messageCount': null,
      if (windowOutOfRange) 'windowStartSeq': windowStart,
      'truncated': windowOutOfRange || moreInPage,
    };
  }

  /// 宿主是否支持永久删除。未连宿主抛 no_port（不是 false：两件事不同）。
  Future<bool> supportsPermanentDelete() async {
    _requireConnected();
    try {
      return await gateway.supportsPermanentDelete(
        timeout: kSessionArchiveProbeTimeout,
      );
    } on Object {
      // 已连但探不出来：按「做不到」回 false，由工具层如实报能力缺失。
      return false;
    }
  }

  /// 归档（active → archived），confirmTitle 逐字校验；无标题空白会话接受空串或 sessionId。
  Future<Map<String, Object?>> archiveSession(
    String sessionId, {
    required String confirmTitle,
  }) async {
    _requireConnected();
    final String title = await _requireTitle(sessionId);
    if (!_matchesConfirmTitle(title, confirmTitle, sessionId)) {
      throw const SessionHostGatewayException('bad_argument', 'confirmTitle');
    }
    final List<String> archived = await _requireArchivedIds();
    if (archived.contains(sessionId)) {
      throw const SessionHostGatewayException('bad_argument', 'sessionId');
    }
    final List<String> after;
    try {
      after = await gateway.archiveSession(sessionId);
    } on Object {
      throw const SessionHostGatewayException(kSessionArchiveLostCode);
    }
    if (!after.contains(sessionId)) {
      throw const SessionHostGatewayException(kSessionArchiveConfirmLostCode);
    }
    return <String, Object?>{
      'sessionId': sessionId,
      'state': 'archived',
      'archivedAt': _clock().toUtc().toIso8601String(),
    };
  }

  /// 永久删除（只接受已归档）。失败不回退归档、不吞异常。
  Future<Map<String, Object?>> deleteSession(
    String sessionId, {
    required String confirmTitle,
  }) async {
    _requireConnected();
    final String title = await _requireTitle(sessionId);
    if (!_matchesConfirmTitle(title, confirmTitle, sessionId)) {
      throw const SessionHostGatewayException('bad_argument', 'confirmTitle');
    }
    final List<String> archived = await _requireArchivedIds();
    if (!archived.contains(sessionId)) {
      throw const SessionHostGatewayException('bad_argument', 'sessionId');
    }
    try {
      await gateway.deleteSessionPermanently(
        sessionId,
        timeout: kSessionDeleteTimeout,
      );
    } on SessionHostGatewayException {
      // 宿主给的码原样保留（如 not_found:session），不压成别的成功或归档。
      rethrow;
    } on Object {
      throw const SessionHostGatewayException(kSessionDeletionLostCode);
    }
    return <String, Object?>{
      'sessionId': sessionId,
      'deleted': true,
      'deletedAt': _clock().toUtc().toIso8601String(),
    };
  }

  /// 未连宿主：五个方法一律 no_port，不返回空集合也不返回 false。
  void _requireConnected() {
    if (!gateway.isConnected) {
      throw const SessionHostGatewayException(kSessionNoPortCode);
    }
  }

  /// 标题：null 表示会话不存在（报 not_found），空串表示存在但尚无标题。
  Future<String> _requireTitle(String sessionId) async {
    final String? title;
    try {
      title = await gateway.readTitle(sessionId);
    } on Object {
      throw const SessionHostGatewayException(kSessionTitleLostCode);
    }
    if (title == null) {
      throw const SessionHostGatewayException('not_found', 'session');
    }
    return title;
  }

  bool _matchesConfirmTitle(
    String title,
    String confirmTitle,
    String sessionId,
  ) => title.isEmpty
      ? (confirmTitle.isEmpty || confirmTitle == sessionId)
      : title == confirmTitle;

  /// 归档集合：拿不到就如实失败，不放行（状态不明时归档可能重复归档）。
  Future<List<String>> _requireArchivedIds() async {
    try {
      return await gateway.readArchivedSessionIds(
        timeout: kSessionArchiveProbeTimeout,
      );
    } on Object {
      throw const SessionHostGatewayException(kSessionArchiveStateLostCode);
    }
  }

  /// 不透明游标：只认 `o:` 加下标的偏移串，别的写法一律 bad_argument。
  int _parseCursor(String? cursor) {
    if (cursor == null) return 0;
    if (!cursor.startsWith('o:')) {
      throw const SessionHostGatewayException('bad_argument', 'cursor');
    }
    final int? offset = int.tryParse(cursor.substring(2));
    if (offset == null || offset < 0) {
      throw const SessionHostGatewayException('bad_argument', 'cursor');
    }
    return offset;
  }

  /// 会话行：messageCount 与 lastMessageId 恒 null（SessionSummary 无此数据源）。
  Map<String, Object?> _sessionRow(SessionSummary session, String state) =>
      <String, Object?>{
        'sessionId': session.sessionId,
        'title': session.title ?? '',
        'state': state,
        'updatedAt': session.updatedAt.toUtc().toIso8601String(),
        'messageCount': null,
        'lastMessageId': null,
        'running': session.running,
        'agentAvailable': session.agentAvailable,
        'cwd': session.cwd,
        'parentSessionId': session.parentSessionId,
      };

  /// 消息窗口只收真实人类提问与助手回复（过滤插件合成通知），工具结果按 includeToolResults 决定。
  bool _isMessageEvent(SessionLogEvent event, bool includeToolResults) {
    if (event is ToolResultEvent) return includeToolResults;
    if (event is UserMessageEvent) return event.isHumanPrompt;
    return event is AssistantMessageEvent;
  }

  /// 一条消息的投影。toolResultRef 只在带工具结果时填，取它自己的消息 id。
  Map<String, Object?> _messageItem(
    SessionLogEvent event,
    bool includeToolResults,
  ) {
    final Message message = switch (event) {
      UserMessageEvent(:final message) => message,
      AssistantMessageEvent(:final message) => message,
      ToolResultEvent(:final message) => message,
      _ => const Message(
        id: '',
        role: MessageRole.unknown,
        parts: <Part>[],
        source: MessageSource('unknown', <String, Object?>{}),
      ),
    };
    final String? toolResultRef =
        includeToolResults && event is ToolResultEvent ? message.id : null;
    return <String, Object?>{
      'messageId': message.id,
      'seq': event.seq,
      'role': message.role.name,
      'text': message.text,
      'createdAt': event.time.toUtc().toIso8601String(),
      'toolResultRef': ?toolResultRef,
    };
  }
}

/// 进程级单例。首次调用记住 portProvider 并构造，后续直接返回同一个实例。
///
/// 这么做的原因是两处装配点必须拿到同一个 SessionToolPort（否则两份实例
/// 各自维护状态，行为会分叉）。代价是首次调用时的 portProvider 被记住：
/// 只要两处装配共用同一个 remoteSessionPort 全局，这就是对的；如果将来
/// 出现两套互不相干的端口，请不要再走这个工厂，直接 new 一个。
SessionToolPort? _shared;

/// 取进程级单例（见 [_shared] 的边界说明）。
SessionToolPort sharedSessionToolPort(
  RemoteSessionPort? Function() portProvider,
) {
  return _shared ??= SessionToolPort(
    gateway: RemoteSessionHostGateway(portProvider: portProvider),
  );
}
