/// 记忆巡检的执行记录（契约 `09-数据与写链.md` §9.8.3；任务书 §三 C）。
///
/// ## 这份文件解决什么
///
/// 巡检是「只读加受限修复」，跑完必须留下可追溯的一行行结论：哪一项、判据
/// 结论是什么、报出几条、修了什么、涉及哪些对象 ID 与相对路径。但记录**不能
/// 含对象正文**（§9.8.3「记录里不出现正文」）——巡检日志一旦带上正文，就等于
/// 在 `exports/` 下造了第二份记忆真源，导出包会把用户正文带出应用私有域。
///
/// 因此这里刻意只允许四个字段：稳定码、对象 ID、相对路径、计数。字段表本身
/// 就是「不写正文」这条纪律的实现（见 [InspectorFinding]），未来想加正文位
/// 就得先改这张表，改不动就等于纪律守住了。
///
/// ## 落点与命名（任务书裁定一）
///
/// 记录不新增顶层根、不进 `personas/`、不进 `runtime/`，而是落在现有的
/// `exports/` 下：`exports/` + [kInspectorRecordDirSegment]（`巡检`）+ personaKey
/// + `<YYYY-MM-DD>-<daily|weekly>.md`。顶层业务根仍是四个（`09` §9.1.5），
/// 巡检记录只是 exports 这个根里的一个子目录，不动 `PartnerPaths.productRoots`。
///
/// ## 同一份覆盖同一份
///
/// 同一个 (personaKey, 日期, 范围) 只允许存在一份记录：当天重跑（启动补跑、
/// 探针手动 run、日界触发）覆盖它，而不是追加出第二份。理由与日 rollup 的幂等
/// 键同理——两份同日记录会让「今天到底跑过没有」变成需要猜的问题。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// `exports/` 下巡检记录的目录段（任务书裁定一；契约 `09` §9.8.3 的落点）。
///
/// 与其余目录段一样是**稳定字面量**：它进记录路径、进证据、进报告，改名等于
/// 让历史记录失联。
const String kInspectorRecordDirSegment = '巡检';

/// findings 单行字符上限（审核 F8：单行 200 字符）。
///
/// 上限的作用不是省磁盘，而是防止某个异常对象 ID/路径把一行撑成一条正文通道。
const int kInspectorFindingLineMaxChars = 200;

/// 巡检范围：每日档与每周档（契约 `09` §9.8.3 的节奏表）。
enum InspectorScope {
  /// 每日：只跑第 1/5/6 项。
  daily('daily'),

  /// 每周：跑全部七项，顺序与契约表一致。
  weekly('weekly');

  const InspectorScope(this.wire);

  /// 稳定字符串码（进文件名与记录头，不随枚举名变化）。
  final String wire;

  static InspectorScope? tryParse(Object? raw) {
    for (final InspectorScope scope in values) {
      if (scope.wire == raw) return scope;
    }
    return null;
  }
}

/// 判据结论（契约 `09` §9.8.2 的「判据结论」列）。
enum InspectorVerdict {
  /// 该范围内没有异常。
  pass('pass'),

  /// 检出异常（修复与否看 `repaired`）。
  violation('violation'),

  /// 本机拿不到判定所需的信息——**不等于通过**。
  ///
  /// 这个值的存在是「宁可少报一条异常，也不误判」这条纪律的容器：拿不准时
  /// 如实写「判不了」，而不是把空结论当绿。
  unjudgeable('unjudgeable'),

  /// 检查项自身执行失败（异常被吞后记一个稳定码，不阻断其余项）。
  failed('failed');

  const InspectorVerdict(this.wire);

  final String wire;
}

/// 一条检出项：**只有四个字段**（审核 F8）。
///
/// 缺什么写 `-`，不写空串：空串在 Markdown 里看不出来，读记录的人会以为那列
/// 被截断了。
class InspectorFinding {
  const InspectorFinding({
    required this.code,
    this.objectId,
    this.relativePath,
    this.count,
  });

  /// 稳定原因码（例如 `orphan_source`、`sources_all_unresolved`）。
  final String code;

  /// 涉及的心智对象 ID；不适用为 null。
  final String? objectId;

  /// persona 根相对的路径（**不是绝对路径**，§9.8.3 与任务书 §五 都禁绝对路径）。
  final String? relativePath;

  /// 计数；不适用为 null。
  final int? count;

  /// 记录里的那一行：`- <code> | <objectId> | <relativePath> | <count>`。
  ///
  /// [kInspectorFindingLineMaxChars] 之外的尾部被截断并加省略号：宁可丢尾部
  /// 细节，也不让一行突破上限。
  String line() {
    final String object = _orDash(objectId);
    final String path = _orDash(relativePath);
    final String countText = count == null ? '-' : count!.toString();
    final String raw = '- $code | $object | $path | $countText';
    if (raw.length <= kInspectorFindingLineMaxChars) return raw;
    return '${raw.substring(0, kInspectorFindingLineMaxChars - 3)}...';
  }

  /// 机器可读形态（探针与证据用；字段集与 [line] 一致）。
  Map<String, Object?> toWire() => <String, Object?>{
    'code': code,
    'object_id': objectId,
    'relative_path': relativePath,
    'count': count,
  };

  static String _orDash(String? value) =>
      (value == null || value.isEmpty) ? '-' : value;
}

/// 一个检查项的结果。
class InspectorCheckResult {
  const InspectorCheckResult({
    required this.id,
    required this.title,
    required this.verdict,
    required this.reported,
    required this.repaired,
    this.mutated = 0,
    this.findings = const <InspectorFinding>[],
  });

  /// 检查项 ID（`09` §9.8.2 表格七项，字面量固定）。
  final String id;

  /// 人类可读的项名（进记录头，不参与机器判定）。
  final String title;

  final InspectorVerdict verdict;

  /// 报出的异常条数（**不是** findings 长度：一个发现可能覆盖多个对象）。
  final int reported;

  /// 实际修复条数（只报项恒 0）。
  final int repaired;

  /// 真正改过磁盘的条数：只记账、不动对象文件的档位不计。
  ///
  /// 与 [repaired] 分开，是为了让「修了」与「写了」不再被同一个读数混掉。
  final int mutated;

  final List<InspectorFinding> findings;

  bool get hasViolation => verdict == InspectorVerdict.violation;

  Map<String, Object?> toWire() => <String, Object?>{
    'id': id,
    'title': title,
    'verdict': verdict.wire,
    'reported': reported,
    'repaired': repaired,
    'mutated': mutated,
    'findings': findings
        .map((InspectorFinding f) => f.toWire())
        .toList(growable: false),
  };
}

/// 一次巡检的完整记录。
class InspectorRecord {
  const InspectorRecord({
    required this.personaKey,
    required this.dateKey,
    required this.scope,
    required this.startedAt,
    required this.finishedAt,
    required this.checks,
  });

  final String personaKey;

  /// 本地日 `YYYY-MM-DD`（与画像日期键同形，便于人读）。
  final String dateKey;

  final InspectorScope scope;
  final DateTime startedAt;
  final DateTime finishedAt;
  final List<InspectorCheckResult> checks;

  int get reportedTotal =>
      checks.fold<int>(0, (int sum, InspectorCheckResult c) => sum + c.reported);

  int get repairedTotal =>
      checks.fold<int>(0, (int sum, InspectorCheckResult c) => sum + c.repaired);

  int get mutatedTotal =>
      checks.fold<int>(0, (int sum, InspectorCheckResult c) => sum + c.mutated);

  /// 记录级结论：任一项 `violation` 即 `violation`；否则任一项
  /// `unjudgeable` / `failed` 取较重者；全 `pass` 才 `pass`。
  ///
  /// 次序是刻意的：**判不了比通过更接近失败**，不许把 unjudgeable 折成 pass。
  InspectorVerdict get verdict {
    bool anyViolation = false;
    bool anyFailed = false;
    bool anyUnjudgeable = false;
    for (final InspectorCheckResult check in checks) {
      switch (check.verdict) {
        case InspectorVerdict.violation:
          anyViolation = true;
        case InspectorVerdict.failed:
          anyFailed = true;
        case InspectorVerdict.unjudgeable:
          anyUnjudgeable = true;
        case InspectorVerdict.pass:
          break;
      }
    }
    if (anyViolation) return InspectorVerdict.violation;
    if (anyFailed) return InspectorVerdict.failed;
    if (anyUnjudgeable) return InspectorVerdict.unjudgeable;
    return InspectorVerdict.pass;
  }

  Map<String, Object?> toWire() => <String, Object?>{
    'persona_key': personaKey,
    'date_key': dateKey,
    'scope': scope.wire,
    'started_at': startedAt.toIso8601String(),
    'finished_at': finishedAt.toIso8601String(),
    'verdict': verdict.wire,
    'reported_total': reportedTotal,
    'repaired_total': repairedTotal,
    'mutated_total': mutatedTotal,
    'checks': checks
        .map((InspectorCheckResult c) => c.toWire())
        .toList(growable: false),
  };
}

/// 本地日键 `YYYY-MM-DD`（用设备本地时区，不用 UTC：日界纪律同 `04` §4.1.3）。
String inspectorDateKey(DateTime at) {
  final DateTime local = at.toLocal();
  final String y = local.year.toString().padLeft(4, '0');
  final String m = local.month.toString().padLeft(2, '0');
  final String d = local.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// 巡检记录的写盘器：只负责「放在哪、叫什么、怎么写」。
///
/// 它**不判断**该不该写、写什么内容——那是 [MemoryInspector] 与调度器的事，
/// 这里只把已经算出来的结论落成一份确定的文本。
class InspectorRecordStore {
  InspectorRecordStore({
    required this.exportsRoot,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// `exports/` 根（`PartnerPaths.exportsDir` 的绝对目录）。
  final Directory exportsRoot;

  final DateTime Function() _clock;

  /// `exports/巡检/<personaKey>`。
  Directory personaRecordDir(String personaKey) => Directory(
    p.join(exportsRoot.path, kInspectorRecordDirSegment, personaKey),
  );

  /// 记录相对路径（相对 exportsRoot，进探针读数与证据，**不是绝对路径**）。
  String relativeRecordPath(
    String personaKey,
    String dateKey,
    InspectorScope scope,
  ) => p.posix.join(
    kInspectorRecordDirSegment,
    personaKey,
    '$dateKey-${scope.wire}.md',
  );

  /// 记录文件：`<dateKey>-<daily|weekly>.md`。
  File recordFile(String personaKey, String dateKey, InspectorScope scope) =>
      File(
        p.join(
          exportsRoot.path,
          kInspectorRecordDirSegment,
          personaKey,
          '$dateKey-${scope.wire}.md',
        ),
      );

  /// 该 (persona, 日期, 范围) 的记录是否已存在（启动补跑与重入保护都问它）。
  Future<bool> exists(
    String personaKey,
    String dateKey,
    InspectorScope scope,
  ) => recordFile(personaKey, dateKey, scope).exists();

  /// 写一份记录（同日同范围覆盖同一份）。
  ///
  /// 走「临时文件 + rename」（同 `04` §4.3.3 的原子写纪律）：读到半份记录的
  /// 人会把「还在写」误判成「内容缺失」。
  Future<File> write(InspectorRecord record) async {
    final File target = recordFile(
      record.personaKey,
      record.dateKey,
      record.scope,
    );
    await target.parent.create(recursive: true);
    final String content = render(record);
    final File temp = File('${target.path}.tmp');
    try {
      await temp.writeAsString(content, flush: true);
      await temp.rename(target.path);
    } catch (_) {
      if (await temp.exists()) {
        await temp.delete();
      }
      rethrow;
    }
    return target;
  }

  /// 渲染成确定文本（行序固定：同输入逐字节相同）。
  ///
  /// 表头给「谁、哪天、哪个范围、起止、汇总」，每项一节给「判据结论、报出、
  /// 修复、发现清单」。**正文一个字符都不进来**。
  String render(InspectorRecord record) {
    final StringBuffer out = StringBuffer();
    out.writeln('# 记忆巡检记录');
    out.writeln();
    out.writeln('- persona: ${record.personaKey}');
    out.writeln('- date: ${record.dateKey}');
    out.writeln('- scope: ${record.scope.wire}');
    out.writeln('- started_at: ${record.startedAt.toIso8601String()}');
    out.writeln('- finished_at: ${record.finishedAt.toIso8601String()}');
    out.writeln('- verdict: ${record.verdict.wire}');
    out.writeln('- checks: ${record.checks.length}');
    out.writeln('- reported_total: ${record.reportedTotal}');
    out.writeln('- repaired_total: ${record.repairedTotal}');
    out.writeln('- mutated_total: ${record.mutatedTotal}');
    out.writeln('- generated_at: ${_clock().toIso8601String()}');
    for (final InspectorCheckResult check in record.checks) {
      out.writeln();
      out.writeln('## ${check.id}');
      out.writeln('- title: ${check.title}');
      out.writeln('- verdict: ${check.verdict.wire}');
      out.writeln('- reported: ${check.reported}');
      out.writeln('- repaired: ${check.repaired}');
      out.writeln('- mutated: ${check.mutated}');
      for (final InspectorFinding finding in check.findings) {
        out.writeln(finding.line());
      }
    }
    return out.toString();
  }
}
