/// 远程链路的十键结构化日志与计数器（契约 07 §7.8.3、§7.8.1）。
///
/// ## 为什么必须挂在 tracer 上
///
/// §7.8.4 的判据是「断开网络再恢复后，能从日志复述出走哪路、因为什么重连、
/// 拉了多少条、探测结果如何」。这四问里「拉了多少条」只有链路内部的
/// tracer 拿得到——`RemoteTunnelCarrier` 在每次 rpc 与每帧 mux 上都回调
/// `DshTraceEntry`，响应体里就是 `records` 数组本身。
/// 在 UI 层数「界面上出现了几条」是另一件事：窗口裁剪、去重、骨架屏都会让
/// 那个数字与链路上真实搬运的条数不同。
///
/// ## 十键固定，不许省
///
/// `event` / `path` / `reason` / `attempt` / `from_seq` / `to_seq` /
/// `count` / `bytes` / `duration_ms` / `result`。无值写空值
/// （字符串空、seq 与条数 `-1`/`0`），**不省键名**——省掉的键在下一次
/// 排查时会变成「这条日志到底有没有拉数据」的猜测。
///
/// 不记消息正文、不记凭据、不记候选地址（§7.8.2）。`bytes` 是载荷的
/// JSON 编码长度，是**估算值**不是线上字节数：tracer 拿到的是已解码的 Map，
/// 拿不到帧头与压缩后的长度。它够用来判断「这次是整窗重灌还是补了个洞」。
library;

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' show DshTraceEntry;

import '../core/logging/app_logger.dart';

/// 事件名闭集（§7.8.3 的 `event`）。与 UI 文案无关，不翻译。
enum RemoteLogEvent {
  connect('connect'),
  reconnect('reconnect'),
  healthProbe('health_probe'),
  historyLoad('history_load'),
  transportSelected('transport_selected');

  const RemoteLogEvent(this.wire);

  /// 落日志用的固定英文标识。
  final String wire;
}

/// 一条十键记录。
class RemoteLogRecord {
  const RemoteLogRecord({
    required this.event,
    required this.result,
    required this.at,
    this.path = '',
    this.reason = '',
    this.attempt = 0,
    this.fromSeq = -1,
    this.toSeq = -1,
    this.count = 0,
    this.bytes = 0,
    this.durationMs = 0,
  });

  final RemoteLogEvent event;
  final String result;
  final DateTime at;
  final String path;
  final String reason;
  final int attempt;
  final int fromSeq;
  final int toSeq;
  final int count;
  final int bytes;
  final int durationMs;

  /// 十键的一行文本形态（AppLogger 已经加了时间戳，这里不重复）。
  String toLine() =>
      'event=${event.wire} path=$path reason=$reason attempt=$attempt '
      'from_seq=$fromSeq to_seq=$toSeq count=$count bytes=$bytes '
      'duration_ms=$durationMs result=$result';

  /// 十键 + `at`（`at` 不属于十键，只给自检报告排序用）。
  Map<String, Object?> toJson() => <String, Object?>{
    'event': event.wire,
    'path': path,
    'reason': reason,
    'attempt': attempt,
    'from_seq': fromSeq,
    'to_seq': toSeq,
    'count': count,
    'bytes': bytes,
    'duration_ms': durationMs,
    'result': result,
    'at': at.toIso8601String(),
  };
}

/// 一次待配对的 rpc 调用（tracer 的 `out` 侧只给 endpoint 与 args，没有 rpcId）。
class _PendingRpc {
  const _PendingRpc(this.at, this.args);

  final DateTime at;
  final Object? args;
}

/// 链路埋点：记录 + 计数 + 内存环形缓冲。
///
/// 缓冲是给自检端点读的（owner 版的 RemoteDiagnostics 报告）。
/// 落盘那一路仍走 [AppLogger]：设备上的日志文件在 `files/logs/`，
/// 只有 `run-as` 读得到，自检端点补的就是这个盲区。
class RemoteDiagnostics {
  RemoteDiagnostics({this.capacity = 400});

  /// 环形缓冲上限（超出丢最老的，并记 [dropped]）。
  final int capacity;

  final List<RemoteLogRecord> _records = <RemoteLogRecord>[];
  final Map<String, List<_PendingRpc>> _pending = <String, List<_PendingRpc>>{};

  /// 流打开时刻，按 streamId 记：session/follow 的快照耗时靠它与 item 帧配对。
  final Map<String, DateTime> _streamOpenAt = <String, DateTime>{};

  /// 上一次重连记录的签名（时刻 + 错误码）。
  ///
  /// 上游 RemoteTunnelCarrier.attachMux 同时订阅 mux.states 与 failures，
  /// 同一个连接状态会被推两遍（两源各一次），不去重就会把一次断网记成两次
  /// 重连、计数翻倍（2026-11-12 实测：19:40:22.854466 与 .856269 内容完全相同）。
  String _lastReconnectSignature = '';

  int _dropped = 0;
  int _connects = 0;
  int _reconnects = 0;
  int _probes = 0;
  int _loads = 0;
  int _maxSeq = -1;
  String _path = '';

  /// 被丢弃的记录数（容量溢出）。报告里非零说明取证期间事件太密。
  int get dropped => _dropped;

  int get connectCount => _connects;

  int get reconnectCount => _reconnects;

  int get healthProbeCount => _probes;

  int get historyLoadCount => _loads;

  /// 观察到的最大 seq（含 follow 快照与补洞页）。`-1` = 一条都没见到。
  int get maxSeq => _maxSeq;

  /// 当前链路路径（`lan`/`p2p`/`turn`/`relay`，未知为空串）。
  String get path => _path;

  List<RemoteLogRecord> get records => List<RemoteLogRecord>.unmodifiable(_records);

  /// 记录链路路径。上游只在 `connected` 相位给出 `transport`。
  ///
  /// 路径变化本身就是一次 `transport_selected`（§7.8.3 的事件闭集之一），
  /// 所以这里顺手落一条——否则「这次走的哪路」只能从后续记录里反推。
  void setPath(String path) {
    if (path.isEmpty || path == _path) return;
    _path = path;
    record(event: RemoteLogEvent.transportSelected, result: 'ok', reason: 'handshake');
  }

  /// 写一条十键记录。
  void record({
    required RemoteLogEvent event,
    required String result,
    String? path,
    String reason = '',
    int attempt = 0,
    int fromSeq = -1,
    int toSeq = -1,
    int count = 0,
    int bytes = 0,
    int durationMs = 0,
  }) {
    switch (event) {
      case RemoteLogEvent.connect:
        _connects++;
      case RemoteLogEvent.reconnect:
        _reconnects++;
      case RemoteLogEvent.healthProbe:
        _probes++;
      case RemoteLogEvent.historyLoad:
        _loads++;
      case RemoteLogEvent.transportSelected:
        break;
    }
    if (toSeq > _maxSeq) _maxSeq = toSeq;
    final RemoteLogRecord record = RemoteLogRecord(
      event: event,
      result: result,
      at: DateTime.now(),
      path: path ?? _path,
      reason: reason,
      attempt: attempt,
      fromSeq: fromSeq,
      toSeq: toSeq,
      count: count,
      bytes: bytes,
      durationMs: durationMs,
    );
    _records.add(record);
    if (_records.length > capacity) {
      _records.removeAt(0);
      _dropped++;
    }
    AppLogger.instance.i('远程 | ${record.toLine()}', tag: LogTag.ipc);
  }

  /// tracer 回调入口（挂到 `RemoteAccount.connectHost(tracer:)`）。
  void onTrace(DshTraceEntry entry) {
    final Object? data = entry.data;
    if (data is! Map) return;
    if (entry.channel == 'rpc') {
      _onRpcTrace(entry.direction, data);
      return;
    }
    if (entry.channel != 'mux') return;
    if (entry.direction == 'out') {
      _onMuxOut(data);
      return;
    }
    _onMuxFrame(data);
  }

  /// 记一条重连，按（时刻 + 错误码）去重。
  ///
  /// 上游把同一个连接状态推两遍（见 [_lastReconnectSignature]），
  /// 两遍的时刻差 2 毫秒以内，错误码相同。
  void recordReconnect({required String result, required String reason, DateTime? at}) {
    final DateTime when = at ?? DateTime.now();
    final String signature = '${when.millisecondsSinceEpoch ~/ 50}|$result';
    if (signature == _lastReconnectSignature) return;
    _lastReconnectSignature = signature;
    record(event: RemoteLogEvent.reconnect, result: result, reason: reason);
  }

  /// 清空缓冲与计数（新一轮取证前调用）。
  void reset() {
    _records.clear();
    _pending.clear();
    _streamOpenAt.clear();
    _lastReconnectSignature = '';
    _dropped = 0;
    _connects = 0;
    _reconnects = 0;
    _probes = 0;
    _loads = 0;
    _maxSeq = -1;
    _path = '';
  }

  Map<String, Object?> summary() => <String, Object?>{
    'connect': _connects,
    'reconnect': _reconnects,
    'health_probe': _probes,
    'history_load': _loads,
    'max_seq': _maxSeq,
    'path': _path,
    'dropped': _dropped,
  };

  // ---------------------------------------------------------------------------
  // 内部
  // ---------------------------------------------------------------------------

  void _onRpcTrace(String direction, Map<Object?, Object?> data) {
    final Object? endpoint = data['endpoint'];
    if (endpoint is! String) return;
    if (direction == 'out') {
      _pending
          .putIfAbsent(endpoint, () => <_PendingRpc>[])
          .add(_PendingRpc(DateTime.now(), data['args']));
      return;
    }
    final List<_PendingRpc>? queue = _pending[endpoint];
    final _PendingRpc? call = (queue == null || queue.isEmpty) ? null : queue.removeAt(0);
    final int elapsed = call == null ? 0 : DateTime.now().difference(call.at).inMilliseconds;
    final Object? body = data['body'];
    // 传输层失败只给 `error`；宿主回 `ok:false` 时走的是成功 tracer 分支，
    // 码在 body 里。两处都要取，否则 history_load 只剩字面 `error`。
    final Object? errorCode = data['error'] ?? errorCodeIn(body);
    switch (endpoint) {
      case 'session/page':
        final List<Object?>? records = recordsIn(body);
        if (records == null) {
          // 失败分支 tracer 只给 error code，没有 body。
          record(
            event: RemoteLogEvent.historyLoad,
            result: '${errorCode ?? 'error'}',
            reason: 'session_page',
            durationMs: elapsed,
          );
          return;
        }
        _recordPage(records, reason: 'session_page', durationMs: elapsed, result: 'ok');
      case 'harness.transport.describe':
        // 这就是上游 `_check` 发的健康探测（tunnel_carrier 的 probe）。
        // 它只在「链路安静满一个 healthTimeout」时才发，所以这条记录出现得稀疏，
        // 而它出现的位置正好标记了「安静期结束」。
        record(
          event: RemoteLogEvent.healthProbe,
          result: '${errorCode ?? 'ok'}',
          reason: 'health_probe',
          durationMs: elapsed,
        );
      default:
        return;
    }
  }

  /// mux 出向帧：只关心 `open`，它标记「这次开流从此刻起算」。
  void _onMuxOut(Map<Object?, Object?> data) {
    if (data['type'] != 'open') return;
    final Object? streamId = data['streamId'];
    if (streamId is String) _streamOpenAt[streamId] = DateTime.now();
  }

  void _onMuxFrame(Map<Object?, Object?> data) {
    final Object? streamId = data['streamId'];
    final String key = streamId is String ? streamId : '';
    if (data['type'] == 'cancel' || data['type'] == 'closed') {
      _streamOpenAt.remove(key);
      return;
    }
    if (data['type'] != 'item') return;
    final List<Object?>? records = recordsIn(data['value']);
    if (records == null || records.isEmpty) return;
    // 流上只有 `session/follow` 会带 records；别的流带 records 也一样记，
    // 但 reason 写清是快照，免得与补洞页混在一起数。
    // 耗时从开流算到首帧落地——这正是「打开会话要等多久」的那个数字。
    final DateTime? openedAt = _streamOpenAt.remove(key);
    final int elapsed = openedAt == null ? 0 : DateTime.now().difference(openedAt).inMilliseconds;
    _recordPage(records, reason: 'follow_snapshot', durationMs: elapsed, result: 'ok');
  }

  void _recordPage(
    List<Object?> records, {
    required String reason,
    required int durationMs,
    required String result,
  }) {
    int from = -1;
    int to = -1;
    for (final Object? item in records) {
      final int? seq = seqOf(item);
      if (seq == null) continue;
      if (from < 0 || seq < from) from = seq;
      if (seq > to) to = seq;
    }
    record(
      event: RemoteLogEvent.historyLoad,
      result: result,
      reason: reason,
      fromSeq: from,
      toSeq: to,
      count: records.length,
      bytes: _estimateRecordsBytes(records),
      durationMs: durationMs,
    );
  }

  /// 对大页历史用首尾抽样估算体积，避免每轮在 UI isolate 同步 jsonEncode 近 MB 载荷。
  static int _estimateRecordsBytes(List<Object?> records) {
    if (records.length <= 10) return bytesOf(records);
    final int sampleCount = 10;
    final List<Object?> sample = <Object?>[
      ...records.take(5),
      ...records.skip(records.length - 5),
    ];
    final int sampleBytes = bytesOf(sample);
    return (sampleBytes * records.length) ~/ sampleCount;
  }

  /// 从 rpc 失败体里取宿主给的稳定错误码（`gateway/bad-request` 这类）。
  ///
  /// 为什么需要：宿主回 `ok:false` 时 `RemoteTunnelCarrier` 走的是**成功** tracer
  /// 分支（body 就是 `{ok:false, error:{code, message}}`），`data['error']` 只在
  /// 传输层失败时才有值。于是 `history_load` 的 result 永远只有字面 `error`，
  /// 看不到真码——2026-12-01 报告回收 2350 条翻页失败就是这么被吞掉的。
  ///
  /// 只取 `code`，不取 `message`（后者可能带路径与用户正文）。
  static String? errorCodeIn(Object? body) {
    if (body is! Map) return null;
    final Object? error = body['error'];
    if (error is Map) {
      final Object? code = error['code'];
      if (code is String && code.isNotEmpty) return code;
    }
    final Object? code = body['code'];
    if (code is String && code.isNotEmpty) return code;
    return null;
  }

  /// 从 rpc 响应体或流帧里取出 `records` 数组。
  ///
  /// 三种形状都要认：
  /// * rpc 成功体 `{ok: true, value: {records: [...]}}`（`_parseResult` 之前的外层）；
  /// * `{records: [...], cursor, hasMore}`（follow 快照与 page 的 value）；
  /// * 直接是数组。
  static List<Object?>? recordsIn(Object? value) {
    if (value is List) return value;
    if (value is! Map) return null;
    final Object? records = value['records'];
    if (records is List) return records;
    final Object? inner = value['value'];
    if (inner != null) {
      final List<Object?>? nested = recordsIn(inner);
      if (nested != null) return nested;
    }
    return null;
  }

  /// 一条记录的 seq。协议里记录形如 `{event: {seq: n, ...}}`。
  static int? seqOf(Object? record) {
    if (record is! Map) return null;
    final Object? event = record['event'];
    if (event is Map) {
      final Object? seq = event['seq'];
      if (seq is int) return seq;
    }
    final Object? seq = record['seq'];
    if (seq is int) return seq;
    return null;
  }

  /// 载荷字节的估算值（JSON 编码长度）。编码失败按 0 记，不抛。
  static int bytesOf(Object? payload) {
    try {
      return utf8.encode(jsonEncode(payload)).length;
    } on Object {
      return 0;
    }
  }
}
