import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/partner/persona_keys.dart';
import '../../data/db/databases.dart';
import '../../data/db/tables.dart';
import '../../data/memory/memory_store.dart' show MemorySearchMatcher;
import '../../data/session_history_store.dart';
import '../../router/acp_kernel/acp_prompts.dart' show kAcpDisclaimerLines;
import '../../router/input_ref.dart';
import '../../router/session_entry_json.dart';
import '../../router/session_registry.dart';
import '../../router/session_window.dart';
import '../../router/standing_budget.dart';

/// 只使用调用方已打开的当前用户库。切换用户或伙伴时随聊天服务重建。
/// 这里检索的是原话，不写入心智文件，也不从用户目录猜测记忆库路径。
final class DesktopRecall {
  DesktopRecall({required PartnerDatabase database, required String persona})
    : _database = database,
      _history = PartnerSessionHistoryStore(database),
      _persona = persona.trim();

  final PartnerDatabase _database;
  final PartnerSessionHistoryStore _history;
  final String _persona;

  static const _budget = StandingBudget();
  static const _maxQuotes = 3;

  /// 供调用方置于历史前的用户态摘录。recent 只用于去重，不作为证据。
  Future<String> forTurn(
    String current, {
    List<String> recent = const [],
    bool Function(String)? exclude,
  }) async {
    // mainConversationFor 对空值或不可用角色有默认回退。这里不能借用默认角色。
    if (_persona.isEmpty ||
        !PartnerPersonaKeys.isAvailable(_persona) ||
        _unsafeRef.hasMatch(_persona)) {
      return '';
    }
    final terms = _terms(current);
    if (terms.isEmpty) return '';
    // 本轮明确改口时不再为它补旧说法。
    if (_correction.hasMatch(current) && !_question.hasMatch(current.trim())) {
      return '';
    }
    final session = PartnerSessionIds.mainConversationFor(_persona);
    final query = terms.join(' ');
    final seen = {_key(current), ...recent.map(_key)};
    final corrected = <String>{};

    final hits = <({int seq, String line, bool correction, double score})>[];
    await for (final row in _candidates(session, terms)) {
      final text = _original(row, session);
      if (text == null || _question.hasMatch(text) || _request.hasMatch(text)) {
        continue;
      }
      if (exclude?.call(text) == true) continue;
      final lower = text.toLowerCase();
      final shared = terms.where(lower.contains).toList();
      if (shared.isEmpty || shared.any(corrected.contains)) continue;

      // 按事件号倒序处理。更正即使已在最近对话里，也必须拦住被替换的旧说法。
      final correction = _correction.hasMatch(text);
      if (correction) corrected.addAll(shared);
      if (text.length > _budget.itemChars || !seen.add(_key(text))) continue;

      final match = MemorySearchMatcher.match(
        query: query,
        summary: '',
        body: text,
      );
      if (match == null) continue;
      final line = 'session:$session@${row.seq} [user] ${_quote(text)}';
      // 不截断原话，避免把末尾的否定或更正裁掉。
      if (line.length > _budget.itemChars) continue;
      hits.add((
        seq: row.seq,
        line: line,
        correction: correction,
        score: match.score,
      ));
    }
    if (hits.isEmpty) return '';
    hits.sort((a, b) {
      if (a.correction != b.correction) return a.correction ? -1 : 1;
      if (!a.correction) {
        final byScore = b.score.compareTo(a.score);
        if (byScore != 0) return byScore;
      }
      return b.seq.compareTo(a.seq);
    });

    final result = StringBuffer(kAcpDisclaimerLines.join('\n'));
    var count = 0;
    for (final hit in hits) {
      if (result.length + 1 + hit.line.length > _budget.recallChars) continue;
      result.write('\n${hit.line}');
      if (++count == _maxQuotes) break;
    }
    return count == 0 ? '' : result.toString();
  }

  // 只从当前主对话筛选正序号，限制候选数量，不按日期截断。
  // 元数据也可能命中 LIKE，回读时只用原话判断相关性。
  Stream<PartnerHistoryRowSnapshot> _candidates(
    String session,
    List<String> terms,
  ) async* {
    final t = _database.sessionHistory;
    final matches = terms
        .map<Expression<bool>>((term) => t.payload.like('%$term%'))
        .reduce((a, b) => a | b);
    final keys = _database.selectOnly(t)
      ..addColumns([t.seq])
      ..where(
        t.sessionId.equals(session) &
            t.origin.equals(SessionHistoryOrigin.partner) &
            t.seq.isBiggerThanValue(0) &
            matches,
      )
      ..orderBy([OrderingTerm.desc(t.seq)])
      ..limit(128);
    final seqs = (await keys.get()).map((row) => row.read(t.seq)!).toList();

    // 合并相邻坐标，跳过空洞。原文只经伙伴历史仓读取、解码。
    var i = 0;
    while (i < seqs.length) {
      final end = seqs[i++];
      var start = end;
      while (i < seqs.length && end - seqs[i] < 32 && start - seqs[i] <= 3) {
        start = seqs[i++];
      }
      final rows = await _history.payloadsInRange(
        session,
        startSeq: start,
        endSeq: end,
      );
      for (final row in rows.reversed) {
        yield row;
      }
    }
  }

  String? _original(PartnerHistoryRowSnapshot row, String session) {
    final entry = decodeSessionEntry(row.payload);
    if (entry == null ||
        entry.seq != row.seq ||
        entry.kind != SessionEntryKind.user ||
        entry.role != 'user' ||
        entry.lineage != null) {
      return null;
    }
    final meta = metadataOfPayload(row.payload);
    if (row.payload['metadata'] != null && meta == null) return null;
    if (meta != null) {
      if (meta.containsKey('uiActionReceipt') ||
          meta['desktopWorkRef'] != null ||
          meta['contextAnchor'] != null) {
        return null;
      }
      if (meta.containsKey('inputRef')) {
        final ref = InputRef.fromPayload(
          row.payload,
          persona: _persona,
          scope: session,
        );
        if (ref == null ||
            ref.quotedItem != null ||
            ref.targetRefs.isNotEmpty) {
          return null;
        }
      }
      // 兼容没有 desktopChat 的旧原话。有发送状态时，只收成功结束的轮次。
      if (meta.containsKey('desktopChat')) {
        final turn = meta['desktopChat'];
        // Explicit work exchanges belong to that work's history, not to a
        // reusable personal preference or a different project's recall.
        if (turn is! Map ||
            turn['pending'] != false ||
            turn['error'] != null ||
            turn['workId'] != null) {
          return null;
        }
      }
    }
    final text = entry.text.trim();
    return text.isEmpty ? null : text;
  }
}

// 先移除询问记忆的套话，避免仅凭「还记得」「之前」翻出不相干的私聊。
// 仅允许可直接用于 LIKE 的字词，拒绝单字、标点和通配符。
final _filler = RegExp(
  r'还记不记得|记不记得|还记得|记得|我之前|我上次|以前|之前|上次|刚才|说过|提过|'
  r'告诉我|帮我|请问|一下|什么|哪个|哪种|怎么|能不能|可以|喜欢|偏好|我的|你的|我想|你能|知道|'
  r'\b(?:i|me|my|you|your|we|our|remember|please|like|prefer|about)\b',
  caseSensitive: false,
);
final _term = RegExp(r'^[a-z0-9\u4e00-\u9fff]{2,64}$');
List<String> _terms(String text) =>
    MemorySearchMatcher.tokenize(text.replaceAll(_filler, ' '))
        .where(_term.hasMatch)
        .toList(growable: false);

final _question = RegExp(r'[?？]\s*$|[吗么呢嘛][。！!]?$');
final _request = RegExp(
  r'^(?:请问|帮我|请帮|麻烦你|能否|能不能|可不可以|请你查|can you\b|could you\b)',
  caseSensitive: false,
);
final _correction = RegExp(
  r'纠正|更正|说错|记错|写错|^不对|改成|改为|改喝|改用|换成|改叫|以后叫|现在只|不再|别再|'
  r'不是.{0,32}(?:而是|是)|\b(?:correction|actually|instead|no longer)\b',
  caseSensitive: false,
);
final _unsafeRef = RegExp(r'[\s\x00-\x1f<>\[\]@"\\/]');
final _spacing = RegExp(r'\s+|[。.!！?？]+$');
String _key(String text) => text.trim().toLowerCase().replaceAll(_spacing, '');

// 每条原话独占一行，换行、引号及伪造的信封标签均留在字符串内部。
String _quote(String text) =>
    jsonEncode(text)
        .replaceAll('<', r'\u003c')
        .replaceAll('>', r'\u003e')
        .replaceAll('\u2028', r'\u2028')
        .replaceAll('\u2029', r'\u2029');
