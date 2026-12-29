part of 'desktop_history.dart';

typedef _Request = Future<RpcValues> Function(String, RpcValues);

String _partnerText(String raw) =>
    sanitizeUserFacingText(stripStatusBlocks(raw));

class _Entry {
  const _Entry(
    this.id,
    this.at,
    this.text,
    this.fromPartner, {
    this.state,
    this.work,
    this.results = const [],
  });

  final String id;
  final DateTime at;
  final String text;
  final bool fromPartner;
  final String? state;
  final PartnerContextAnchor? work;
  final List<PresentResult> results;

  // chat.read 只保存请用户看草稿的提示。正文和交办去向都以原提案为准。
  static _Entry fromPlan(
    String id,
    DateTime at,
    String planId,
    RpcValues plan,
  ) {
    plan = displayDesktopPlan(plan);
    final title = _partnerText(plan['title'] as String);
    final body = _partnerText(plan['body'] as String);
    if (plan['planId'] != planId ||
        title.trim().isEmpty ||
        body.trim().isEmpty) {
      throw const FormatException();
    }
    final kind = switch (plan['kind']) {
      'work' => '交办',
      'revise' => '更新交办',
      'task' => '待办',
      'note' => '笔记',
      'collection' => '收藏资料',
      _ => throw const FormatException(),
    };
    final status = switch (plan['status']) {
      'committed' => '已确认',
      'pending' => '待确认',
      'confirming' => '确认中',
      'cancelled' => '已取消',
      'undone' => '已撤销 ${(plan['removedIds'] as List).length} 项',
      'failed' => '未完成',
      _ => '结果待核实',
    };
    final record = plan['recordId'];
    final start = DateTime.tryParse(plan['start'] as String? ?? '');
    final linked =
        plan['status'] == 'committed' &&
        (plan['kind'] == 'work' || plan['kind'] == 'revise');
    return _Entry(
      id,
      at,
      [
        title,
        if (start != null) formatDetailedMessageTimestamp(start),
        body,
      ].join('\n\n'),
      true,
      state: '$kind · $status',
      results: PresentResult.desktopReceipts(plan),
      work: linked && record is String && record.trim().isNotEmpty
          ? PartnerContextAnchor(
              kind: PartnerContextAnchorKind.mission,
              targetId: record,
              badgeLabel: '交办的事',
              title: title,
            )
          : null,
    );
  }
}

/// 一次弹窗内保留翻过的页。搜索从这些页的末尾继续，只留下命中项，
/// 清除关键词就能回到原本在读的那一页。
class _HistoryFeed {
  _HistoryFeed() : pattern = null;

  _HistoryFeed.search(_HistoryFeed recent, String query)
    : pattern = RegExp(
        RegExp.escape(query),
        caseSensitive: false,
        unicode: true,
      ) {
    if (recent.incomplete) return;
    _append(recent.entries);
    _cursor = recent._cursor;
    done = recent.done;
  }

  final RegExp? pattern;
  final position = Object();
  final entries = <_Entry>[];
  final _seen = <String>{};
  int? _cursor;
  bool done = false;
  bool incomplete = false;
  bool loading = false;
  bool failed = false;

  void _append(Iterable<_Entry> rows) {
    for (final row in rows) {
      if ((pattern?.hasMatch(row.text) ?? true) && _seen.add(row.id)) {
        entries.add(row);
      }
    }
  }

  Future<void> readPage(
    String persona,
    _Request request,
    bool Function() current,
  ) async {
    if (persona.trim().isEmpty) throw const FormatException();
    final page = await request('chat.read', {
      'personaId': persona,
      'chatId': 'main',
      'limit': 80,
      'cursor': ?_cursor,
    });
    if (!current()) return;
    final next = page['cursor'] as int?;
    // 字节上限会提前截页。只有游标能说明是否还有更早的消息。
    if (next != null && (next <= 0 || (_cursor != null && next >= _cursor!))) {
      throw const FormatException();
    }
    final batch = <_Entry>[];
    var missing = false;
    for (final item in (page['items'] as List).cast<RpcValues>().reversed) {
      final id = item['id'] as String;
      final at = DateTime.fromMillisecondsSinceEpoch(item['at'] as int);
      final role = item['role'];
      if (id.trim().isEmpty || (role != 'user' && role != 'assistant')) {
        throw const FormatException();
      }
      if (_seen.contains(id)) continue;
      final planId = item['planId'];
      if (planId == null) {
        final raw = item['text'] as String;
        final text = role == 'assistant' ? _partnerText(raw) : raw;
        if (text.trim().isNotEmpty) {
          batch.add(_Entry(id, at, text, role == 'assistant'));
        }
        continue;
      }
      if (role != 'assistant' || planId is! String || planId.isEmpty) {
        missing = true;
        continue;
      }
      try {
        final plan = await request('companion.plan', {
          'personaId': persona,
          'planId': planId,
        });
        if (!current()) return;
        batch.add(_Entry.fromPlan(id, at, planId, plan));
      } catch (_) {
        if (!current()) return;
        // 一份草稿不可读时，保留同页其他原话，不使用占位提示替代。
        missing = true;
      }
    }
    _append(batch);
    incomplete = incomplete || missing;
    _cursor = next;
    done = next == null;
  }
}
