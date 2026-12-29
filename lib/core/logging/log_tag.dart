/// 日志 Tag 闭集（契约 `13` §13.3）。
///
/// 为什么是闭集、且不设 `general` / `other` 兜底：
/// 出问题时判据是「grep `tag=Engine` 与非 Engine 的行数比例能否回答谁的错」。
/// 一旦允许兜底 Tag，未归类的日志会全部沉进兜底桶，比例就失去意义。
/// 没归类的日志说明设计没想清，应当在写日志时就想清楚它属于哪一侧。
///
/// 分三组：壳侧 / 引擎侧 / 跨侧。分组本身就是判据的一部分，不要打乱。
library;

abstract final class LogTag {
  // ---- 壳侧：伙伴本体跑在壳里，这些是壳自己的能力 ----
  static const String router = 'Router';
  static const String ui = 'UI';
  static const String db = 'DB';
  static const String file = 'File';
  static const String nav = 'Nav';

  /// 观察链路（包 07；契约 `08`）。
  ///
  /// **归壳侧**：观察链路跑在壳进程里（Dart 侧编排 + 壳自带的无障碍服务），
  /// 不经过引擎，与 `Router`/`DB` 同侧。归引擎侧会让
  /// 「引擎挂了」的日志比例失真（A3 的判据正是那个比例）。
  static const String observe = 'Observe';

  // ---- 引擎侧：DSH 进程与它执行的东西 ----
  static const String engine = 'Engine';
  static const String worker = 'Worker';
  static const String terminal = 'Terminal';
  static const String model = 'Model';

  // ---- 跨侧：穿行于壳与引擎之间，或横切全部 ----
  static const String ipc = 'IPC';
  static const String update = 'Update';
  static const String perf = 'Perf';
  static const String devTest = 'DevTest';

  /// 全部 Tag（**14 个**）。测试与 `check_wiring` 用它对表；改这个列表等于改契约。
  ///
  /// 数量口径见契约 §13.3 的 2026-11-03 修正：原文写「12 个」与表本身的
  /// 13 行不符，包 07 引入 `Observe` 后是 14 个。
  static const List<String> all = <String>[
    router,
    ui,
    db,
    file,
    nav,
    observe,
    engine,
    worker,
    terminal,
    model,
    ipc,
    update,
    perf,
    devTest,
  ];
}
