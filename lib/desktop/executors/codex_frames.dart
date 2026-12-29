part of 'codex_protocol.dart';

/// 首参是合并结果，末条原件只用于定位和诊断。
typedef CodexFrame = ({CodexObject record, CodexObject last, int lines});

String _withoutEscapes(String text) {
  var i = 0;
  final limit = text.length.clamp(0, 65536);
  while (i < limit && text.codeUnitAt(i) == 27) {
    if (++i >= limit) return text;
    final start = text[i++];
    if (const {']', 'P', 'X', '^', '_'}.contains(start)) {
      var ended = false;
      while (i < limit) {
        final c = text.codeUnitAt(i++);
        if (c == 7 && start == ']') {
          ended = true;
          break;
        }
        if (c == 27 && i < limit && text.codeUnitAt(i) == 92) {
          i++;
          ended = true;
          break;
        }
      }
      if (!ended) return text;
    } else {
      if (start == '[') {
        while (i < limit &&
            text.codeUnitAt(i) >= 48 &&
            text.codeUnitAt(i) <= 63) {
          i++;
        }
      } else {
        i--;
      }
      while (i < limit &&
          text.codeUnitAt(i) >= 32 &&
          text.codeUnitAt(i) <= 47) {
        i++;
      }
      if (i >= limit ||
          text.codeUnitAt(i) < (start == '[' ? 64 : 48) ||
          text.codeUnitAt(i) > 126) {
        return text;
      }
      i++;
    }
  }
  return i > 0 && i < text.length && text[i] == '{' ? text.substring(i) : text;
}

typedef _DeltaKey = ({String thread, String turn, String item});

_DeltaKey? _delta(CodexObject row) {
  if (row.length != 2 || row['method'] != 'item/agentMessage/delta') {
    return null;
  }
  final p = CodexProtocol.object(row['params']);
  if (p == null || p.length != 4 || p['delta'] is! String) return null;
  final thread = _nonEmpty(p['threadId']),
      turn = _nonEmpty(p['turnId']),
      item = _nonEmpty(p['itemId']);
  if (thread == null || turn == null || item == null) return null;
  return (thread: thread, turn: turn, item: item);
}

/// 分片只能按字节输入，同一任务内连续的增量由 [flush] 或后续不续接记录合并。
/// 暂停时调用方还应暂停订阅，溢出后需从已确认位置重新获取。
final class CodexFrameReader {
  CodexFrameReader({
    required this.onRecord,
    required this.onRejected,
    this.mergeDeltas = true,
    this.maxLineBytes = 8 * 1024 * 1024,
    this.maxQueuedBytes = 16 * 1024 * 1024,
  }) {
    RangeError.checkValueInInterval(
      maxLineBytes,
      1,
      8 * 1024 * 1024,
      'maxLineBytes',
    );
    RangeError.checkValueInInterval(
      maxQueuedBytes,
      maxLineBytes,
      16 * 1024 * 1024,
      'maxQueuedBytes',
    );
  }

  final void Function(CodexFrame) onRecord;
  final void Function(String) onRejected;
  final bool mergeDeltas;
  final int maxLineBytes, maxQueuedBytes;
  final _line = BytesBuilder();
  final _queue = BytesBuilder();
  bool _discard = false,
      _paused = false,
      _closed = false,
      _busy = false,
      _overflow = false;
  bool _recovery = false;
  bool get requiresRecovery => _recovery;
  bool get paused => _paused;
  int get bufferedBytes =>
      _line.length + _queue.length + _heldBytes + (_deferred?.size ?? 0);
  ({CodexObject? record, String? error, int size})? _deferred;
  _DeltaKey? _held;
  CodexObject? _last;
  final _text = StringBuffer();
  int _lines = 0, _heldBytes = 0;

  /// 在当前任务结束时提交仍可续接的增量段。
  void flush() {
    _checkOpen();
    if (_paused) return;
    _busy = true;
    try {
      _flush();
    } finally {
      _busy = false;
    }
  }

  void pause() => _paused = true;

  void _checkOpen() {
    if (_closed || _overflow || _busy) throw StateError('reader unavailable');
  }

  void resume() {
    _checkOpen();
    if (!_paused) return;
    _paused = false;
    _busy = true;
    try {
      final pending = _deferred;
      _deferred = null;
      if (pending != null) _accept(pending.record, pending.error, pending.size);
      if (!_paused && !_overflow) _consume(_queue.takeBytes());
    } finally {
      _busy = false;
    }
  }

  void add(List<int> bytes) {
    _checkOpen();
    _busy = true;
    try {
      _consume(bytes);
    } finally {
      _busy = false;
    }
  }

  void _stop() {
    _overflow = true;
    _recovery = true;
    _queue.clear();
    _line.clear();
    _deferred = null;
    _clearRun();
    onRejected('queue-overflow');
  }

  void _consume(List<int> bytes) {
    var i = 0;
    while (i < bytes.length) {
      if (_paused) {
        if (bytes.length - i > maxQueuedBytes - bufferedBytes) return _stop();
        _queue.add(bytes.sublist(i));
        return;
      }
      final lf = bytes.indexOf(10, i);
      final end = lf < 0 ? bytes.length : lf;
      final size = end - i;
      if (!_discard) {
        if (size > maxLineBytes - _line.length) {
          _line.clear();
          _discard = true;
          _accept(null, 'line-too-long', 0);
        } else {
          if (size > maxQueuedBytes - bufferedBytes) return _stop();
          if (size > 0) _line.add(bytes.sublist(i, end));
          if (lf >= 0) _parse(_line.takeBytes());
        }
      }
      if (lf < 0) break;
      _discard = false;
      i = lf + 1;
    }
  }

  void _parse(Uint8List raw) {
    final String text;
    try {
      text = _withoutEscapes(utf8.decode(raw));
    } on FormatException {
      _accept(null, 'invalid-utf8', 0);
      return;
    }
    if (text.trim().isEmpty) return;
    final CodexObject? value;
    try {
      _checkObjectKeys(text);
      value = CodexProtocol.object(jsonDecode(text));
    } on FormatException catch (e) {
      final reason =
          const {
            'nesting-limit',
            'key-limit',
            'duplicate-key',
          }.contains(e.message)
          ? e.message
          : 'invalid-json';
      _accept(null, reason, 0);
      return;
    }
    _accept(value, value == null ? 'not-object' : null, raw.length);
  }

  void _accept(CodexObject? record, String? error, int size) {
    final key = mergeDeltas && record != null ? _delta(record) : null;
    if (_held != null &&
        (key != _held ||
            _lines >= 256 ||
            _text.length >= 65536 ||
            _heldBytes + size > maxLineBytes)) {
      _flush();
      if (_paused) {
        _deferred = (record: record, error: error, size: size);
        return;
      }
    }
    if (record == null) {
      _recovery = true;
      onRejected(error!);
    } else if (key == null) {
      onRecord((record: record, last: record, lines: 1));
    } else {
      _held = key;
      _last = record;
      _lines++;
      _heldBytes += size;
      _text.write(CodexProtocol.object(record['params'])!['delta'] as String);
    }
  }

  void _clearRun() {
    _held = null;
    _last = null;
    _lines = 0;
    _heldBytes = 0;
    _text.clear();
  }

  void _flush() {
    final last = _last;
    if (last == null) return;
    final record = _lines == 1
        ? last
        : <String, Object?>{
            ...last,
            'params': <String, Object?>{
              ...CodexProtocol.object(last['params'])!,
              'delta': _text.toString(),
            },
          };
    final count = _lines;
    _clearRun();
    onRecord((record: record, last: last, lines: count));
  }

  /// 末尾未换行片段只可诊断，不能转交给请求处理器。
  String finish() {
    _checkOpen();
    if (_paused) throw StateError('resume before closing');
    _closed = true;
    _flush();
    if (_line.isEmpty) return '';
    _recovery = true;
    try {
      return utf8.decode(_line.takeBytes());
    } on FormatException {
      onRejected('invalid-utf8');
      return '';
    }
  }
}

/// 仅中继输入使用此计数。出现丢行时观测位置和可确认位置分离。
final class CodexRelayProgress {
  static const int defaultMaxPendingRecords = 65536;

  CodexRelayProgress({this.maxPendingRecords = defaultMaxPendingRecords}) {
    if (maxPendingRecords < 1) {
      throw RangeError.value(
        maxPendingRecords,
        'maxPendingRecords',
        'must be positive',
      );
    }
  }

  final int maxPendingRecords;
  final _pending = ListQueue<int>();
  int _through = 0, _pushed = 0;
  bool _lost = false, _unconfirmable = false;
  bool get lost => _lost;
  int get observedThrough => _lost ? _pushed : _through;
  int? get acknowledgeThrough => _lost ? null : _through;
  void pushed(int sequence, {required bool line}) {
    if (sequence < _pushed) {
      _failClosed();
      return;
    }
    _pushed = sequence;
    if (_lost) return;
    if (line) {
      if (_pending.length >= maxPendingRecords) {
        _failClosed();
        return;
      }
      _pending.addLast(sequence);
    } else if (_pending.isEmpty) {
      _through = sequence;
    } else {
      _pending.removeLast();
      _pending.addLast(sequence);
    }
  }

  void consumed([int lines = 1]) {
    if (_lost) return;
    if (lines < 1 || lines > _pending.length) {
      _failClosed();
      return;
    }
    for (var i = 0; i < lines; i++) {
      _through = _pending.removeFirst();
    }
  }

  void loseCount() {
    _pending.clear();
    _lost = true;
  }

  void _failClosed() {
    _pending.clear();
    _lost = true;
    _unconfirmable = true;
  }

  int upTo(int pushedSequence) {
    if (_lost) {
      if (_unconfirmable) {
        return _through < pushedSequence ? _through : pushedSequence;
      }
      return pushedSequence;
    }
    return _through < pushedSequence ? _through : pushedSequence;
  }
}
