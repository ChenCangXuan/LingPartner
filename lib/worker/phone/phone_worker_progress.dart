/// 本机工作线的「进度可见」与「未投出消息」两块配套（裁定 `2026-12-11`）。
///
/// 这两件事都不该长在装配文件里：装配文件的职责是「把依赖拼起来」，而这里
/// 装的是执行期的状态机——一个数工具次数、一个攒没投出去的话。分开之后
/// 装配点只留一行委托，逻辑本身可以单独测。
library;

import '../../core/logging/app_logger.dart';

/// 自动进度每满多少步落一句（裁定「进度可见零打断」）。
///
/// 10 是一个不打扰的粒度：本机 Worker 一次派活通常十几到几十步，太密等于把
/// `plain_summary` 当日志刷，太疏则长任务里详情页一直停在开局那句。
const int kAutoProgressEverySteps = 10;

/// 执行期的**自动进度**出口（裁定「进度可见零打断」）。
///
/// 落点是 `worker_assignments.plain_summary`（给详情页看的一句白话），
/// **刻意不写 `worker_steps`**——那里按 seq 覆盖写，进度行会被后续真实步骤
/// 冲掉，看起来就像「进度消失了」。只聚合工具名与计数，不搬步骤标题、
/// 不伪造百分比。
typedef WorkerProgressWriter =
    Future<void> Function(String assignmentId, String text);

/// 执行期自动进度聚合器：只数工具名与次数，攒够一档就落一句。
///
/// **不搬步骤标题**（那是过程复盘的内容，进 `worker_steps`），**不写百分比**
/// （没有可算的分母，编一个就是假进度）。写失败只记一行日志：进度是锦上添花，
/// 它写不进去不该让一次派活失败。
class WorkerProgressAggregator {
  WorkerProgressAggregator({required this.writer});

  /// 落点；为空即本次派活没有装配进度出口，整块静默跳过。
  final WorkerProgressWriter? writer;

  final Map<String, int> _toolCounts = <String, int>{};
  int _anchor = 0;

  /// 记一次工具开跑；到档则返回一条待落库的写入（否则 null）。
  ///
  /// 返回 Future 而不是自己 fire-and-forget：调用方统一 `Future.wait`，
  /// 一次派活的步骤与进度才会按同一批落完，测试也不必等定时器。
  Future<void>? onToolStart(String assignmentId, String toolName) {
    _toolCounts[toolName] = (_toolCounts[toolName] ?? 0) + 1;
    final int done = _toolCounts.values.fold<int>(0, (int a, int b) => a + b);
    if (done - _anchor < kAutoProgressEverySteps) return null;
    _anchor = done;
    return _write(assignmentId, done);
  }

  Future<void> _write(String assignmentId, int done) async {
    final WorkerProgressWriter? sink = writer;
    if (sink == null) return;
    final List<MapEntry<String, int>> top = _toolCounts.entries.toList()
      ..sort(
        (MapEntry<String, int> a, MapEntry<String, int> b) =>
            b.value.compareTo(a.value),
      );
    final String tools = top
        .take(3)
        .map((MapEntry<String, int> e) => '${e.key}×${e.value}')
        .join('、');
    try {
      await sink(assignmentId, '已执行 $done 步（$tools）');
    } catch (error) {
      AppLogger.instance.w(
        'worker_progress_store_failed assignment=$assignmentId '
        'type=${error.runtimeType}',
        tag: LogTag.worker,
      );
    }
  }
}

/// 没投出去的消息（裁定「本机投递必须如实」：落待办、重开时拼进首轮）。
///
/// 与执行日志同口径**进程内保存**：投递行本身已经如实落了
/// `outcome='not-delivered'`，重启后仍在库里，所以人能看到「那条没投出去」；
/// 这里只保住「同一次进程内重开时把它带进首轮」，进程重启后自然清空，
/// 不假装它还在（重发一次比丢一句更安全）。
class PendingInstructionQueue {
  final Map<String, List<String>> _items = <String, List<String>>{};

  /// 记一条没投出去的消息。空白与空 id 直接丢，不留空壳。
  void add(String assignmentId, String text) {
    final String body = text.trim();
    if (assignmentId.trim().isEmpty || body.isEmpty) return;
    (_items[assignmentId] ??= <String>[]).add(body);
  }

  /// 取走该工作线积压的未投出消息（取走即清，避免重开两次就重复两遍）。
  List<String> take(String assignmentId) {
    final List<String>? pending = _items.remove(assignmentId);
    if (pending == null || pending.isEmpty) return const <String>[];
    return List<String>.unmodifiable(pending);
  }

  /// 仅供测试观察积压条数。
  int pendingCountOf(String assignmentId) => _items[assignmentId]?.length ?? 0;
}
