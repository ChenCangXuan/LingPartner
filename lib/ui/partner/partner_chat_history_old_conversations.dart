part of 'partner_chat_history_loader.dart';

/// 一条旧信详情：只包含本机已经保存的原文和可用附件摘要。
class PartnerConversationHistoryDetail {
  const PartnerConversationHistoryDetail({required this.entry, required this.messages});

  final PartnerConversationHistoryEntry entry;
  final List<PartnerMessage> messages;
}

extension PartnerChatOldConversations on PartnerChatHistoryLoader {
  /// 当前伙伴名下的只读旧往来。主聊不在列表内，跨伙伴和空归属都不进入。
  Future<List<PartnerConversationHistoryEntry>?> loadConversationHistory({
    required String mainSessionId,
    required String ownerPersonaKey,
    PartnerDataLayer? expectedDataLayer,
    bool Function()? isStillCurrent,
  }) async {
    final String owner = ownerPersonaKey.trim();
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null ||
        (expectedDataLayer != null && !identical(layer, expectedDataLayer)) ||
        owner.isEmpty ||
        !layer.personaKeys.contains(owner) ||
        mainSessionId != PartnerSessionIds.mainConversationFor(owner) ||
        !(isStillCurrent?.call() ?? true)) {
      return null;
    }
    final PartnerDatabase db = layer.partnerDatabase;
    final List<PartnerConversationHistoryEntry>? result;
    try {
      result = await db.transaction(() async {
        final List<PartnerSessionRow> rows = await (db.select(
          db.partnerSessions,
        )..where((PartnerSessions table) => PartnerSessionRegistry.localHistoryOwner(table, owner))).get();
        final Set<String> ids = <String>{for (final PartnerSessionRow row in rows) row.id};
        if (ids.isEmpty) return const <PartnerConversationHistoryEntry>[];
        final List<SessionHistoryRow> historyRows =
            await (db.select(db.sessionHistory)..where(
                  (SessionHistory table) =>
                      table.sessionId.isIn(ids) & table.origin.equals(SessionHistoryOrigin.partner),
                ))
                .get();
        return buildConversationHistoryEntries(sessions: rows, historyRows: historyRows, mainSessionId: mainSessionId);
      });
    } on Object {
      if (!(isStillCurrent?.call() ?? true)) return null;
      rethrow;
    }
    if (!(isStillCurrent?.call() ?? true)) return null;
    return result;
  }

  /// 读取一条已核实归属的旧信正文，不碰当前主聊窗口和运行器。
  Future<PartnerConversationHistoryDetail?> loadConversationHistoryDetail({
    required String ownerPersonaKey,
    required String sessionId,
    required String mainSessionId,
    PartnerDataLayer? expectedDataLayer,
    bool Function()? isStillCurrent,
  }) async {
    final String owner = ownerPersonaKey.trim();
    final PartnerDataLayer? layer = dataLayer();
    if (layer == null ||
        (expectedDataLayer != null && !identical(layer, expectedDataLayer)) ||
        owner.isEmpty ||
        !layer.personaKeys.contains(owner) ||
        mainSessionId != PartnerSessionIds.mainConversationFor(owner) ||
        sessionId == mainSessionId ||
        !sessionId.startsWith(kSelfBuiltSessionPrefix) ||
        !(isStillCurrent?.call() ?? true)) {
      return null;
    }
    final PartnerDatabase db = layer.partnerDatabase;
    final PartnerSessionRow? row =
        await (db.select(db.partnerSessions)..where(
              (PartnerSessions table) =>
                  table.id.equals(sessionId) & PartnerSessionRegistry.localHistoryOwner(table, owner),
            ))
            .getSingleOrNull();
    if (row == null) return null;
    final PartnerSessionHistoryStore historyStore = PartnerSessionHistoryStore(db);
    final List<SessionHistoryRow> historyRows =
        await (db.select(db.sessionHistory)..where(
              (SessionHistory table) =>
                  table.sessionId.equals(sessionId) & table.origin.equals(SessionHistoryOrigin.partner),
            ))
            .get();
    final List<PartnerConversationHistoryEntry> entries = buildConversationHistoryEntries(
      sessions: <PartnerSessionRow>[row],
      historyRows: historyRows,
      mainSessionId: mainSessionId,
    );
    if (entries.isEmpty) return null;
    final List<PartnerMessage> messages = await projectWindow(
      layer: layer,
      sessionId: sessionId,
      window: SessionWindow(entries: const <SessionEntry>[]),
      historyStore: historyStore,
      personaKey: owner,
    );
    if (!(isStillCurrent?.call() ?? true)) return null;
    return PartnerConversationHistoryDetail(
      entry: entries.single,
      messages: List<PartnerMessage>.unmodifiable(messages),
    );
  }
}
