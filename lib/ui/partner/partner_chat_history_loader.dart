/// 对话页的历史装载（P3 笔 6a 从页面拆出）。
///
/// ## 只碰数据层与值对象
///
/// 本文件不 import 任何 Widget、不持 ValueNotifier、不认 BuildContext：它把
/// 「会话窗口、历史载荷、待确认提案」三类查询取齐，投影成气泡值对象后交回
/// 调用方。谁 setState、谁滚到底，全由控制器与视图决定。
///
/// ## 为什么窗口与回执必须同源
///
/// 窗口写库之后要让备份口重新装载快照（`hasFullCopy` 的答案来自那张表），
/// 而那个回执挂在 `PartnerSessionWindowSession` 上。窗口进程内只有一份
/// （契约 04 §4.7.9），故装载与回执必须取自同一个 acquire，不能各取一次。
library;

import 'dart:async' show Completer;
import 'dart:io' show File;
import 'dart:typed_data' show Uint8List;

import 'package:drift/drift.dart' show BooleanExpressionOperators;

import '../../core/partner/pack_manifest.dart' show PartnerPackEmotion, PartnerPackManifest;
import '../../core/partner/present_result.dart';
import '../../core/partner/session_entry_projection.dart' as projection;
import '../../data/db/databases.dart';
import '../../data/db/tables.dart' show PartnerSessions, SessionHistory, SessionHistoryOrigin;
import '../../data/partner_data_layer.dart';
import '../../data/session_history_store.dart'
    show PartnerHistoryRangeQuery, PartnerHistoryRowSnapshot, PartnerHistoryTimestamps, PartnerSessionHistoryStore;
import '../../present/pack_loader.dart' show LoadedPack;
import '../../present/session_list_rows.dart';
import '../../router/partner_runner_pool.dart';
import '../../router/session_entry_json.dart';
import '../../router/session_registry.dart'
    show PartnerArchivedSessionVersion, PartnerLocalSessionArchiveResult, PartnerSessionIds, PartnerSessionRegistry;
import '../../router/session_window.dart' show SessionEntry, SessionEntryKind, SessionWindow;
import '../../router/session_window_session.dart';
import '../../writechain/proposal_store.dart' show ProposalStore;
import '../partner_write_flow.dart' show ConfirmCardState;
import 'partner_chat_view_models.dart';
import 'partner_present_store.dart';
import 'partner_context_anchor.dart' show PartnerContextAnchor;

part 'partner_chat_history_old_conversations.dart';

/// 一次窗口装载的结果：会话持有物 + 投影好的气泡。
///
/// 会话持有物要交回装配方（运行器要拿窗口、备份口、代际状态与历史口），
/// 所以这里不只回气泡。`messages` 为空是常态：新会话还没有历史。
class PartnerChatWindow {
  const PartnerChatWindow({required this.session, required this.messages});

  final PartnerSessionWindowSession session;
  final List<PartnerMessage> messages;
}

/// 会话面板要画的那一份数据（查库 + 物化后的结果）。
///
/// 与视图侧的 `PartnerSessionsSnapshot` 分开：那个是视图文件里的类型，
/// 逻辑文件 import 它就越界（P3 门禁二）。视图层拿到本对象后再包一层。
class PartnerChatSessionsData {
  const PartnerChatSessionsData({
    required this.mainSessionId,
    required this.rows,
    required this.entries,
    required this.archivedEntries,
    required this.rawTitleOf,
  });

  final String mainSessionId;
  final List<PartnerSessionRow> rows;
  final List<PartnerSessionListEntry> entries;
  final List<PartnerSessionListEntry> archivedEntries;

  /// 库里存的原始标题：重命名弹窗预填原值（空串就空着，不把「未命名会话」
  /// 当默认输入）。
  final Map<String, String> rawTitleOf;
}

/// 历史装载器。
///
/// 四个依赖都是取值闭包，不持状态：数据层可能在页面活着的时候才就绪，
/// 当前伙伴与当前资源包也会中途变，装一次就记住会装到过期的那个。
class PartnerChatHistoryLoader {
  PartnerChatHistoryLoader({
    required this.dataLayer,
    required this.loadedPack,
    required this.pack,
    required this.loadCards,
  });

  /// 数据层读取口（未就绪时回 null）。
  final PartnerDataLayer? Function() dataLayer;

  /// 当前已装载的资源包（气泡情绪段与确认卡配色要用）。
  final LoadedPack? Function() loadedPack;

  /// 当前资源包清单（情绪标签与包版本号要用）。
  final PartnerPackManifest? Function() pack;

  /// 按提案 id 取确认卡（写链侧实现，本文件不碰写链）。
  final Future<List<ConfirmCardState>> Function(List<String> planIds) loadCards;

  /// 取会话窗口并把历史投影成气泡。
  ///
  /// [restoreMessages] 为 false 时只取窗口不投影：模型配置热改会重新装配，
  /// 那条路不该重跑一遍历史查询（也与拆分前的行为逐字一致）。
  Future<PartnerChatWindow?> loadWindow({
    required String sessionId,
    required String personaKey,
    bool restoreMessages = true,
  }) async {
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null) return null;
    final PartnerSessionWindowSession session = await partnerSessionWindowCache.acquire(
      db: layer.partnerDatabase,
      sessionId: sessionId,
    );
    if (!restoreMessages) {
      return PartnerChatWindow(session: session, messages: const <PartnerMessage>[]);
    }
    final List<PartnerMessage> messages = await projectWindow(
      layer: layer,
      sessionId: sessionId,
      window: session.window,
      historyStore: session.historyStore,
      personaKey: personaKey,
    );
    return PartnerChatWindow(session: session, messages: messages);
  }

  /// 从 `session_history` 载荷解析真实发送/吐出时刻（优先 `metadata['createdAt']`）。
  static DateTime? parseCreatedAtFromPayload(Object? raw) {
    if (raw is! Map) return null;
    final Object? metadata = raw['metadata'];
    if (metadata is Map) {
      final Object? nested = metadata['createdAt'];
      if (nested is String && nested.trim().isNotEmpty) {
        final DateTime? parsed = DateTime.tryParse(nested.trim());
        if (parsed != null) return parsed;
      }
    }
    final Object? top = raw['createdAt'];
    if (top is String && top.trim().isNotEmpty) {
      return DateTime.tryParse(top.trim());
    }
    return null;
  }

  /// 从 `session_history` 载荷解析可选的事项引用锚点（契约 `04` §4.7.9，预留给 W2 渲染）。
  ///
  /// 优先读取 `payload['metadata']['contextAnchor']`，并向后兼容顶层 `payload['contextAnchor']`。
  static PartnerContextAnchor? parseContextAnchorFromPayload(Object? raw) {
    if (raw is! Map) return null;
    final Object? metadata = raw['metadata'];
    if (metadata is Map) {
      final PartnerContextAnchor? nested = PartnerContextAnchor.tryFromJson(metadata['contextAnchor']);
      if (nested != null) return nested;
    }
    return PartnerContextAnchor.tryFromJson(raw['contextAnchor']);
  }

  /// 直读 `session_history` 中 `origin = 'partner'` 的完整原文并投影为气泡（模型工作台与界面历史彻底解耦）。
  ///
  /// 即使库里残留旧版折叠 `digest` 行，本方法也只读取原始未折叠条目并按 `seq` 升序还原，
  /// 确保用户上翻历史永远看到一字不差的原始对话，同时解析并透传可选 `metadata['contextAnchor']`。
  Future<List<PartnerMessage>> projectWindow({
    required PartnerDataLayer layer,
    required String sessionId,
    required SessionWindow window,
    required PartnerSessionHistoryStore? historyStore,
    required String personaKey,
  }) async {
    final LoadedPack? currentPack = loadedPack();
    final PartnerPackManifest? currentManifest = pack();
    final Set<String> emotionIds = projection.partnerEmotionIds(loadedPack: currentPack, pack: currentManifest);
    final Map<String, String> emotionLabels = <String, String>{
      for (final MapEntry<String, PartnerPackEmotion> e
          in (currentManifest?.emotions ?? const <String, PartnerPackEmotion>{}).entries)
        e.key: e.value.label,
    };
    final Map<int, SessionEntry> verbatimBySeq = <int, SessionEntry>{};
    final desktopSeqs=<int,int>{};
    final Map<int, List<String>> worklineIdsBySeq = <int, List<String>>{};
    final Map<int, List<String>> proposalIdsBySeq = <int, List<String>>{};
    final Map<int, DateTime> createdAtBySeq = <int, DateTime>{};
    final Map<int, PartnerContextAnchor> contextAnchorsBySeq = <int, PartnerContextAnchor>{};
    final Map<int, List<PartnerMessageAttachment>> attachmentsBySeq = <int, List<PartnerMessageAttachment>>{};
    final savedBySeq = <int, List<SavedNoteRef>>{};
    final List<String> allProposalIds = <String>[];
    final Set<String> seenProposalIds = <String>{};

    void absorbPayload(Map<String, Object?> payload, {DateTime? updatedAt}) {
      final SessionEntry? decoded = decodeSessionEntry(payload);
      if (decoded == null || decoded.seq <= 0 || decoded.kind == SessionEntryKind.digest) {
        return;
      }
      final int seq = decoded.seq;
      verbatimBySeq[seq] = decoded;
      if (payload['pairedDesktopSeq'] case final int source when source > 0) {
        desktopSeqs[seq]=source;
      }
      final DateTime? effectiveCreatedAt = parseCreatedAtFromPayload(payload) ?? updatedAt;
      if (effectiveCreatedAt != null && effectiveCreatedAt.millisecondsSinceEpoch > 0) {
        createdAtBySeq[seq] = effectiveCreatedAt;
      }
      if (decoded.role == 'assistant' && decoded.kind == SessionEntryKind.assistant) {
        final refs = decodeSavedNotes(metadataOfPayload(payload)?['savedNotes']);
        if (refs.isNotEmpty) savedBySeq[seq] = refs;
      }
      final List<String> wIds = worklineIdsOfPayload(payload);
      if (wIds.isNotEmpty) worklineIdsBySeq[seq] = wIds;
      final List<String> pIds = proposalIdsOfPayload(payload);
      if (pIds.isNotEmpty) {
        proposalIdsBySeq[seq] = pIds;
        for (final String id in pIds) {
          if (seenProposalIds.add(id)) allProposalIds.add(id);
        }
      }
      final PartnerContextAnchor? anchor = parseContextAnchorFromPayload(payload);
      if (anchor != null) {
        contextAnchorsBySeq[seq] = anchor;
      }
      final List<PersistedChatAttachment> persisted = attachmentsOfPayload(payload);
      if (persisted.isNotEmpty) {
        final List<PartnerMessageAttachment> restoredAtts = <PartnerMessageAttachment>[];
        for (final PersistedChatAttachment att in persisted) {
          Uint8List? bytes;
          if (att.isImage && att.localPath != null && att.localPath!.isNotEmpty) {
            try {
              final File f = File(att.localPath!);
              if (f.existsSync() && f.lengthSync() <= 4 * 1024 * 1024) {
                bytes = f.readAsBytesSync();
              }
            } catch (_) {
              bytes = null;
            }
          }
          restoredAtts.add(PartnerMessageAttachment(name: att.name, isImage: att.isImage, bytes: bytes));
        }
        if (restoredAtts.isNotEmpty) {
          attachmentsBySeq[seq] = List<PartnerMessageAttachment>.unmodifiable(restoredAtts);
        }
      }
    }

    if (historyStore != null) {
      List<PartnerHistoryRowSnapshot>? snapshots;
      try {
        snapshots = historyStore is GuardedSessionHistoryStore
            ? await historyStore.payloadsWithUpdatedAtOf(sessionId)
            : await historyStore.payloadsWithUpdatedAtOf(sessionId);
      } on NoSuchMethodError {
        snapshots = null;
      }
      if (snapshots != null) {
        for (final PartnerHistoryRowSnapshot snap in snapshots) {
          absorbPayload(snap.payload, updatedAt: snap.updatedAt);
        }
      } else {
        final List<Map<String, Object?>> payloads = await historyStore.payloadsOf(sessionId);
        for (final Map<String, Object?> payload in payloads) {
          absorbPayload(payload);
        }
      }
    }

    // 合并窗口里尚未落盘的新增原始条目（同样跳过 digest），确保写库失败或纯内存测试也不丢原文。
    for (final SessionEntry entry in window.entries) {
      if (entry.seq <= 0 || entry.kind == SessionEntryKind.digest) continue;
      verbatimBySeq.putIfAbsent(entry.seq, () => entry);
    }

    final List<SessionEntry> orderedEntries = verbatimBySeq.values.toList()
      ..sort((SessionEntry a, SessionEntry b) => a.seq.compareTo(b.seq));

    final ProposalStore store = ProposalStore(db: layer.partnerDatabase);
    final List<PlanRow> pending = await store.pendingPlansForSession(personaKey: personaKey, sessionId: sessionId);
    final List<String> orphanIds = <String>[];
    for (final PlanRow row in pending) {
      if (seenProposalIds.add(row.id)) {
        allProposalIds.add(row.id);
        orphanIds.add(row.id);
      }
    }
    final Map<String, ConfirmCardState> cardById = <String, ConfirmCardState>{};
    if (allProposalIds.isNotEmpty) {
      final List<ConfirmCardState> loaded = await loadCards(allProposalIds);
      for (final ConfirmCardState c in loaded) {
        cardById[c.planId] = c;
      }
    }
    final Map<int, List<ConfirmCardState>> cardsBySeq = <int, List<ConfirmCardState>>{
      for (final MapEntry<int, List<String>> entry in proposalIdsBySeq.entries)
        entry.key: <ConfirmCardState>[
          for (final String id in entry.value)
            if (cardById[id] != null) cardById[id]!,
        ],
    };
    final List<PartnerMessage> restored = orderedEntries.isEmpty
        ? <PartnerMessage>[]
        : projectSessionEntries(
            orderedEntries,
            emotionIds: emotionIds,
            labels: emotionLabels,
            worklineIdsBySeq: worklineIdsBySeq,
            cardsBySeq: cardsBySeq,
            resultsBySeq: {
              for (final entry in savedBySeq.entries)
                entry.key: await PartnerPresentStore.notes(layer, entry.value),
            },
            createdAtBySeq: createdAtBySeq,
            desktopSeqs:desktopSeqs,
            contextAnchorsBySeq: contextAnchorsBySeq,
            attachmentsBySeq: attachmentsBySeq,
          );
    final List<ConfirmCardState> orphanCards = <ConfirmCardState>[
      for (final String id in orphanIds)
        if (cardById[id] != null) cardById[id]!,
    ];
    if (orphanCards.isEmpty) return restored;
    final List<PartnerMessage> out = List<PartnerMessage>.of(restored);
    for (int i = out.length - 1; i >= 0; i--) {
      if (out[i].fromPartner) {
        final PartnerMessage last = out[i];
        out[i] = PartnerMessage(
          text: last.text,
          fromPartner: last.fromPartner,
          emotionId: last.emotionId,
          cards: <ConfirmCardState>[...last.effectiveCards, ...orphanCards],
          segments: last.segments,
          packVersion: last.packVersion,
          worklineIds: last.worklineIds,
          attachments: last.attachments,
          createdAt: last.createdAt,
          contextAnchor: last.contextAnchor,
          results: last.results,
          kind: last.kind,
          seq: last.seq,
          desktopSeq:last.desktopSeq,
        );
        return out;
      }
    }
    out.add(
      PartnerMessage(
        text: '请确认以下事项：',
        fromPartner: true,
        packVersion: currentManifest?.packVersion,
        cards: orphanCards,
      ),
    );
    return out;
  }

  /// 会话面板与已归档面板要画的两份列表（一次取齐两张表）。
  Future<PartnerChatSessionsData?> loadSessions({
    required String mainSessionId,
    required String ownerPersonaKey,
  }) async {
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null) return null;
    final PartnerDatabase db = layer.partnerDatabase;
    // Read both halves in one SQLite snapshot: a concurrently replaced
    // session cannot pair another owner's new history with our old row.
    return db.transaction(() async {
      // **两次查询取齐**（契约 08 §8.4.1b）：会话表一次，历史一次。
      // 不给每一行单独起一次查询——列表越长，打开越慢，而这里的行数不受控。
      final List<PartnerSessionRow> rows = await (db.select(
        db.partnerSessions,
      )..where((table) => PartnerSessionRegistry.localHistoryOwner(table, ownerPersonaKey))).get();
      // 历史只取这些会话的：主对话行可能不在会话表里（它不落库），但它可能
      // 有历史，所以 id 集合要显式补上它，否则主对话那行的摘要恒为「还没有说话」。
      final Set<String> ids = <String>{mainSessionId, for (final PartnerSessionRow row in rows) row.id};
      final List<SessionHistoryRow> historyRows = await (db.select(
        db.sessionHistory,
      )..where((SessionHistory t) => t.sessionId.isIn(ids) & t.origin.equals(SessionHistoryOrigin.partner))).get();
      final List<PartnerSessionListEntry> entries = buildSessionListEntries(
        sessions: rows,
        historyRows: historyRows,
        mainSessionId: mainSessionId,
      );
      final List<PartnerSessionListEntry> archivedEntries = buildArchivedSessionListEntries(
        sessions: rows,
        historyRows: historyRows,
        mainSessionId: mainSessionId,
      );
      return PartnerChatSessionsData(
        mainSessionId: mainSessionId,
        rows: rows,
        entries: entries,
        archivedEntries: archivedEntries,
        rawTitleOf: <String, String>{for (final PartnerSessionRow row in rows) row.id: row.title},
      );
    });
  }

  /// 让备份口重新装载快照（写库之后调；取不到会话就静默返回）。
  Future<void> refreshBackup(String sessionId) async {
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null) return;
    final PartnerSessionWindowSession session = await partnerSessionWindowCache.acquire(
      db: layer.partnerDatabase,
      sessionId: sessionId,
    );
    await session.refreshBackup();
  }

  /// 清空指定会话的本地历史、窗口缓存与运行器池项。
  Future<bool> clearSessionHistory({required String personaKey, required String sessionId}) async {
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null) return false;
    try {
      await PartnerSessionHistoryStore(layer.partnerDatabase).clearSession(sessionId);
      partnerSessionWindowCache.evict(sessionId);
      await PartnerRunnerPool.shared.evict(personaKey, sessionId);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 每位伙伴只有一条持续主聊；新建旧自建会话的入口已收起。
  Future<bool> createSession(String id, {required String ownerPersonaKey}) async {
    return false;
  }

  /// 旧自建会话只读查看，不再作为可切换的当前私聊。
  Future<bool> isSelectableSelfBuilt(String targetId, {required String ownerPersonaKey}) async {
    return false;
  }

  /// 改会话标题。
  Future<bool> renameSession(String targetId, String title, {required String ownerPersonaKey}) async {
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null || !targetId.startsWith(kSelfBuiltSessionPrefix)) {
      return false;
    }
    return PartnerSessionRegistry.shared.renameSession(
      db: layer.partnerDatabase,
      sessionId: targetId,
      title: title,
      onlyActive: true,
      ownerPersonaKey: ownerPersonaKey,
    );
  }

  /// 本地归档；和宿主已经成功后的尽力记账不是同一回执。
  Future<PartnerLocalSessionArchiveResult> archiveSession(String targetId, {required String ownerPersonaKey}) async {
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null || !targetId.startsWith(kSelfBuiltSessionPrefix)) {
      return PartnerLocalSessionArchiveResult.failed;
    }
    return PartnerSessionRegistry.shared.archiveSessionLocally(
      db: layer.partnerDatabase,
      sessionId: targetId,
      ownerPersonaKey: ownerPersonaKey,
    );
  }

  /// 永久删掉一个已归档会话并定点清理窗口缓存与运行器池。
  Future<bool> deleteArchivedSession({
    required String personaKey,
    required String targetId,
    required PartnerArchivedSessionVersion expected,
  }) async {
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null || !targetId.startsWith(kSelfBuiltSessionPrefix)) {
      return false;
    }
    final bool ok = await PartnerSessionRegistry.shared.deleteSessionLocally(
      db: layer.partnerDatabase,
      sessionId: targetId,
      ownerPersonaKey: personaKey,
      expected: expected,
    );
    if (!ok) return false;
    partnerSessionWindowCache.evict(targetId);
    await PartnerRunnerPool.shared.evict(personaKey, targetId);
    return true;
  }

  /// 主对话的会话 id（面板与投影都要用它把主对话那行补进 id 集合）。
  static String mainSessionIdFor(String personaKey) => PartnerSessionIds.mainConversationFor(personaKey);
}

/// A short-lived navigation decision based on the history index and the caller's page.
class PartnerChatHistoryActions {
  PartnerChatHistoryActions({required this.loader, required this.current, required this.onSwitch});

  final PartnerChatHistoryLoader loader;
  final ({bool attached, String id, String main, String personaKey}) Function() current;
  // Starts synchronously once a selection was verified; waits only for runner cleanup/wiring.
  final Future<void> Function(String id) onSwitch;

  int _viewEpoch = 0;
  int get viewEpoch => _viewEpoch;
  int _intent = 0;
  Completer<void>? _pendingNavigation;

  void invalidateView() {
    _viewEpoch++;
    _intent++;
    _finishNavigation();
  }

  void _finishNavigation() {
    _pendingNavigation?.complete();
    _pendingNavigation = null;
  }

  ({int view, int intent, String owner}) _beginSelection() {
    _finishNavigation();
    return (view: viewEpoch, intent: ++_intent, owner: current().personaKey);
  }

  bool _sameView(int epoch, String owner) {
    final view = current();
    return view.attached && epoch == viewEpoch && view.personaKey == owner;
  }

  bool _isCurrent(({int view, int intent, String owner}) ticket) =>
      _sameView(ticket.view, ticket.owner) && ticket.intent == _intent;

  /// Null is an expired intent; false is an unavailable row for the current intent.
  Future<bool?> select(String nextId) async {
    final ticket = _beginSelection();
    final before = current();
    if (!before.attached) return null;
    if (nextId == before.id) return true;
    final decision = _pendingNavigation = Completer<void>();
    try {
      final bool selectable =
          nextId == before.main || await loader.isSelectableSelfBuilt(nextId, ownerPersonaKey: ticket.owner);
      if (!_isCurrent(ticket)) return null;
      if (!selectable) return false;
      return await _apply(nextId, ticket);
    } finally {
      if (identical(_pendingNavigation, decision)) _finishNavigation();
    }
  }

  Future<bool> rename(String id, String title) {
    final view = current();
    if (!view.attached) return Future<bool>.value(false);
    return loader.renameSession(id, title, ownerPersonaKey: view.personaKey);
  }

  Future<void> create(String id, {required void Function() onFailure}) async {
    final ticket = _beginSelection();
    if (!_isCurrent(ticket)) return;
    final decision = _pendingNavigation = Completer<void>();
    try {
      if (await loader.createSession(id, ownerPersonaKey: ticket.owner)) {
        await _apply(id, ticket);
      } else if (_isCurrent(ticket)) {
        onFailure();
      }
    } finally {
      if (identical(_pendingNavigation, decision)) _finishNavigation();
    }
  }

  Future<bool> _apply(String id, ({int view, int intent, String owner}) ticket) async {
    if (!_isCurrent(ticket)) return false;
    if (id == current().id) return true;
    invalidateView();
    await onSwitch(id);
    return true;
  }

  Future<({PartnerLocalSessionArchiveResult result, int? viewEpoch})> archive(String targetId) async {
    final before = current();
    if (!before.attached) {
      return (result: PartnerLocalSessionArchiveResult.failed, viewEpoch: null);
    }
    final int originView = viewEpoch;
    final owner = before.personaKey;
    final result = await loader.archiveSession(targetId, ownerPersonaKey: owner);
    if (result == PartnerLocalSessionArchiveResult.archived && targetId == before.id) {
      // Let an explicit, in-progress destination resolve first. Merely touching
      // the same row (or choosing a stale row) does not undo a committed archive.
      while (_sameView(originView, owner) && _pendingNavigation != null) {
        await _pendingNavigation!.future;
      }
      if (_sameView(originView, owner) && current().id == targetId) {
        await _apply(before.main, (view: originView, intent: _intent, owner: owner));
        final bool stillOnMain = _sameView(originView + 1, owner) && current().id == before.main;
        return (result: result, viewEpoch: stillOnMain ? viewEpoch : null);
      }
    }
    return (result: result, viewEpoch: _sameView(originView, owner) ? originView : null);
  }
}
