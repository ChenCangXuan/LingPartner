import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../data/db/focus_session_store.dart';
import '../../../../core/providers/focus_store_provider.dart';
import '../../domain/focus_timer.dart';

/// 番茄钟在途状态（进程内单例会话语义：同时只允许一个专注会话）。
///
/// 只持有 UI 态；累计写入走本控制器的 `_settle`，双落点在
/// `FocusSessionStore`（单事务 + sessionId 幂等）。进程被杀后恢复：启动时
/// 若发现上次持久化的 deadline 已过，按「到点只结算一次」补结算。
///
/// 首版不落盘在途会话（deadline 只在内存）：崩溃恢复的语义是「重启后
/// 不再继续那次会话」，与「累计值不会丢」不冲突——已结算的部分已在库中。
/// 未结算的中断会话不记入累计（符合「取消不累计」）。
class FocusController extends Notifier<FocusSession?> {
  /// 计时器句柄：只用来刷新 UI，结算判定一律按 deadline 计算。
  Timer? _ticker;

  @override
  FocusSession? build() {
    ref.onDispose(() {
      _ticker?.cancel();
      _ticker = null;
    });
    return null;
  }

  /// 当前是否有会话（含暂停）。
  bool get isActive => state != null;

  /// 开始一个会话（已有会话时不覆盖，返回 false）。
  bool start(int taskId, {int? minutes}) {
    if (state != null) return false;
    final plan = minutes ?? FocusTimer.defaultMinutes;
    state = FocusSession.start(
      taskId: taskId,
      plannedMinutes: plan,
      now: DateTime.now(),
    );
    _startTicker();
    return true;
  }

  /// 暂停（把剩余量冻结）。
  void pause() {
    final s = state;
    if (s == null || s.paused) return;
    state = s.pause(DateTime.now());
    _ticker?.cancel();
    _ticker = null;
  }

  /// 继续（用冻结的剩余量重算 deadline）。
  void resume() {
    final s = state;
    if (s == null || !s.paused) return;
    state = s.resume(DateTime.now());
    _startTicker();
  }

  /// 取消：不累计、不写库。
  void cancel() {
    _ticker?.cancel();
    _ticker = null;
    state = null;
  }

  /// 自然结束结算（到点触发）。按预设时长整段计入。
  Future<bool> completeNaturally() async {
    final s = state;
    if (s == null) return false;
    _ticker?.cancel();
    _ticker = null;
    state = null;
    return _settle(
      s,
      seconds: FocusTimer.settleSeconds(
        Duration(minutes: s.plannedMinutes),
        plannedMinutes: s.plannedMinutes,
        completedNaturally: true,
      ),
    );
  }

  /// 提前结束并记录：按实际整秒（封顶预设时长）计入。
  Future<bool> finishEarly() async {
    final s = state;
    if (s == null) return false;
    _ticker?.cancel();
    _ticker = null;
    final now = DateTime.now();
    final seconds = FocusTimer.settleSeconds(
      s.elapsedAt(now),
      plannedMinutes: s.plannedMinutes,
    );
    state = null;
    if (seconds <= 0) return false;
    return _settle(s, seconds: seconds);
  }

  /// 到点检查（ticker 每次刷新与恢复路径共用）。
  Future<void> checkElapsed() async {
    final s = state;
    if (s == null || s.paused) return;
    final deadline = s.deadline;
    if (deadline == null) return;
    if (!FocusTimer.isElapsed(deadline, DateTime.now())) return;
    await completeNaturally();
  }

  /// 结算一次专注会话。
  ///
  /// **走本工程 `FocusSessionStore.settle`**，不走 `TasksRepository`：
  /// 双落点（`focus_sessions` 真表 + 任务累计列）的唯一写入口在 store 里
  /// （见 `lib/business/focus_controller.dart` 文件头）。
  ///
  /// 旧实现还传 `plannedSeconds`；本工程的 `settle` 从会话行自己算，
  /// 不需要这个参数（传了也没有接收位）。
  ///
  /// [seconds] 参数保留是为了不动调用点签名；结算秒数由 store 按
  /// `startedAt` / `plannedMinutes` / `now` 自己算，**不采信外部传值**
  /// ——否则"用户改系统时间"就能刷专注时长。
  Future<bool> _settle(FocusSession s, {required int seconds}) async {
    final FocusSessionStore store = ref.read(focusSessionStoreProvider);
    final FocusSettleResult r = await store.settle(s.sessionId);
    return r.settled;
  }

  void _startTicker() {
    _ticker?.cancel();
    // 500ms 粒度：秒级显示 + 到点判定。不靠次数累计，故抖动无影响。
    _ticker = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      final s = state;
      if (s == null || s.paused) return;
      // 触发 UI 刷新（剩余时间显示）：tick 递增产生新实例，
      // Riverpod `previous != next` 判真，倒计时才会重建（否则冻结）。
      state = s.withTick(s.tick + 1);
      final deadline = s.deadline;
      if (deadline != null && FocusTimer.isElapsed(deadline, DateTime.now())) {
        await completeNaturally();
      }
    });
  }
}

final focusControllerProvider =
    NotifierProvider<FocusController, FocusSession?>(FocusController.new);

/// 是否存在进行中的专注（供卡片/页面展示专注入口的活跃态）。
final focusActiveProvider = Provider<bool>((ref) {
  return ref.watch(focusControllerProvider) != null;
});

/// 某任务当前的专注活跃会话（无则 null）。
final focusSessionForTaskProvider =
    Provider.family<FocusSession?, int>((ref, taskId) {
  final s = ref.watch(focusControllerProvider);
  return (s != null && s.taskId == taskId) ? s : null;
});
