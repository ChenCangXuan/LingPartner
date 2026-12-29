/// 净差观察器：比对盘上对象与上一次基线，产出「新增 / 变化 / 消失」
/// （契约 04 §4.3.7、09 §9.5.1–§9.5.3）。
///
/// ## 净差是投影，落盘的只有基线
///
/// 每次观察都从盘上重算，不缓存「上轮结果」：缓存一份结果就等于开第二个真源，
/// 盘上被手工改动、被别的进程删除之后，投影会一直停留在旧世界（I5）。
/// 落盘的只有基线表 memory_baselines（伙伴域，按人格隔离）——
/// 它记录「上一次观察时每个对象的 sha256」，是下一轮比对的唯一依据。
///
/// ## 为什么判据是 sha256 而不是 mtime
///
/// mtime 会被复制、touch、整目录同步改掉而内容不变；拿它判「变了」会让伙伴
/// 每轮收到一条假净差，净差通知很快就被当成噪音忽略。sha256 变了才是内容变了。
///
/// ## 事件只带路径与条数
///
/// 净差事件（kind memory_change）进的是下一轮 user message 的附加行，
/// 只列变动路径、最多 30 条，**不存正文副本**（§9.5.2）。正文本来就在盘上，
/// 往事件里再写一份，等于把心智内容复制到第二个不受 jail 保护的地方。
///
/// ## 失败口径
///
/// - persona 目录不存在：返回空结果、不抛（人格还没建，不是错误）。
/// - 首次观察（基线为空）：静默写基线，isFirstBaseline 为真，不产事件。
/// - 有净差：基线推进与事件追加包在同一个 DB 事务里。journal 是文件、基线是库，
///   绝对的两阶段提交做不到；这里的取舍是「宁可在 DB 提交失败后下一轮重复
///   一条通知，也不丢一条」——重复的通知会被下一轮零净差自然消解，丢掉的
///   事件则永远补不回来。
library;

import 'package:drift/drift.dart' show Batch;

import '../db/databases.dart';
import '../db/tables.dart' show MemoryBaselines;
import 'memory_store.dart';

/// 一次净差观察的结果（纯数据，不带正文）。
class NetDiffResult {
  const NetDiffResult({
    this.added = const <String>[],
    this.changed = const <String>[],
    this.removed = const <String>[],
    this.isFirstBaseline = false,
  });

  /// 首次观察：只写了基线，三组都空（静默基线，不产事件）。
  const NetDiffResult.firstBaseline()
    : added = const <String>[],
      changed = const <String>[],
      removed = const <String>[],
      isFirstBaseline = true;

  /// 相对 persona 根的路径；新增的对象。
  final List<String> added;

  /// 内容变化的对象（sha256 不同）。
  final List<String> changed;

  /// 消失的对象（基线里有、盘上没有了）。
  final List<String> removed;

  /// 本次是首次观察（基线为空，刚写下基线）。
  final bool isFirstBaseline;

  bool get isEmpty => added.isEmpty && changed.isEmpty && removed.isEmpty;

  int get totalChanged => added.length + changed.length + removed.length;

  /// 渲染成进 user message 的附加行；净差为零返回 null。
  ///
  /// 最多列 [maxPaths] 条路径，溢出写 (+N more)（§9.5.2）。
  /// 触及 SOUL.md / MEMORY.md 时追加一句「旧版本仍生效」：这两个文件是常驻段
  /// 与索引的真源，本代际的注入已经按旧版本拼好了，新版本要到下一代才生效——
  /// 不说明白，模型会拿旧内容去解释新改动。
  String? renderNotice({int maxPaths = 30}) {
    if (isEmpty) return null;
    final List<String> all = <String>[
      for (final String path in added) '新增 $path',
      for (final String path in changed) '变化 $path',
      for (final String path in removed) '消失 $path',
    ];
    final StringBuffer out = StringBuffer()
      ..write(
        '记忆净差：新增 ${added.length} 条 / '
        '变化 ${changed.length} 条 / '
        '消失 ${removed.length} 条',
      );
    final int shown = all.length < maxPaths ? all.length : maxPaths;
    for (int i = 0; i < shown; i++) {
      out.write('\n- ${all[i]}');
    }
    if (all.length > shown) {
      out.write('\n(+${all.length - shown} more)');
    }
    final bool touchesStanding =
        _touches(all, 'SOUL.md') || _touches(all, 'MEMORY.md');
    if (touchesStanding) {
      out.write('\n上述常驻文件的旧版本仍生效，本代际的注入未变，新版本在下一代生效。');
    }
    return out.toString();
  }

  static bool _touches(List<String> lines, String name) =>
      lines.any((String line) => line.endsWith(name));
}

/// 净差观察器（09 §9.9 的 NetDiff 组件）。
///
/// 调用点约定：observe 幂等、不抛（DB 与 IO 故障之外都退成空结果），
/// 三处观察点（会话轮开始前、巩固开始前、启动后首次进伙伴域）共用这一个入口。
class NetDiffObserver {
  NetDiffObserver({required this.store, required this.db});

  /// 心智读入口（自带路径 jail）。
  final MemoryStore store;

  /// 伙伴域库（基线表所在库）。
  final PartnerDatabase db;

  /// 事件 note 里最多列几条路径：事件是一行文本，note 也要有界。
  static const int eventPathLimit = 10;

  /// 按人格排队：每人格一条 Future 链，后来的等前面那条收尾（D117）。
  ///
  /// 三处观察点（会话轮开始前、巩固开始前、启动后首次）理论上可交叠。并发时
  /// 两次都读到旧基线，于是同一改动被记两条事件，或后写者用旧集合盖掉新基线。
  /// 串行放在进程内即可：手机端只有这一个进程写伙伴域基线。
  static final Map<String, Future<void>> _chains = <String, Future<void>>{};

  /// 观察一次：比对盘上对象与基线，推进基线并（有净差时）记一条事件。
  ///
  /// 同人格的调用按到达顺序串行；不同人格互不等待。失败照旧抛给调用方
  /// （三处调用点各自已有 try/catch），链尾只是吞掉错误，免得一次失败卡死后续。
  Future<NetDiffResult> observe({
    required String personaKey,
    required DateTime now,
  }) {
    final Future<void> tail = _chains[personaKey] ?? Future<void>.value();
    final Future<NetDiffResult> run = tail.then(
      (_) => _observe(personaKey: personaKey, now: now),
    );
    final Future<void> settled = run.then<void>((_) {}, onError: (Object _) {});
    _chains[personaKey] = settled;
    settled.whenComplete(() {
      if (identical(_chains[personaKey], settled)) _chains.remove(personaKey);
    });
    return run;
  }

  /// 清空排队链（仅测试用，生产不调）。
  static void resetChainsForTesting() {
    _chains.clear();
  }

  Future<NetDiffResult> _observe({
    required String personaKey,
    required DateTime now,
  }) async {
    if (!await store.personaDirExists(personaKey)) {
      return const NetDiffResult();
    }

    final List<MemoryObjectState> current = await store.objectStates(personaKey);
    final List<MemoryBaselineRow> rows = await _readBaselines(personaKey);

    if (rows.isEmpty) {
      await _writeBaseline(personaKey: personaKey, current: current, now: now);
      return const NetDiffResult.firstBaseline();
    }

    final Map<String, MemoryBaselineRow> previous = <String, MemoryBaselineRow>{
      for (final MemoryBaselineRow row in rows) row.path: row,
    };
    final Set<String> currentPaths = <String>{
      for (final MemoryObjectState state in current) state.relativePath,
    };

    final List<String> added = <String>[];
    final List<String> changed = <String>[];
    for (final MemoryObjectState state in current) {
      final MemoryBaselineRow? before = previous[state.relativePath];
      if (before == null) {
        added.add(state.relativePath);
      } else if (before.sha256 != state.sha256) {
        changed.add(state.relativePath);
      }
    }
    final List<String> removed = <String>[
      for (final MemoryBaselineRow row in rows)
        if (!currentPaths.contains(row.path)) row.path,
    ];
    added.sort();
    changed.sort();
    removed.sort();

    final NetDiffResult result = NetDiffResult(
      added: List<String>.unmodifiable(added),
      changed: List<String>.unmodifiable(changed),
      removed: List<String>.unmodifiable(removed),
    );
    if (result.isEmpty) return result; // 净差为零：不写库、不产事件

    final String first = added.isNotEmpty
        ? added.first
        : (changed.isNotEmpty ? changed.first : removed.first);
    final JournalEvent event = JournalEvent(
      at: now,
      kind: kJournalKindMemoryChange,
      objectId: 'net-diff',
      path: first,
      revision: 0,
      afterHash: 'none',
      actorKind: 'system',
      note: _eventNote(result),
    );

    await db.transaction(() async {
      await _writeBaseline(personaKey: personaKey, current: current, now: now);
      await store.appendEvent(personaKey, event);
    });
    return result;
  }

  /// 基线推进：整表替换该 persona 的行（须在事务内调用）。
  ///
  /// 用「删了重插」而不是逐行 upsert：消失的对象在 upsert 里永远不会被清掉，
  /// 基线会越积越大，且每轮都把已删对象再报一次「消失」。
  Future<void> _writeBaseline({
    required String personaKey,
    required List<MemoryObjectState> current,
    required DateTime now,
  }) async {
    final int updatedAtMs = now.millisecondsSinceEpoch;
    await (db.delete(db.memoryBaselines)
          ..where((MemoryBaselines t) => t.personaKey.equals(personaKey)))
        .go();
    if (current.isEmpty) return;
    await db.batch((Batch batch) {
      batch.insertAll(
        db.memoryBaselines,
        <MemoryBaselinesCompanion>[
          for (final MemoryObjectState state in current)
            MemoryBaselinesCompanion.insert(
              personaKey: personaKey,
              path: state.relativePath,
              sha256: state.sha256,
              sizeBytes: state.sizeBytes,
              mtimeMs: state.mtimeMs,
              revision: state.revision,
              updatedAtMs: updatedAtMs,
            ),
        ],
      );
    });
  }

  Future<List<MemoryBaselineRow>> _readBaselines(String personaKey) {
    return (db.select(db.memoryBaselines)
          ..where((MemoryBaselines t) => t.personaKey.equals(personaKey)))
        .get();
  }

  /// 事件 note：条数 + 少量路径，单行（journal 一行一事件）。
  static String _eventNote(NetDiffResult result) {
    final List<String> parts = <String>[
      'added=${result.added.length}',
      'changed=${result.changed.length}',
      'removed=${result.removed.length}',
    ];
    final List<String> paths = <String>[
      ...result.added.take(eventPathLimit),
      ...result.changed.take(eventPathLimit),
      ...result.removed.take(eventPathLimit),
    ];
    if (paths.isNotEmpty) parts.add('paths=${paths.join(';')}');
    return parts.join(' ');
  }
}
