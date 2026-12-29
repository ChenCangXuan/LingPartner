/// 进程级伙伴对话用户活动时钟（兼顾前台空闲判断与深夜 `awakeSinceEvening` 上一轮快照）。
library;

/// 进程内用户活动时刻记录器（Router 侧写、Worker/工具面读）。
///
/// 在单轮对话执行期间（`beginTurn` 至 `endTurn` 之间）：
/// - [lastActivityAt] 立即推进为当前轮时刻，供前台让路闸与空闲检测准确识别「正在聊」；
/// - [previousActivityForCurrentTurn] 保持本轮开始**之前**的上次活动时刻，供 `time_now`
///   与时间写工具准确判定深夜 `awakeSinceEvening`，避免静默一整晚后的 03:00 首句被本轮覆写误判。
class PartnerActivityClock {
  PartnerActivityClock({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  /// 进程级默认实例：Router 侧写、Worker/工具侧读。
  static final PartnerActivityClock shared = PartnerActivityClock();

  final DateTime Function() _clock;

  DateTime? _last;
  DateTime? _previousBeforeTurn;
  int _activeTurnDepth = 0;

  /// 最后一次记录的伙伴活动时刻（null = 本进程还没有过）。
  DateTime? get lastActivityAt => _last;

  /// 当前轮内返回本轮发言前的上次活动时刻，轮外回落 [lastActivityAt]。
  DateTime? get previousActivityForCurrentTurn =>
      _activeTurnDepth > 0 ? _previousBeforeTurn : _last;

  /// 记一次活动。**只前进不后退**：并发写入时较旧的时刻不该覆盖较新的。
  void record([DateTime? at]) {
    final DateTime moment = at ?? _clock();
    final DateTime? previous = _last;
    if (previous == null || moment.isAfter(previous)) _last = moment;
  }

  /// 标记一轮用户对话开始：先保存上一轮活动快照供本轮工具读取，再推进 [_last]。
  void beginTurn([DateTime? at]) {
    if (_activeTurnDepth == 0) _previousBeforeTurn = _last;
    _activeTurnDepth += 1;
    record(at);
  }

  /// 标记一轮用户对话结束。
  void endTurn() {
    if (_activeTurnDepth > 0) _activeTurnDepth -= 1;
    if (_activeTurnDepth == 0) _previousBeforeTurn = null;
  }

  /// 供测试重置。
  void reset() {
    _last = null;
    _previousBeforeTurn = null;
    _activeTurnDepth = 0;
  }
}
