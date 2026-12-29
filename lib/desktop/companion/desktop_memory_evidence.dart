part of 'desktop_memory.dart';

const _manualNote = 'desktop_preference_confirmed';
String _factPath(String id) => '${MemoryArea.environmentFacts.segment}/$id.md';

final class _Preference {
  _Preference(
    this.statement,
    this.seq,
    this.at,
    this.source,
    this.doc,
    this.own,
  );

  final _Statement statement;
  final int seq;
  final DateTime at;
  final String source;
  final MemoryDocument? doc;
  final bool own;

  String get text => statement.text;
  bool get recorded => doc?.status == MemoryStatus.active;
  bool get usable => doc == null || recorded;
  bool get canRetract => recorded && own;
  String get id => recorded ? doc!.id! : 'chat_$seq';

  RpcValues toJson() => {
    'id': id,
    'text': text,
    'source': source,
    'seq': seq,
    'at': at.millisecondsSinceEpoch,
    'correction': statement.correction,
    'recorded': recorded,
    'canRetract': canRetract,
    if (recorded) 'revision': doc!.revision,
  };
}

final class _Evidence {
  _Evidence(this.db, DesktopPaths root, this.persona)
    : history = PartnerSessionHistoryStore(db),
      session = PartnerSessionIds.mainConversationFor(persona),
      store = MemoryStore(
        personasRoot: root.folder('personas').path,
        jail: MemoryPathJail(
          personasRoot: root.folder('personas').path,
          allowedPersonaKeys: {persona},
        ),
      );

  final PartnerDatabase db;
  final PartnerSessionHistoryStore history;
  final MemoryStore store;
  final String persona;
  final String session;

  MemoryValidationContextExtra get context =>
      MemoryValidationContextExtra(knownSessionIds: {session});

  // 目录白名单之外还要拒绝同一根内指向其他伙伴的链接。不存在的目录
  // 只在用户确认时创建，读路径不初始化人格。
  Future<void> _check(String relative) async {
    final jail = store.jail;
    if (!jail.check(persona, relative).ok) throw LocalRpcError.denied;
    var path = store.personasRoot;
    for (final segment in [persona, ...relative.split('/')]) {
      path = p.join(path, segment);
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) break;
      if (type == FileSystemEntityType.link) throw LocalRpcError.denied;
    }
    if (!(await jail.validate(persona, relative)).ok) {
      throw LocalRpcError.denied;
    }
  }

  Future<void> checkWrite(String id) async {
    await _check(_factPath(id));
    await _check('journal/events.md');
    for (var rev = 1; rev <= 3; rev++) {
      await _check('journal/revisions/$id/$rev.md');
    }
  }

  /// 按会话坐标联结。active 也必须回原话取证，绝不拿文件里的归纳当原话。
  /// 状态失效、来源不唯一、同坐标的版本冲突都不能绕道普通历史重新进入。
  Future<Map<int, MemoryDocument?>> _linked() async {
    final result = <int, MemoryDocument?>{};
    final prefix = 'session:$session@';
    for (final area in [
      MemoryArea.environmentFacts,
      MemoryArea.impressions,
      MemoryArea.beliefs,
    ]) {
      await _check('${area.segment}/probe.md');
      for (final path in await store.listArea(persona, area)) {
        if (!store.jail.check(persona, path).ok) continue;
        final raw = await store.readRaw(persona, path);
        final doc = raw == null ? null : MemoryDocument.tryParse(raw);
        if (doc == null || doc.personaKey != persona) continue;
        for (final source in doc.sources ?? const <String>[]) {
          if (!source.startsWith(prefix)) continue;
          final seq = int.tryParse(source.substring(prefix.length));
          if (seq == null || seq <= 0 || source != '$prefix$seq') continue;
          final type = doc.type;
          final valid =
              type != null &&
              MemoryArea.areaOfType(type) == area &&
              path == '${area.segment}/${doc.id}.md';
          result[seq] = valid && !result.containsKey(seq) ? doc : null;
        }
      }
    }
    return result;
  }

  Future<List<_Preference>> latest({Set<String> wanted = const {}}) async {
    await _check('journal/events.md');
    final manual = <String, int>{};
    final deleted = <int>{};
    const prefix = '$_manualNote@';
    DateTime? deletedAt;
    for (final event in await store.readJournal(persona)) {
      if (event.kind == 'write' &&
          event.actorKind == 'manual' &&
          event.note.startsWith(prefix) &&
          event.revision == 1 &&
          event.path == _factPath(event.objectId)) {
        final seq = int.tryParse(event.note.substring(prefix.length));
        if (seq != null && seq > 0) manual[event.objectId] = seq;
      }
      // 用户自己确认的记录只需要按消息号屏蔽，不记原话或其他私人内容。
      // 旧版删除审计缺少消息号时，不从删除前的原话猜测哪些还能使用。
      if (event.kind == kJournalKindDelete ||
          event.kind == kJournalKindForgotten) {
        final seq = manual[event.objectId];
        if (seq != null) {
          deleted.add(seq);
        } else if (deletedAt == null || event.at.isAfter(deletedAt)) {
          deletedAt = event.at;
        }
      }
    }
    final linked = await _linked();
    for (final entry in manual.entries) {
      if (linked[entry.value]?.id != entry.key) deleted.add(entry.value);
    }
    final seen = <String>{};
    final selected = <_Preference>[];
    final shadowed = <int>{};
    // 与对话抽取器的可见性一致，已被摘要替代的行不再当作可见发言。
    await for (final row in _rows(digests: true)) {
      final entry = decodeSessionEntry(row.payload);
      if (entry != null &&
          entry.kind == SessionEntryKind.digest &&
          entry.seq == row.seq &&
          entry.lineage?.contains(row.seq) == true) {
        shadowed.addAll(entry.lineage!);
      }
    }
    await for (final row in _rows(digests: false)) {
      if (wanted.isNotEmpty && seen.containsAll(wanted)) break;
      if (shadowed.contains(row.seq)) continue;
      final text = _original(row);
      if (text == null) continue;
      final statement = _statement(text);
      if (statement == null) continue;
      // 先决定哪个话题已经更新，再检查是否可以展示。撤回、超预算、
      // 证据失效或明确要求停用时，也不让更早的内容顶替回来。
      final covered = statement.topics.any(seen.contains);
      seen.addAll(statement.topics);
      if (covered || statement.withdrawn) continue;

      if (deleted.contains(row.seq)) continue;
      final source = 'session:$session@${row.seq}';
      final doc = linked[row.seq];
      var own = false;
      if (linked.containsKey(row.seq)) {
        if (doc == null) continue;
        final id = doc.id;
        final type = doc.type;
        if (id == null ||
            !RegExp(r'^[a-zA-Z0-9_-]{1,96}$').hasMatch(id) ||
            type == null ||
            !type.isL3 ||
            MemoryType.tryParseIdPrefix(id) != type ||
            (doc.revision ?? 0) < 1 ||
            doc.sources?.length != 1 ||
            doc.sources?.single != source ||
            (doc.body.trim() != text && doc.summary != text)) {
          continue;
        }
        own =
            manual[id] == row.seq &&
            (doc.revision == 1 || doc.revision == 2) &&
            type == MemoryType.environmentFact &&
            doc.body.trim() == text &&
            doc.summary == text;
        // 只允许本人确认后中途退出留下的原样候选重试，没有提升其他候选的权力。
        final retry =
            own && doc.status == MemoryStatus.candidate && doc.revision == 1;
        if (doc.status != MemoryStatus.active && !retry) continue;
      } else if (deletedAt != null && !row.updatedAt.isAfter(deletedAt)) {
        continue;
      }
      selected.add(
        _Preference(statement, row.seq, row.updatedAt, source, doc, own),
      );
    }
    return selected;
  }

  // 原话不按天数或最近轮数截断。按主键分页，稀疏序号只读取实际有行的区间。
  // 不按本次问题预筛，避免漏掉「以后改喝茶」这样未重复旧词的更正。
  Stream<PartnerHistoryRowSnapshot> _rows({required bool digests}) async* {
    final t = db.sessionHistory;
    // SQL 只预选消息类型。来源、身份和发送状态都以历史仓解码后的行核实。
    final marker = digests ? '%"digest"%' : '%"user"%';
    int? before;
    while (true) {
      final page = db.selectOnly(t)
        ..addColumns([t.seq])
        ..where(
          t.sessionId.equals(session) &
              t.origin.equals(SessionHistoryOrigin.partner) &
              t.payload.like(marker),
        )
        ..orderBy([OrderingTerm.desc(t.seq)])
        ..limit(128);
      if (!digests) page.where(t.seq.isBiggerThanValue(0));
      if (before != null) page.where(t.seq.isSmallerThanValue(before));
      final keys = (await page.get()).map((row) => row.read(t.seq)!).toList();
      if (keys.isEmpty) return;
      before = keys.last;
      var i = 0;
      while (i < keys.length) {
        final end = keys[i++];
        var start = end;
        while (i < keys.length && end - keys[i] < 64) {
          start = keys[i++];
        }
        final rows = await history.payloadsInRange(
          session,
          startSeq: start,
          endSeq: end,
          includeDigests: digests,
        );
        for (final row in rows.reversed) {
          yield row;
        }
      }
      if (keys.length < 128) return;
    }
  }

  String? _original(PartnerHistoryRowSnapshot row) {
    final entry = decodeSessionEntry(row.payload);
    if (entry == null ||
        entry.seq != row.seq ||
        entry.kind != SessionEntryKind.user ||
        entry.role != 'user' ||
        row.payload['lineage'] != null ||
        entry.shadowedTokenCount != null) {
      return null;
    }
    final meta = metadataOfPayload(row.payload);
    if (row.payload['metadata'] != null && meta == null) return null;
    if (meta != null) {
      if (meta.containsKey('uiActionReceipt') ||
          meta['desktopWorkRef'] != null ||
          meta['contextAnchor'] != null ||
          (meta['attachments'] != null &&
              (meta['attachments'] is! List ||
                  (meta['attachments']! as List).isNotEmpty))) {
        return null;
      }
      if (meta.containsKey('inputRef')) {
        final ref = InputRef.fromPayload(
          row.payload,
          persona: persona,
          scope: session,
        );
        if (ref == null ||
            ref.quotedItem != null ||
            ref.targetRefs.isNotEmpty) {
          return null;
        }
      }
      if (meta.containsKey('desktopChat')) {
        final turn = meta['desktopChat'];
        // A selected work is a separate source, not a statement about the
        // person. Exclude it before topic deduplication so it cannot replace
        // or withdraw an ordinary conversation's preference either.
        if (turn is! Map ||
            turn['pending'] != false ||
            turn['error'] != null ||
            turn['workId'] != null) {
          return null;
        }
      }
    }
    return entry.text.trim();
  }
}
