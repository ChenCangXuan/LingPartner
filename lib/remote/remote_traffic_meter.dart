/// 前台远控业务载荷流量的进程级计量器（设计 04 §2.2 / §2.3）。
///
/// 只做只读观测：不改任何 RPC 名、帧格式与端点白名单，也不参与业务判定。
/// 唯一数据入口是 `RemoteTunnelCarrier.onTraffic` / `defaultOnTraffic` 派发的
/// [TunnelTrafficSample]；出口是每 60 秒（或前台增量到 1 MiB）一行的
/// `[traffic]` 汇总日志与 [snapshots] 快照流。
///
/// 口径三条，最容易做错的地方都在这里：
/// 1. **前后台按应用生命周期分桶**，不按 endpoint 分类；样本到达时读当前
///    `_foreground` 归桶，切换后不回溯已记过的字节。
/// 2. **两张窗口**：进程累计（启动至今，按方法分前后台、分 tx/rx、含次数）
///    与周期增量（每次汇报后清零）。日志与快照里的 fg_rx/fg_tx 是周期值，
///    `foregroundByMethod` / `backgroundByMethod` 是累计值。
/// 3. **定时器按需起停**：首条有效样本起 60 秒表；到点增量非零才写日志，
///    增量为零且无活跃流就停表且不写日志。
///
/// 日志里只有方法名、方向、字节数与传输路径，绝不出现会话 ID、宿主 ID、
/// 消息正文、工作区路径或异常原文。
library;

import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart' show TunnelTrafficSample;

import '../core/logging/app_logger.dart';

/// 一个方法在某个窗口里的流量计数。
class RemoteTrafficMethodStat {
  const RemoteTrafficMethodStat({
    required this.method,
    required this.bytes,
    required this.count,
    required this.isStreamFrame,
  });

  /// 业务方法名（Gateway endpoint），归因不到时为 `unknown`。
  final String method;

  /// 载荷字节数。
  final int bytes;

  /// 次数：流帧按帧数，普通调用按调用数。
  final int count;

  /// true 表示这条计数主要来自 mux 流帧（后缀 f），false 表示来自调用（后缀 c）。
  final bool isStreamFrame;

  /// `method:bytes/count` 形态的展示串，例如 `session/follow:1.72MiB/380f`。
  String get label =>
      '$method:${RemoteTrafficMeter.formatBytes(bytes)}/$count${isStreamFrame ? 'f' : 'c'}';
}

/// 一帧不可变的流量快照（供界面只读展示）。
class RemoteTrafficSnapshot {
  const RemoteTrafficSnapshot({
    required this.fgRx,
    required this.fgTx,
    required this.bgRx,
    required this.bgTx,
    required this.foregroundByMethod,
    required this.backgroundByMethod,
    required this.topForeground,
    required this.activeStreamCount,
    required this.timerRunning,
    required this.transportPath,
  });

  /// 空快照：从未采到任何样本时界面用它兜底。
  static const RemoteTrafficSnapshot empty = RemoteTrafficSnapshot(
    fgRx: 0,
    fgTx: 0,
    bgRx: 0,
    bgTx: 0,
    foregroundByMethod: <String, RemoteTrafficMethodStat>{},
    backgroundByMethod: <String, RemoteTrafficMethodStat>{},
    topForeground: <RemoteTrafficMethodStat>[],
    activeStreamCount: 0,
    timerRunning: false,
    transportPath: RemoteTrafficMeter.unknownPath,
  );

  /// 周期窗口内的前台接收字节。
  final int fgRx;

  /// 周期窗口内的前台发送字节。
  final int fgTx;

  /// 周期窗口内的后台接收字节。
  final int bgRx;

  /// 周期窗口内的后台发送字节。
  final int bgTx;

  /// 进程累计：前台各方法的字节与次数。
  final Map<String, RemoteTrafficMethodStat> foregroundByMethod;

  /// 进程累计：后台各方法的字节与次数。
  final Map<String, RemoteTrafficMethodStat> backgroundByMethod;

  /// 周期窗口内前台流量前三的方法（按字节降序）。
  final List<RemoteTrafficMethodStat> topForeground;

  /// 当前活跃流数量。
  final int activeStreamCount;

  /// 窗口定时器是否在跑。
  final bool timerRunning;

  /// 当前传输路径：lan / p2p / turn / relay / unknown。
  final String transportPath;

  /// 前台累计字节（进程累计窗口）。
  int get foregroundBytes =>
      foregroundByMethod.values.fold<int>(0, (int sum, RemoteTrafficMethodStat s) => sum + s.bytes);

  /// 后台累计字节（进程累计窗口）。
  int get backgroundBytes =>
      backgroundByMethod.values.fold<int>(0, (int sum, RemoteTrafficMethodStat s) => sum + s.bytes);
}

/// 前台远控业务载荷流量的进程级计量器。
class RemoteTrafficMeter {
  RemoteTrafficMeter({
    DateTime Function()? clock,
    this.logSink,
    Timer Function(Duration duration, void Function() callback)? timerFactory,
  }) : _clock = clock ?? DateTime.now,
       _timerFactory = timerFactory ?? Timer.new;

  /// 进程级单例：应用启动时把 [record] 接到 carrier 的默认探针上。
  static final RemoteTrafficMeter instance = RemoteTrafficMeter();

  /// 汇报窗口长度（毫秒）。
  static const int windowMs = 60000;

  /// 前台方向的提前刷出阈值（字节）：单周期内前台收+发到 1 MiB 立即汇报。
  static const int flushThresholdBytes = 1024 * 1024;

  /// 传输路径闭集（07 §7.1.4）：闭集之外一律归 [unknownPath]。
  static const Set<String> transportPaths = <String>{'lan', 'p2p', 'turn', 'relay'};

  /// 路径未设置或不合法时的取值。
  static const String unknownPath = 'unknown';

  /// record 路径上快照流的最小间隔：帧频率可达每秒数十次，订阅方只有弹窗。
  static const Duration _snapshotInterval = Duration(milliseconds: 200);

  final DateTime Function() _clock;

  /// 日志出口：默认走 `debugPrint`，测试注入以截获 `[traffic]` 行。
  final void Function(String line)? logSink;
  final Timer Function(Duration duration, void Function() callback) _timerFactory;

  final Map<String, _TrafficCounter> _foregroundTotal = <String, _TrafficCounter>{};
  final Map<String, _TrafficCounter> _backgroundTotal = <String, _TrafficCounter>{};
  final Map<String, _TrafficCounter> _periodForeground = <String, _TrafficCounter>{};

  final Set<String> _activeStreams = <String>{};

  final StreamController<RemoteTrafficSnapshot> _snapshots =
      StreamController<RemoteTrafficSnapshot>.broadcast();

  bool _foreground = true;
  String _transportPath = unknownPath;
  int _fgRx = 0;
  int _fgTx = 0;
  int _bgRx = 0;
  int _bgTx = 0;
  Timer? _timer;
  bool _timerRunning = false;
  DateTime? _lastPublishedAt;

  /// 快照流：窗口汇报必发一帧，record 路径按 200ms 合并。
  Stream<RemoteTrafficSnapshot> get snapshots => _snapshots.stream;

  /// 周期窗口内的前台总字节。
  int get _foregroundPeriodBytes => _fgRx + _fgTx;

  /// 应用生命周期驱动的前后台切换（resumed 为前台，其余一律后台）。
  void setForeground(bool foreground) {
    if (_foreground == foreground) return;
    _foreground = foreground;
    _publishNow();
  }

  /// 传输路径只收闭集值，其余（含 null）归 `unknown`。
  void setTransportPath(String? value) {
    final String next = value != null && transportPaths.contains(value) ? value : unknownPath;
    if (next == _transportPath) return;
    _transportPath = next;
    _publishNow();
  }

  /// 记录一条活跃流：有活跃流时窗口到点即使零增量也不停表。
  void openStream(String streamId) {
    if (streamId.isEmpty) return;
    if (!_activeStreams.add(streamId)) return;
    _publishNow();
  }

  /// 注销一条活跃流。
  void closeStream(String streamId) {
    if (!_activeStreams.remove(streamId)) return;
    _publishNow();
  }

  /// 记一个载荷样本。非正字节的样本直接忽略（控制报文不该走到这里）。
  void record(TunnelTrafficSample sample) {
    if (sample.bytes <= 0) return;
    final String method = sample.method.isEmpty ? 'unknown' : sample.method;
    final bool isTx = sample.direction == 'tx';
    final bool isFrame = sample.isStreamFrame;
    final bool foreground = _foreground;

    final Map<String, _TrafficCounter> total = foreground ? _foregroundTotal : _backgroundTotal;
    (total[method] ??= _TrafficCounter()).add(sample.bytes, isFrame);
    if (foreground) {
      if (isTx) {
        _fgTx += sample.bytes;
      } else {
        _fgRx += sample.bytes;
      }
      (_periodForeground[method] ??= _TrafficCounter()).add(sample.bytes, isFrame);
    } else {
      if (isTx) {
        _bgTx += sample.bytes;
      } else {
        _bgRx += sample.bytes;
      }
    }

    _ensureTimer();
    if (_foregroundPeriodBytes >= flushThresholdBytes) {
      _flush();
      return;
    }
    _publishThrottled();
  }

  /// 当前快照（界面读取，不触发任何副作用）。
  RemoteTrafficSnapshot snapshot() => RemoteTrafficSnapshot(
    fgRx: _fgRx,
    fgTx: _fgTx,
    bgRx: _bgRx,
    bgTx: _bgTx,
    foregroundByMethod: Map<String, RemoteTrafficMethodStat>.unmodifiable(
      _foregroundTotal.map(
        (String method, _TrafficCounter counter) =>
            MapEntry<String, RemoteTrafficMethodStat>(method, counter.toStat(method)),
      ),
    ),
    backgroundByMethod: Map<String, RemoteTrafficMethodStat>.unmodifiable(
      _backgroundTotal.map(
        (String method, _TrafficCounter counter) =>
            MapEntry<String, RemoteTrafficMethodStat>(method, counter.toStat(method)),
      ),
    ),
    topForeground: List<RemoteTrafficMethodStat>.unmodifiable(_topForeground()),
    activeStreamCount: _activeStreams.length,
    timerRunning: _timerRunning,
    transportPath: _transportPath,
  );

  /// 清零全部计数并停表。不写日志（不是一次汇报）。
  void reset() {
    _fgRx = 0;
    _fgTx = 0;
    _bgRx = 0;
    _bgTx = 0;
    _foregroundTotal.clear();
    _backgroundTotal.clear();
    _periodForeground.clear();
    _activeStreams.clear();
    _timer?.cancel();
    _timer = null;
    _timerRunning = false;
    _publishNow();
  }

  void _ensureTimer() {
    if (_timer != null) return;
    _timer = _timerFactory(const Duration(milliseconds: windowMs), _onWindowElapsed);
    _timerRunning = true;
  }

  void _restartTimer() {
    _timer?.cancel();
    _timer = _timerFactory(const Duration(milliseconds: windowMs), _onWindowElapsed);
    _timerRunning = true;
  }

  /// 窗口到点：有增量才汇报；零增量且无活跃流停表且不写日志；零增量但有
  /// 活跃流只重启表。
  void _onWindowElapsed() {
    _timer = null;
    final int periodBytes = _fgRx + _fgTx + _bgRx + _bgTx;
    if (periodBytes <= 0) {
      if (_activeStreams.isEmpty) {
        _timerRunning = false;
        _publishNow();
        return;
      }
      _ensureTimer();
      return;
    }
    _flush();
  }

  /// 汇报一次：写日志、发快照、清周期、重启窗口。
  void _flush() {
    _writeLogLine();
    _publishNow();
    _clearPeriod();
    _restartTimer();
  }

  void _clearPeriod() {
    _fgRx = 0;
    _fgTx = 0;
    _bgRx = 0;
    _bgTx = 0;
    _periodForeground.clear();
  }

  void _writeLogLine() {
    final List<String> top = _topForeground()
        .map((RemoteTrafficMethodStat stat) => stat.label)
        .toList(growable: false);
    final String line =
        '[traffic] scope=payload win=60s path=$_transportPath '
        'fg_rx=${formatBytes(_fgRx)} fg_tx=${formatBytes(_fgTx)} '
        'bg_rx=${formatBytes(_bgRx)} bg_tx=${formatBytes(_bgTx)} '
        'top_fg=[${top.join(', ')}]';
    final void Function(String line)? sink = logSink;
    if (sink != null) {
      sink(line);
      return;
    }
    // 设计稿与任务书写的是 LogTag.remote，但 LogTag 是 14 值闭集、没有 remote
    // 这个值；改闭集等于改契约，故取跨侧 IPC 承载（语义就是跨侧通道的流量）。
    AppLogger.instance.i(line, tag: LogTag.ipc);
  }

  List<RemoteTrafficMethodStat> _topForeground() {
    final List<RemoteTrafficMethodStat> stats = _periodForeground.entries
        .map(
          (MapEntry<String, _TrafficCounter> entry) => entry.value.toStat(entry.key),
        )
        .toList();
    stats.sort((RemoteTrafficMethodStat a, RemoteTrafficMethodStat b) {
      final int byBytes = b.bytes.compareTo(a.bytes);
      return byBytes != 0 ? byBytes : a.method.compareTo(b.method);
    });
    return stats.take(3).toList(growable: false);
  }

  void _publishNow() {
    if (_snapshots.isClosed) return;
    _lastPublishedAt = _clock();
    _snapshots.add(snapshot());
  }

  void _publishThrottled() {
    final DateTime? last = _lastPublishedAt;
    if (last != null && _clock().difference(last) < _snapshotInterval) return;
    _publishNow();
  }

  /// 字节友好单位：B / KiB / MiB（1024 进制，两位小数，整数不带小数点）。
  static String formatBytes(int bytes) {
    final int value = bytes < 0 ? 0 : bytes;
    if (value < 1024) return '${value}B';
    if (value < 1024 * 1024) return '${_trim(value / 1024)}KiB';
    return '${_trim(value / (1024 * 1024))}MiB';
  }

  static String _trim(double value) {
    final String fixed = value.toStringAsFixed(2);
    if (fixed.endsWith('.00')) return fixed.substring(0, fixed.length - 3);
    if (fixed.endsWith('0')) return fixed.substring(0, fixed.length - 1);
    return fixed;
  }
}

class _TrafficCounter {
  int bytes = 0;
  int count = 0;
  bool frames = false;

  void add(int delta, bool isFrame) {
    bytes += delta;
    count += 1;
    if (isFrame) frames = true;
  }

  RemoteTrafficMethodStat toStat(String method) => RemoteTrafficMethodStat(
    method: method,
    bytes: bytes,
    count: count,
    isStreamFrame: frames,
  );
}
