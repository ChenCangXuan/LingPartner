part of 'codex_protocol.dart';

const int maxCodexPendingDispatchEchoes = 256;
const int maxCodexRecordedTurnEnds = 64;
const int codexUserMessageOrdinal = 0;
const int _maxCodexSeenEchoes = 2 * maxCodexPendingDispatchEchoes;
const int _maxSafeInteger = 9007199254740991;

/// Codex 回显里的用户消息身份。来源必须匹配，线程、回合与序号共同决定归属。
final class CodexUserIdentity {
  const CodexUserIdentity({
    required this.threadId,
    required this.turnId,
    required this.ordinal,
    this.provider = 'codex',
  });

  final String provider;
  final String threadId;
  final String turnId;
  final int ordinal;
}

final class CodexExpectedDispatchReceipt {
  CodexExpectedDispatchReceipt({
    required this.threadId,
    required this.via,
    required this.sequence,
    this.turnId,
    List<String>? runningTurnIds,
  }) : runningTurnIds = runningTurnIds == null || runningTurnIds.isEmpty
           ? null
           : List<String>.unmodifiable(runningTurnIds);

  final String threadId;
  final String via;
  final int sequence;
  final String? turnId;
  final List<String>? runningTurnIds;
}

final class CodexDispatchTurn {
  const CodexDispatchTurn({
    required this.threadId,
    required this.turnId,
    required this.via,
  });

  final String threadId;
  final String turnId;
  final String via;
}

final class CodexDispatchArm {
  CodexExpectedDispatchReceipt? expected;
  CodexDispatchTurn? turn;
  bool turnEnded = false;
}

/// 只有已结束的旧发送能被移走，给新发送让出回执位置。
bool ensureCodexDispatchEchoCapacity(
  Map<String, CodexDispatchArm> armed,
  bool Function(String id) forget,
) {
  if (armed.length < maxCodexPendingDispatchEchoes) return true;
  for (final entry in armed.entries) {
    if (entry.value.turnEnded) return forget(entry.key);
  }
  return false;
}

final class _CodexDispatchAttempt {
  const _CodexDispatchAttempt({required this.entry, required this.expected});

  final CodexDispatchArm entry;
  final CodexExpectedDispatchReceipt expected;
}

final class _CodexPendingEcho {
  const _CodexPendingEcho({required this.identity, required this.attempts});

  final CodexUserIdentity identity;
  final Map<String, _CodexDispatchAttempt> attempts;
}

final class _CodexReceiptResolution {
  const _CodexReceiptResolution.pending() : pending = true, id = null;
  const _CodexReceiptResolution.value(this.id) : pending = false;

  final bool pending;
  final String? id;
}

final class CodexReadyReceipt {
  const CodexReadyReceipt({required this.id, required this.identity});

  final String id;
  final CodexUserIdentity identity;
}

final class CodexDispatchEcho {
  const CodexDispatchEcho({
    required this.clientMessageId,
    required this.identity,
  });

  final String clientMessageId;
  final CodexUserIdentity identity;
}

/// 把发送记录与 Codex 回显关联起来。缺少明确证据时保持待定，不凭缺失推断送达。
final class CodexDispatchReceiptCorrelation {
  CodexDispatchReceiptCorrelation(this._armed, this._nextSequence);

  final Map<String, CodexDispatchArm> _armed;
  final int Function() _nextSequence;
  final _waiting = <String, _CodexPendingEcho>{};
  final _seen = <String, String?>{};
  final _firstEchoes = <String, String>{};
  final _echoedJoins = <String, String>{};

  static String _turnKey(String threadId, String turnId) =>
      jsonEncode([threadId, turnId]);

  /// 发送实际进入回合的方式。原本按新回合发出、却落在已在运行的回合里，就是中途加入。
  String? sentVia(String id, [String? echoTurnId]) {
    final entry = _armed[id];
    final via = entry?.turn?.via ?? entry?.expected?.via;
    return via == 'start' &&
            echoTurnId != null &&
            (entry?.expected?.runningTurnIds?.contains(echoTurnId) ?? false)
        ? 'steer'
        : via;
  }

  bool _belongsToTurn(CodexDispatchTurn turn, CodexUserIdentity identity) =>
      turn.threadId == identity.threadId && turn.turnId == identity.turnId;

  String? _explicitReceipt(CodexUserIdentity identity, String clientId) {
    final entry = _armed[clientId];
    final expected = entry?.expected;
    if (entry == null ||
        expected == null ||
        expected.threadId != identity.threadId) {
      return null;
    }
    if (expected.turnId != null && expected.turnId != identity.turnId) {
      return null;
    }
    final turn = entry.turn;
    if (turn != null && !_belongsToTurn(turn, identity)) return null;
    return clientId;
  }

  _CodexReceiptResolution _resolve(_CodexPendingEcho echo) {
    String? candidate;
    var awaitingReply = false;
    for (final item in echo.attempts.entries) {
      final id = item.key;
      final attempt = item.value;
      if (!identical(attempt.entry.expected, attempt.expected)) continue;
      final turn = attempt.entry.turn;
      if (turn != null) {
        if (!_belongsToTurn(turn, echo.identity)) continue;
        if (candidate != null) return const _CodexReceiptResolution.value(null);
        candidate = id;
      } else {
        awaitingReply = true;
      }
    }
    if (awaitingReply) return const _CodexReceiptResolution.pending();
    final matches =
        candidate != null &&
        identical(_armed[candidate], echo.attempts[candidate]!.entry);
    return _CodexReceiptResolution.value(matches ? candidate : null);
  }

  void _remember(String key, String? id) {
    _seen[key] = id;
    if (_seen.length > _maxCodexSeenEchoes) {
      final oldest = _seen.keys.first;
      _seen.remove(oldest);
      _waiting.remove(oldest);
    }
  }

  void expect(
    String id, {
    required String threadId,
    required String via,
    String? turnId,
    List<String>? runningTurnIds,
  }) {
    final entry = _armed[id];
    if (entry == null) return;
    entry.expected = CodexExpectedDispatchReceipt(
      threadId: threadId,
      via: via,
      sequence: _nextSequence(),
      turnId: turnId != null && turnId.isNotEmpty ? turnId : null,
      runningTurnIds: runningTurnIds,
    );
  }

  /// 记录一个回合里最先回显的发送；后来者按中途加入读取，并记住该发送实际进入的方式。
  String? echoedVia(String id, String threadId, String turnId) {
    final entry = _armed[id];
    if (entry == null) {
      if (!_echoedJoins.containsKey(id)) return null;
    } else {
      final expected = entry.expected;
      if (expected == null || expected.threadId != threadId) return null;
      if (expected.turnId != null && expected.turnId != turnId) return null;
      final turn = entry.turn;
      if (turn != null &&
          (turn.threadId != threadId || turn.turnId != turnId)) {
        return null;
      }
    }
    final key = _turnKey(threadId, turnId);
    final first = _firstEchoes[key];
    if (first == null) {
      _firstEchoes[key] = id;
      if (_firstEchoes.length > maxCodexPendingDispatchEchoes) {
        _firstEchoes.remove(_firstEchoes.keys.first);
      }
    }
    final via = sentVia(id, turnId) ?? _echoedJoins[id];
    final taken = via == 'start' && first != null && first != id
        ? 'steer'
        : via;
    if (taken != null) {
      _echoedJoins[id] = taken;
      if (_echoedJoins.length > maxCodexPendingDispatchEchoes) {
        _echoedJoins.remove(_echoedJoins.keys.first);
      }
    }
    return taken;
  }

  /// 优先采用回显携带的客户端编号；否则按线程、回合、消息、序号和发送方式匹配。
  String? receipt(
    CodexUserIdentity identity,
    String itemId,
    String? clientId, [
    int? sequence,
  ]) {
    final atSequence = sequence ?? _maxSafeInteger;
    final key = jsonEncode([identity.threadId, identity.turnId, itemId]);
    if (clientId != null) {
      final valid = _explicitReceipt(identity, clientId);
      if (valid == null) return null;
      _waiting.remove(key);
      _remember(key, valid);
      return valid;
    }
    if (_seen.containsKey(key)) return _seen[key];
    final attempts = <String, _CodexDispatchAttempt>{};
    var deferredForSequence = false;
    final first = _firstEchoes[_turnKey(identity.threadId, identity.turnId)];
    final opener = identity.ordinal == codexUserMessageOrdinal;
    for (final item in _armed.entries) {
      final id = item.key;
      final entry = item.value;
      final expected = entry.expected;
      if (expected == null) continue;
      if (expected.threadId != identity.threadId) continue;
      final turn = entry.turn;
      if (turn != null && !_belongsToTurn(turn, identity)) continue;
      if (turn == null &&
          expected.turnId != null &&
          expected.turnId != identity.turnId) {
        continue;
      }
      if (expected.sequence > atSequence) {
        deferredForSequence = true;
        continue;
      }
      final starts =
          sentVia(id, identity.turnId) == 'start' &&
          (first == null || first == id);
      if (starts == opener) {
        attempts[id] = _CodexDispatchAttempt(entry: entry, expected: expected);
      }
    }
    if (attempts.isEmpty && deferredForSequence) return null;
    final echo = _CodexPendingEcho(identity: identity, attempts: attempts);
    final resolved = _resolve(echo);
    _remember(key, resolved.id);
    if (resolved.pending) {
      _waiting[key] = echo;
      if (_waiting.length > maxCodexRecordedTurnEnds) {
        _waiting.remove(_waiting.keys.first);
      }
      return null;
    }
    return resolved.id;
  }

  /// 取出此刻已有明确归属的待定回执；仍缺回复的继续保留。
  List<CodexReadyReceipt> takeReady() {
    final ready = <CodexReadyReceipt>[];
    for (final key in _waiting.keys.toList()) {
      final echo = _waiting[key];
      if (echo == null) continue;
      final resolved = _resolve(echo);
      if (resolved.pending) continue;
      _waiting.remove(key);
      if (resolved.id != null) {
        _remember(key, resolved.id);
        ready.add(CodexReadyReceipt(id: resolved.id!, identity: echo.identity));
      }
    }
    return ready;
  }

  void clear() {
    _waiting.clear();
    _seen.clear();
    _firstEchoes.clear();
    _echoedJoins.clear();
  }
}

String? _readCodexEventThreadId(Object? params) {
  final row = CodexProtocol.object(params);
  return _nonEmpty(CodexProtocol.object(row?['thread'])?['id']) ??
      _nonEmpty(row?['threadId']);
}

/// 读取一条用户消息回显的归属。来源不符、类型不符或缺少回合时只保留显式客户端编号。
CodexDispatchEcho? readCodexDispatchEcho({
  required CodexObject item,
  required CodexUserIdentity identity,
  CodexDispatchReceiptCorrelation? echoes,
  ({Object? params, int? dispatchSequenceAtReceipt})? event,
}) {
  if (item['type'] != 'userMessage' || identity.provider != 'codex') {
    return null;
  }
  if (identity.threadId.isEmpty || identity.turnId.isEmpty) return null;
  final rawClientId = item['clientId'];
  final clientId = rawClientId is String && rawClientId.isNotEmpty
      ? rawClientId
      : null;
  if (event != null) {
    final eventThreadId = _readCodexEventThreadId(event.params);
    final eventTurnId = CodexTurnFacts.read(event.params).turnId;
    if (eventThreadId != null && eventThreadId != identity.threadId) {
      return null;
    }
    if (eventTurnId != null && eventTurnId != identity.turnId) return null;
    if (eventTurnId == null) {
      if (clientId == null) return null;
      if (echoes == null) {
        return CodexDispatchEcho(clientMessageId: clientId, identity: identity);
      }
      final valid = echoes._explicitReceipt(identity, clientId);
      return valid == null
          ? null
          : CodexDispatchEcho(clientMessageId: valid, identity: identity);
    }
  }
  final String? clientMessageId;
  if (echoes != null) {
    final itemId = item['id'];
    if (itemId is! String) return null;
    clientMessageId = echoes.receipt(
      identity,
      itemId,
      clientId,
      event?.dispatchSequenceAtReceipt,
    );
  } else {
    clientMessageId = clientId;
  }
  if (clientMessageId == null || clientMessageId.isEmpty) return null;
  return CodexDispatchEcho(
    clientMessageId: clientMessageId,
    identity: identity,
  );
}
