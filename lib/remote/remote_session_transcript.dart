/// 首屏缓存 transcript（v1.7 W1）。
///
/// 只读本地缓存出首屏，读完即就绪；活动流从接缝继续喂入。
/// 缓存行 payload 是 seq/time/type/data 四元组，用上游 fromJson 复原，
/// 不在这里另造事件模型。
library;

import 'package:dsh_client/dsh_client.dart' show SessionLogEvent;
import 'package:dshpartner/remote/remote_session_cache.dart';

/// 一条可稳定去重的显示行。itemId 由事件语义派生，key 是稳定行键。
class RemoteMessageItem {
  const RemoteMessageItem({
    required this.seq,
    required this.itemId,
    required this.event,
  });

  /// 从上游事件派生行身份。
  ///
  /// 用户消息按 seq 唯一；助手消息优先用事件数据里的 id；
  /// 工具行按 callId 唯一；其余类型只能按 seq 兜底。
  factory RemoteMessageItem.fromEvent(SessionLogEvent event) {
    final int seq = event.seq;
    final Map<String, Object?> data = event.data;
    final String itemId;
    switch (event.type) {
      case 'user/message':
        itemId = 'u$seq';
      case 'assistant/message':
        final Object? rawId = data['id'];
        itemId = rawId is String && rawId.isNotEmpty ? rawId : 'a$seq';
      case 'tool/call':
        final Object? rawCallId = data['callId'];
        itemId = rawCallId is String && rawCallId.isNotEmpty
            ? 'tc:$rawCallId'
            : 'seq:$seq';
      case 'tool/result':
        final Object? rawMessage = data['message'];
        final Object? msgToolCallId =
            rawMessage is Map ? rawMessage['toolCallId'] : null;
        final Object? rawCallId = msgToolCallId ?? data['callId'];
        itemId = rawCallId is String && rawCallId.isNotEmpty
            ? 'tr:$rawCallId'
            : 'seq:$seq';
      default:
        itemId = 'seq:$seq';
    }
    return RemoteMessageItem(seq: seq, itemId: itemId, event: event);
  }

  final int seq;
  final String itemId;
  final SessionLogEvent event;

  String get key => 'r$seq:$itemId';
}

/// 首屏缓存与流接缝的状态机。
class RemoteSessionTranscript {
  RemoteSessionTranscript(this._cache);

  final RemoteSessionCache _cache;

  /// 会话历史保留窗口（天）。
  static const int kSessionHistoryRetentionDays = 30;

  /// 首屏读取条数。
  static const int kInitialPageSize = 30;

  /// 首屏过滤隐藏压缩帧后期望至少保留的可见消息数。
  static const int kMinVisibleInitialItems = 6;

  /// 首屏可见条目不足时在纯本地缓存内最多额外回溯扫描的 seq 跨度。
  static const int kMaxLocalBacktrackSeqs = 120;

  /// 最多补洞次数。超过仍缺时由界面显示补全提示。
  static const int kMaxGapFillAttempts = 2;

  static const List<String> _kArchivedToolStubPrefixes = <String>[
    '[Output masked; archived at ',
    '[Large tool output persisted; archived at ',
    '[Earlier read of ',
    '[Earlier read-only command ',
  ];

  final List<RemoteMessageItem> _items = <RemoteMessageItem>[];

  /// seq 到乱序待提交项的映射。
  final Map<int, RemoteMessageItem> _pending = <int, RemoteMessageItem>{};

  /// 已见过的 itemId，用于接缝去重（保留先到者）。
  final Set<String> _seenItemIds = <String>{};

  /// 已见过的 seq 锚点（含被隐藏的压缩帧），供接缝流回滚分叉自重置检测。
  final Map<int, ({int timeMs, String type})> _seqAnchors =
      <int, ({int timeMs, String type})>{};

  int _lastSeq = -1;
  int _gapFillAttempts = 0;

  List<RemoteMessageItem> get items =>
      List<RemoteMessageItem>.unmodifiable(_items);

  Iterable<RemoteMessageItem> get pending => _pending.values;

  int get lastSeq => _lastSeq;

  bool get hasGap => _pending.isNotEmpty;

  /// 缺的第一条 seq（无缺口返回 -1）。
  int get gapFrom => hasGap ? _lastSeq + 1 : -1;

  /// 缺的最后一条 seq（无缺口返回 -1）。
  int get gapTo {
    if (!hasGap) return -1;
    int first = _pending.keys.first;
    for (final int seq in _pending.keys) {
      if (seq < first) first = seq;
    }
    return first - 1;
  }

  int get gapFillAttempts => _gapFillAttempts;

  /// 读最近一页缓存。任何失败都降级为空结果，绝不把内部错误抛给界面。
  Future<({
    List<RemoteMessageItem> items,
    bool fromCache,
    int lastSeq,
    bool ready,
  })> loadInitial(
    String sessionId, {
    int? maxSeq,
  }) async {
    final ({
      List<RemoteMessageItem> items,
      bool fromCache,
      int lastSeq,
      bool ready,
    }) empty = (
      items: const <RemoteMessageItem>[],
      fromCache: false,
      lastSeq: -1,
      ready: true,
    );
    try {
      final int? cursor = await _cache.cursorOf(sessionId);
      final int to = maxSeq ?? (cursor ?? -1);
      _resetState(lastSeq: -1);
      if (to < 0) return empty;

      int windowTo = to;
      int windowFrom = to - (kInitialPageSize - 1);
      if (windowFrom < 0) windowFrom = 0;

      final Map<int, SessionLogEvent> collectedBySeq = <int, SessionLogEvent>{};
      int extraScanned = 0;
      List<RemoteMessageItem> visible = const <RemoteMessageItem>[];

      while (true) {
        final List<Object> rows = await _cache.range(
          sessionId,
          from: windowFrom,
          to: windowTo,
        );
        for (final Object row in rows) {
          final SessionLogEvent? event = _decodeEvent(row);
          if (event == null) continue;
          collectedBySeq[event.seq] = event;
        }
        visible = _rebuildVisibleFrom(collectedBySeq);
        if (visible.length >= kMinVisibleInitialItems ||
            windowFrom == 0 ||
            extraScanned >= kMaxLocalBacktrackSeqs) {
          break;
        }
        final int nextTo = windowFrom - 1;
        final int step = (kMaxLocalBacktrackSeqs - extraScanned) < kInitialPageSize
            ? (kMaxLocalBacktrackSeqs - extraScanned)
            : kInitialPageSize;
        int nextFrom = nextTo - (step - 1);
        if (nextFrom < 0) nextFrom = 0;
        extraScanned += nextTo - nextFrom + 1;
        windowTo = nextTo;
        windowFrom = nextFrom;
      }

      _items.addAll(visible);
      return (
        items: List<RemoteMessageItem>.unmodifiable(_items),
        fromCache: _items.isNotEmpty || _lastSeq >= 0,
        lastSeq: _lastSeq,
        ready: true,
      );
    } on Object {
      return empty;
    }
  }

  List<RemoteMessageItem> _rebuildVisibleFrom(Map<int, SessionLogEvent> bySeq) {
    _items.clear();
    _pending.clear();
    _seenItemIds.clear();
    _seqAnchors.clear();
    _lastSeq = -1;
    _gapFillAttempts = 0;

    final List<SessionLogEvent> ordered = bySeq.values.toList()
      ..sort((SessionLogEvent a, SessionLogEvent b) => a.seq.compareTo(b.seq));
    final Set<String> seenToolCallIds = <String>{};
    final List<RemoteMessageItem> parsed = <RemoteMessageItem>[];
    SessionLogEvent? prev;

    for (final SessionLogEvent event in ordered) {
      _recordAnchor(event);
      if (event.seq > _lastSeq) _lastSeq = event.seq;
      if (event.type == 'tool/call') {
        final Object? rawCallId = event.data['callId'];
        if (rawCallId is String && rawCallId.isNotEmpty) {
          seenToolCallIds.add(rawCallId);
        }
      }
      if (_isHiddenCompactionEvent(event, seenToolCallIds, prev)) {
        prev = event;
        continue;
      }
      final RemoteMessageItem item = RemoteMessageItem.fromEvent(event);
      if (!_seenItemIds.contains(item.itemId)) {
        _seenItemIds.add(item.itemId);
        parsed.add(item);
      }
      prev = event;
    }
    return parsed;
  }

  static bool _isHiddenCompactionEvent(
    SessionLogEvent event,
    Set<String> seenToolCallIds,
    SessionLogEvent? prev,
  ) {
    if (event.isCompactionEvent) return true;
    if (event.isSurfaceReplacement) return true;
    if (event.type == 'tool/result') {
      if (prev != null &&
          prev.seq == event.seq - 1 &&
          prev.isCompactionPrune) {
        return true;
      }
      final String callId = _extractToolResultCallId(event);
      if ((callId.isEmpty || !seenToolCallIds.contains(callId)) &&
          _looksLikeArchivedStub(event)) {
        return true;
      }
    }
    return false;
  }

  static bool _isAlwaysHiddenEvent(SessionLogEvent event) =>
      event.isCompactionEvent || event.isSurfaceReplacement;

  static String _extractToolResultCallId(SessionLogEvent event) {
    final Object? rawMessage = event.data['message'];
    if (rawMessage is Map) {
      final Object? id = rawMessage['toolCallId'];
      if (id is String && id.isNotEmpty) return id;
    }
    final Object? fallback = event.data['callId'];
    return fallback is String ? fallback : '';
  }

  static bool _looksLikeArchivedStub(SessionLogEvent event) {
    final Object? rawMessage = event.data['message'];
    if (rawMessage is! Map) return false;
    final Object? content = rawMessage['content'];
    if (content is! List) return false;
    final StringBuffer buf = StringBuffer();
    for (final Object? part in content) {
      if (part is Map && part['type'] == 'text' && part['text'] is String) {
        buf.write(part['text']! as String);
      }
    }
    final String trimmed = buf.toString().trimLeft();
    for (final String prefix in _kArchivedToolStubPrefixes) {
      if (trimmed.startsWith(prefix)) return true;
    }
    return false;
  }

  SessionLogEvent? _decodeEvent(Object row) {
    if (row is! Map) return null;
    try {
      final Map<String, Object?> map = Map<String, Object?>.from(row);
      if (map.isEmpty) return null;
      final SessionLogEvent event = SessionLogEvent.fromJson(map);
      if (event.seq < 0 || event.type.isEmpty) return null;
      return event;
    } on Object {
      return null;
    }
  }

  /// 接缝收一条流事件。返回是否有变化。
  bool ingest(RemoteMessageItem item) {
    // 时间线回滚或分叉检测必须在 _seenItemIds 去重之前执行，否则同序号新消息会被旧 itemId 误吞。
    if (_lastSeq >= 0 && item.seq <= _lastSeq) {
      final ({int timeMs, String type})? existing = _seqAnchors[item.seq];
      final bool forked = existing != null &&
          (existing.timeMs != item.event.time.millisecondsSinceEpoch ||
              existing.type != item.event.type);
      if (forked) {
        _resetState(lastSeq: item.seq - 1);
      }
    }

    if (_isAlwaysHiddenEvent(item.event)) {
      if (item.seq <= _lastSeq) return false;
      if (item.seq == _lastSeq + 1) {
        _advanceHidden(item.event);
        return _drainPending();
      }
      if (_pending.containsKey(item.seq)) return false;
      _pending[item.seq] = item;
      return true;
    }

    if (_seenItemIds.contains(item.itemId)) {
      if (item.seq == _lastSeq + 1) {
        _advanceHidden(item.event);
        return _drainPending();
      }
      return false;
    }
    _seenItemIds.add(item.itemId);

    if (item.seq <= _lastSeq) return false;
    if (item.seq == _lastSeq + 1) {
      _commit(item);
      _drainPending();
      return true;
    }
    if (_pending.containsKey(item.seq)) return false;
    _pending[item.seq] = item;
    return true;
  }

  bool _drainPending() {
    bool changed = false;
    while (true) {
      final RemoteMessageItem? ready = _pending.remove(_lastSeq + 1);
      if (ready == null) break;
      if (_isAlwaysHiddenEvent(ready.event)) {
        _advanceHidden(ready.event);
      } else {
        _commit(ready);
        changed = true;
      }
    }
    return changed;
  }

  void _advanceHidden(SessionLogEvent event) {
    _recordAnchor(event);
    _lastSeq = event.seq;
  }

  void _commit(RemoteMessageItem item) {
    _recordAnchor(item.event);
    _items.add(item);
    _lastSeq = item.seq;
  }

  void _recordAnchor(SessionLogEvent event) {
    _seqAnchors[event.seq] = (
      timeMs: event.time.millisecondsSinceEpoch,
      type: event.type,
    );
  }

  void _resetState({required int lastSeq}) {
    _items.clear();
    _pending.clear();
    _seenItemIds.clear();
    _seqAnchors.clear();
    _lastSeq = lastSeq;
    _gapFillAttempts = 0;
  }

  /// 发起一次补洞；最多两次，超过仍缺时保持 hasGap 由界面提示。
  void beginGapFill() {
    if (_gapFillAttempts < kMaxGapFillAttempts) {
      _gapFillAttempts++;
    }
  }
}
