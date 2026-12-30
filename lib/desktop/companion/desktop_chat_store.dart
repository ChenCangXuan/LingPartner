part of 'desktop_chat_service.dart';

String _itemId(int seq) => 'chat_$seq';

// Leave space for the RPC envelope (including a 128-character request id),
// status, version and cursor. Measure escaped UTF-8, not Dart code units.
const _pageBytes = WindowsNamedPipe.maxBytes - 512;
int _bytes(Object? value) => utf8.encode(jsonEncode(value)).length;
// Even a failed turn must fit next to its user message. A control character
// in a display error can occupy six escaped bytes.
bool _fitsMessage(String text) =>
    _bytes(text) + 128 + 6 * _maxErrorChars <= _pageBytes;

typedef _Row = PartnerHistoryRowSnapshot;

final class _DesktopChatStore {
  _DesktopChatStore(this._db, String persona)
    : _history = PartnerSessionHistoryStore(_db),
      _session = PartnerSessionIds.mainConversationFor(persona);

  final PartnerDatabase _db;
  final PartnerSessionHistoryStore _history;
  final String _session;

  // Only coordinates survive in memory. Text, timestamps, operation identity
  // and settlement belong to the normal partner entries, never a second log.
  final _reports = <String, int>{};
  final _receipts = <String, int>{};
  bool _opened = false;
  int _tail = 0;
  int _version = 0;
  String? error;

  // (sessionId, seq) is unique even across origins. Reserve occupied keys
  // including damaged rows skipped by the decoder. Never read other payloads.
  Future<int> _lastKey({int? before}) async {
    final t = _db.sessionHistory;
    final keys = _db.selectOnly(t)
      ..addColumns([t.seq])
      ..where(t.sessionId.equals(_session) & t.seq.isBiggerThanValue(0))
      ..orderBy([OrderingTerm.desc(t.seq)])
      ..limit(1);
    if (before != null) keys.where(t.seq.isSmallerThanValue(before));
    return (await keys.getSingleOrNull())?.read(t.seq) ?? 0;
  }

  // A cursor is an exclusive upper bound, stable across concurrent appends.
  // Keep decoding bounded both on cold start and on frequent window polls.
  Stream<_Row> _newest([int cursor = 0]) async* {
    var end = cursor > 0 && cursor <= _tail ? cursor - 1 : _tail;
    while (end > 0) {
      final start = end > 64 ? end - 63 : 1;
      final rows = await _history.payloadsInRange(
        _session,
        startSeq: start,
        endSeq: end,
      );
      for (final row in rows.reversed) {
        yield row;
      }
      if (start == 1) return;
      end = rows.isEmpty ? await _lastKey(before: start) : start - 1;
    }
  }

  static SessionEntry? _spoken(_Row row) {
    final entry = decodeSessionEntry(row.payload);
    if (entry == null || entry.seq != row.seq || entry.text.trim().isEmpty) {
      return null;
    }
    return switch (entry.kind) {
      SessionEntryKind.user when entry.role == 'user' => entry,
      SessionEntryKind.assistant ||
      SessionEntryKind.intermediate when entry.role == 'assistant' => entry,
      _ => null,
    };
  }

  static RpcValues? _turn(_Row row) {
    final value = metadataOfPayload(row.payload)?['desktopChat'];
    return value is RpcValues ? value : null;
  }

  /// An unacknowledged completion after process death is of unknown outcome.
  /// Keep the user row and original receipt, but never replay a model call.
  /// Reads do not mutate history. Only a live in-process job counts as pending.
  Future<void> open() async {
    final latest = await _lastKey();
    if (_opened && latest == _tail) return;
    _tail = latest;
    _version = 0;
    var originals = 0;
    _receipts.clear();
    _reports.clear();
    var latestSend = 0;
    var latestFailure = 0;
    String? failure;
    bool interrupted = false;
    await for (final row in _newest()) {
      originals++;
      final meta = metadataOfPayload(row.payload);
      if (meta?['leadReport'] case final String report) {
        if (_spoken(row)?.kind == SessionEntryKind.assistant) {
          _reports[report] = row.seq;
          final version = meta?['leadReportVersion'];
          if (version is int && version > _version) _version = version;
        }
      }
      final turn = _turn(row);
      if (turn == null || _spoken(row)?.kind != SessionEntryKind.user) continue;
      final operation = turn['operationId'];
      final sent = turn['version'];
      if (operation is! String || sent is! int) continue;
      _receipts[operation] = row.seq;
      if (sent > latestSend) {
        latestSend = sent;
        interrupted = turn['pending'] == true;
      }
      if (sent > _version) _version = sent;
      final settled = turn['settledVersion'];
      if (settled is! int) continue;
      if (settled > _version) _version = settled;
      final message = turn['error'];
      if (message is String && settled > latestFailure) {
        latestFailure = settled;
        failure = message;
      }
    }
    // Occupied keys from another origin are never a chat revision.
    if (originals > _version) _version = originals;
    if (interrupted) {
      _version++;
      error = _interrupted;
    } else {
      error = latestFailure > latestSend ? failure : null;
    }
    _opened = true;
  }

  Future<_Row> _user(int seq) async {
    final rows = await _history.payloadsInRange(
      _session,
      startSeq: seq,
      endSeq: seq,
    );
    if (rows.length != 1 ||
        _spoken(rows.single)?.kind != SessionEntryKind.user) {
      throw LocalRpcError.failed;
    }
    return rows.single;
  }

  static RpcValues _entry(
    int seq,
    String role,
    String text, {
    RpcValues? turn,
    String? workId,
    String? planId,
    int? first,
    int? count,
  }) {
    return encodeSessionEntryWithMetadata(
      SessionEntry(seq: seq, role: role, kind: role, text: text),
      metadata: {
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'desktopChat': ?turn,
        'desktopWorkRef': ?workId,
        if (role == SessionEntryKind.assistant) 'desktopWorkScope': true,
        'desktopPlanId': ?planId,
        'desktopDeliveryFirst': ?first,
        'desktopDeliveryCount': ?count,
      },
    );
  }

  Future<({int seq, bool duplicate})> accept(
    String operation,
    int expected,
    String text,
    String? workId, {
    String? attachmentDigest,
    String? attachmentNotice,
  }) async {
    // 丢回执后沿用原操作。只保存带会话和消息身份的请求摘要与接收说明，
    // 不保存原始字节、提取的文本、路径或单个文件摘要。
    final known = _receipts[operation];
    if (known != null) {
      final row = await _user(known);
      if (_turn(row)?['version'] != expected + 1 ||
          _turn(row)?['workId'] != workId ||
          _turn(row)?['attachmentDigest'] != attachmentDigest ||
          (attachmentDigest != null &&
              _turn(row)?['attachmentNotice'] is! String) ||
          row.payload['text'] != text) {
        throw LocalRpcError.conflict;
      }
      return (seq: known, duplicate: true);
    }
    if (expected != _version) throw LocalRpcError.conflict;
    if ((attachmentDigest == null) != (attachmentNotice == null)) {
      throw LocalRpcError.invalidParams;
    }
    if (!_fitsMessage(text + (attachmentNotice ?? ''))) {
      throw LocalRpcError.tooLarge;
    }

    final seq = _tail + 1;
    final payload = _entry(
      seq,
      SessionEntryKind.user,
      text,
      turn: {
        'operationId': operation,
        'workId': ?workId,
        'attachmentDigest': ?attachmentDigest,
        'attachmentNotice': ?attachmentNotice,
        'version': expected + 1,
        'pending': true,
      },
    );
    await _db.transaction(() async {
      if (await _lastKey() != _tail) throw LocalRpcError.conflict;
      await _history.putAll(_session, {seq: payload});
    });
    _receipts[operation] = seq;
    _tail = seq;
    _version++;
    error = null;
    return (seq: seq, duplicate: false);
  }

  Future<String> reportText(
    String persona,
    String key,
    String messageId,
  ) async {
    if (_session != PartnerSessionIds.mainConversationFor(persona)) {
      throw LocalRpcError.denied;
    }
    final seq = _reports[key];
    if (seq == null || _itemId(seq) != messageId) {
      throw LocalRpcError.unavailable;
    }
    final rows = await _history.payloadsInRange(
      _session,
      startSeq: seq,
      endSeq: seq,
    );
    if (rows.length != 1 ||
        rows.single.seq != seq ||
        metadataOfPayload(rows.single.payload)?['leadReport'] != key) {
      throw LocalRpcError.unavailable;
    }
    final entry = _spoken(rows.single);
    if (entry == null || entry.kind != SessionEntryKind.assistant) {
      throw LocalRpcError.unavailable;
    }
    return entry.text;
  }

  Future<String> appendReport(String key, String text) async {
    final prior = _reports[key];
    if (prior != null) return _itemId(prior);
    final seq = _tail + 1;
    final entry = _entry(seq, SessionEntryKind.assistant, text);
    await _db.transaction(() async {
      if (await _lastKey() != _tail) throw LocalRpcError.conflict;
      await _history.putAll(_session, {
        seq: {
          ...entry,
          'metadata': {
            ...?metadataOfPayload(entry),
            'leadReport': key,
            'leadReportVersion': _version + 1,
          },
        },
      });
    });
    _reports[key] = _tail = seq;
    _version++;
    return _itemId(seq);
  }

  Future<int?> settle(
    int seq,
    String? answer,
    String? failure, {
    String? planId,
    DesktopDeliveryDraft? delivery,
  }) async {
    int? messageSeq;
    var appended = answer == null ? 0 : 1;
    await _db.transaction(() async {
      if (await _lastKey() != _tail) throw LocalRpcError.conflict;
      final user = await _user(seq);
      final turn = _turn(user);
      if (turn == null ||
          turn['pending'] != true ||
          _receipts[turn['operationId']] != seq) {
        throw LocalRpcError.conflict;
      }
      List<String>? ids;
      if (delivery != null) {
        if (planId != null || answer == null || failure != null) {
          throw LocalRpcError.invalidResult;
        }
        ids = await delivery.freeze(turn['operationId'] as String);
        if (ids.length < 2 ||
            ids.length > (delivery.separateWork ? 8 : 3) ||
            ids.toSet().length != ids.length ||
            ids.any((id) => id.isEmpty)) {
          throw LocalRpcError.invalidResult;
        }
        appended = ids.length;
      }
      final completed = <String, Object?>{
        ...turn,
        'pending': false,
        'settledVersion': _version + (appended == 0 ? 1 : appended),
        'error': ?failure,
      };
      final assistantSeq = answer == null ? null : _tail + 1;
      // Original createdAt and seq survive the upsert. Settlement and the
      // assistant's one real, complete message commit together or not at all.
      await _history.putAll(_session, {
        seq: {
          ...user.payload,
          'metadata': {
            ...?metadataOfPayload(user.payload),
            'desktopChat': completed,
          },
        },
        if (assistantSeq != null && answer != null)
          for (var offset = 0; offset < appended; offset++)
            assistantSeq + offset: _entry(
              assistantSeq + offset,
              SessionEntryKind.assistant,
              answer,
              workId: turn['workId'] as String?,
              planId: ids == null ? planId : ids[offset],
              first: ids == null || delivery?.separateWork == true
                  ? null
                  : assistantSeq,
              count: delivery?.separateWork == true ? null : ids?.length,
            ),
      });
      messageSeq = assistantSeq;
    });
    // 版本与持久化的占用序号同进，重开服务不会凭空改变确认所需的版本。
    _tail += appended;
    if (failure != null) error = failure;
    _version += appended == 0 ? 1 : appended;
    return messageSeq;
  }

  Future<List<_Message>> context(
    int userSeq,
    String current,
    List<String> plans,
    String? selected,
  ) async {
    final prior = <_Message>[];
    var chars = 0;
    bool? legacyRepliesSafe;
    await for (final row in _newest()) {
      // The timeline stays whole. Only exchanges in this scope enter the
      // model window, including when the current turn is ordinary chat.
      final entry = _spoken(row);
      if (entry == null) continue;
      final scope = entry.kind == SessionEntryKind.user
          ? (_turn(row)?['workId'])
          : metadataOfPayload(row.payload)?['desktopWorkRef'];
      if (scope != selected) continue;
      if (entry.kind != SessionEntryKind.user &&
          scope == null &&
          metadataOfPayload(row.payload)?['desktopWorkScope'] != true) {
        // Legacy replies have no scope. Infer once from a bounded window;
        // queued questions make the nearest question unreliable. If the
        // window is incomplete or contains work, omit ambiguous replies.
        if (legacyRepliesSafe == null) {
          legacyRepliesSafe = true;
          var checked = 0;
          await for (final earlier in _newest()) {
            if (++checked > 64) {
              legacyRepliesSafe = false;
              break;
            }
            if (_spoken(earlier)?.kind == SessionEntryKind.user &&
                _turn(earlier)?['workId'] != null) {
              legacyRepliesSafe = false;
              break;
            }
          }
        }
        if (legacyRepliesSafe != true) continue;
      }
      if (entry.kind == SessionEntryKind.user) {
        // Later drafts may already be durable while the first reply runs.
        // A failed or interrupted question must not be submitted implicitly.
        final turn = _turn(row);
        if (row.seq >= userSeq ||
            turn?['pending'] == true ||
            turn?['error'] != null) {
          continue;
        }
      }
      chars += entry.text.length;
      if (chars > kKeepWindowChars) break;
      if (entry.role == 'assistant' && prior.length < 16) {
        final plan = metadataOfPayload(row.payload)?['desktopPlanId'];
        if (plan is String) plans.add(plan);
      }
      prior.add((role: entry.role, text: entry.text));
      if (prior.length == kKeepWindowTurns * 2) break;
    }
    return [...prior.reversed, (role: 'user', text: current)];
  }

  // 手机已有自己的原文。同步产生的本机 seq 只用于本机检索，不能再作为
  // 电脑的新回复送回。先过滤再分页，游标和草稿的原始序号不能改写。
  Stream<_Row> _forPhone(int cursor) async* {
    final ready = await _db
        .customSelect(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='lp_sync_rows'",
        )
        .getSingleOrNull();
    if (ready == null) {
      yield* _newest(cursor);
      return;
    }
    var before = cursor > 0 ? cursor : _tail + 1;
    while (before > 1) {
      final rows = await _db
          .customSelect(
            "SELECT h.seq,h.payload,h.updated_at FROM session_history h "
            "WHERE h.session_id=? AND h.origin='partner' AND h.seq>0 AND h.seq<? "
            "AND NOT EXISTS (SELECT 1 FROM lp_sync_rows r WHERE r.kind='session_history' "
            "AND r.local_key=json_array(h.session_id,h.seq) AND r.source_pair IS NOT NULL) "
            "ORDER BY h.seq DESC LIMIT 64",
            variables: [
              Variable.withString(_session),
              Variable.withInt(before),
            ],
          )
          .get();
      for (final row in rows) {
        before = row.read<int>('seq');
        try {
          final body = jsonDecode(row.read<String>('payload'));
          if (body is RpcValues) {
            yield _Row(
              payload: body,
              seq: before,
              updatedAt: row.read<DateTime>('updated_at'),
            );
          }
        } on FormatException {
          continue;
        }
      }
      if (rows.length < 64) return;
    }
  }

  Future<RpcValues> read(
    int limit,
    int cursor, {
    required bool pending,
    bool forPhone = false,
  }) async {
    final items = <RpcValues>[];
    var remaining = _pageBytes - _bytes(error);
    int? oldest;
    bool more = false;
    await for (final row in forPhone ? _forPhone(cursor) : _newest(cursor)) {
      final entry = _spoken(row);
      if (entry == null) continue;
      final stamp =
          metadataOfPayload(row.payload)?['createdAt'] ??
          row.payload['createdAt'];
      final created = stamp is String ? DateTime.tryParse(stamp) : null;
      // 仅展示层拼接接收说明。后续对话上下文仍然只取用户原话。
      final notice = _turn(row)?['attachmentNotice'];
      final meta = metadataOfPayload(row.payload);
      final first = meta?['desktopDeliveryFirst'];
      final count = meta?['desktopDeliveryCount'];
      final member =
          entry.kind == SessionEntryKind.assistant &&
          meta?['desktopPlanId'] is String &&
          first is int &&
          first > 0 &&
          count is int &&
          (count == 2 || count == 3) &&
          row.seq >= first &&
          row.seq < first + count;
      final item = <String, Object?>{
        'role': entry.role,
        'text': notice is String ? entry.text + notice : entry.text,
        'at': (created ?? row.updatedAt).millisecondsSinceEpoch,
        'id': _itemId(row.seq),
        if (member) ...{'deliveryFirst': first, 'deliveryCount': count},
        if (metadataOfPayload(row.payload)?['desktopPlanId']
            case final String planId)
          'planId': planId,
      };
      remaining -= _bytes(item) + 1;
      if (items.length == limit || remaining < 0) {
        if (items.isEmpty) throw LocalRpcError.tooLarge;
        more = true;
        break;
      }
      items.add(item);
      oldest = row.seq;
    }
    return {
      'items': items.reversed.toList(growable: false),
      'version': _version,
      'pending': pending,
      'error': error,
      if (more) 'cursor': oldest,
    };
  }
}
