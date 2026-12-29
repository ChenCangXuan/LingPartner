import 'dart:convert';

import 'package:crypto/crypto.dart';

/// L4 用户画像的值类型（契约 `05` §5.3 / §5.4 / §5.5）。
///
/// ## 为什么单独一个文件
///
/// 画像有四方共同语言：写入校验器要判八格形态，[PortraitStore] 要读写与比对，
/// 生成器要产出网格，统计与界面（M5+）要读快照。四方各写一份解析/渲染，
/// 就会出现「写的形态」与「读的形态」不是同一个字节序列——那正是 M4 判据
/// 「当日 `portrait/<date>.md` 真实落盘」最容易被糊过去的地方。
///
/// 所以八格顺序、行内证据形态、日期键、对象 ID、证据集合哈希都只在这里定义一次。

/// 八格的固定顺序（`05` §5.2）。顺序不是排版偏好：快照是完整重写，
/// 顺序一变，同样的内容就会渲染出不同字节，幂等判据随之失效。
const List<String> kPortraitCellOrder = <String>[
  'who',
  'focus',
  'mood',
  'worries',
  'values',
  'preferences',
  'patterns',
  'open',
];

/// 每格句子上限（`05` §5.2）。
const int kPortraitMaxStatementsPerCell = 5;

/// 每格字符预算（`05` §5.10，超出按 open → patterns → worries 截断）。
const int kPortraitMaxCellChars = 250;

/// 画像小节整体预算（`05` §5.10）。
const int kPortraitSectionChars = 2000;

/// 段预算超限时的截断顺序（`05` §5.10：`open` → `patterns` → `worries`）。
///
/// 只列这三格是契约原文的口径：其余五格是画像主干，先丢临时的状态与模式，
/// 才谈得上压进段预算。
const List<String> kPortraitTruncationCellOrder = <String>[
  'open',
  'patterns',
  'worries',
];

/// 行内证据形态允许的证据种类闭集（`05` §5.4.3 与 `03` §3.8.4 的对象种类）。
const Set<String> kPortraitEvidenceKinds = <String>{
  'episode',
  'impression',
  'belief',
  'memory',
  'session_entry',
};

/// 行尾证据标记：`[episode:ep_20261109_01@1]`。
///
/// 只允许出现在**行尾**且必须紧跟行末——允许出现在句中就等于允许模型
/// 随手写一个引用而不承担「这句话由它支撑」的语义。
final RegExp kPortraitEvidenceMark = RegExp(
  r'\[([a-z_]+):([^\]@\s]+)@(\d+)\]',
);

/// 一天的日期键（本地日）：`YYYY-MM-DD`。
String portraitDateKey(DateTime at) {
  final DateTime local = at.isUtc ? at.toLocal() : at;
  final String m = local.month.toString().padLeft(2, '0');
  final String d = local.day.toString().padLeft(2, '0');
  return '${local.year}-$m-$d';
}

/// 从文件名/日期键解析回本地日零点；非法返回 null。
DateTime? tryParsePortraitDateKey(String raw) {
  final RegExpMatch? m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(raw);
  if (m == null) return null;
  final int? y = int.tryParse(m.group(1)!);
  final int? mo = int.tryParse(m.group(2)!);
  final int? d = int.tryParse(m.group(3)!);
  if (y == null || mo == null || d == null) return null;
  final DateTime at = DateTime(y, mo, d);
  if (at.year != y || at.month != mo || at.day != d) return null;
  return at;
}

/// 画像对象 ID：`pt-<persona_key>-<YYYY-MM-DD>`（`05` §5.3.1）。
String portraitObjectId(String personaKey, String dateKey) =>
    'pt-$personaKey-$dateKey';

/// 画像文件相对路径：`portrait/<YYYY-MM-DD>.md`（`05` §5.3）。
String portraitRelativePath(String dateKey) => 'portrait/$dateKey.md';

/// 一条证据引用（`{kind, id, revision}`，`05` §5.3.1）。
class PortraitEvidenceRef {
  const PortraitEvidenceRef({
    required this.kind,
    required this.id,
    required this.revision,
  });

  final String kind;
  final String id;
  final int revision;

  String get mark => '[$kind:$id@$revision]';

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'id': id,
    'revision': revision,
  };

  static PortraitEvidenceRef? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? kind = raw['kind'];
    final Object? id = raw['id'];
    final Object? rev = raw['revision'];
    if (kind is! String || kind.isEmpty) return null;
    if (id is! String || id.isEmpty) return null;
    if (rev is! int || rev < 1) return null;
    return PortraitEvidenceRef(kind: kind, id: id, revision: rev);
  }

  @override
  bool operator ==(Object other) =>
      other is PortraitEvidenceRef &&
      other.kind == kind &&
      other.id == id &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(kind, id, revision);

  @override
  String toString() => '$kind:$id@$revision';
}

/// 一条画像陈述：正文 + 行尾证据引用 + 状态（`05` 对外接口表）。
class PortraitStatement {
  const PortraitStatement({
    required this.text,
    this.evidenceRefs = const <PortraitEvidenceRef>[],
    this.status = 'active',
  });

  final String text;
  final List<PortraitEvidenceRef> evidenceRefs;
  final String status;

  /// 渲染成一行：`- <text>[kind:id@rev][kind:id@rev]`。
  String render() {
    final StringBuffer buffer = StringBuffer('- ')..write(text);
    for (final PortraitEvidenceRef ref in evidenceRefs) {
      buffer.write(ref.mark);
    }
    return buffer.toString();
  }

  /// 解析一行；形态不合法返回 null（调用方决定是拒绝还是忽略）。
  static PortraitStatement? tryParse(String line) {
    String rest = line.trim();
    if (!rest.startsWith('- ')) return null;
    rest = rest.substring(2);
    final List<PortraitEvidenceRef> refs = <PortraitEvidenceRef>[];
    while (true) {
      final RegExpMatch? m = RegExp(r'\[([a-z_]+):([^\]@\s]+)@(\d+)\]$')
          .firstMatch(rest);
      if (m == null) break;
      final int? rev = int.tryParse(m.group(3)!);
      if (rev == null || rev < 1) break;
      refs.insert(0, PortraitEvidenceRef(
        kind: m.group(1)!,
        id: m.group(2)!,
        revision: rev,
      ));
      rest = rest.substring(0, m.start).trimRight();
    }
    if (refs.isEmpty) return null;
    if (rest.trim().isEmpty) return null;
    return PortraitStatement(text: rest, evidenceRefs: refs);
  }
}

/// 八格网格（`05` 对外接口：`Map<PortraitCellKey, List<PortraitStatement>>`）。
typedef PortraitGrid = Map<String, List<PortraitStatement>>;

/// 空网格：八格全空但标题齐全（`05` §5.8.5）。
PortraitGrid emptyPortraitGrid() => <String, List<PortraitStatement>>{
  for (final String cell in kPortraitCellOrder) cell: <PortraitStatement>[],
};

/// 校验单条结构化问题（供 L4 重写闭环向模型逐条反馈）。
class PortraitValidationIssue {
  const PortraitValidationIssue({
    required this.cell,
    required this.reason,
    this.statementIndex,
  });

  final String cell;
  final String reason;
  final int? statementIndex;

  String format() => statementIndex == null
      ? '[$cell] $reason'
      : '[$cell 第${statementIndex! + 1}条] $reason';
}

/// 网格硬校验结论（只检不改：绝不静默截断或丢弃）。
class PortraitValidationResult {
  const PortraitValidationResult({
    required this.issues,
    required this.truncatedCells,
  });

  final List<PortraitValidationIssue> issues;
  final List<String> truncatedCells;

  bool get ok => issues.isEmpty;
}

/// 正文形态错误。
class PortraitBodyFormatException implements Exception {
  const PortraitBodyFormatException(this.detail);

  final String detail;

  @override
  String toString() => 'PortraitBodyFormatException($detail)';
}

/// 八格正文的渲染与解析（**唯一**实现）。
abstract final class PortraitBody {
  /// 渲染：八格按固定顺序，每格标题必在；空格只有标题，其下无正文行。
  ///
  /// 渲染即预算闸（`05` §5.10）：先按格预算、再按段预算整条丢弃陈述，
  /// 所以落盘正文与回读正文天然在同一预算内，不需要读侧再补一次截断。
  static String render(PortraitGrid grid) => renderDiagnostics(grid).body;

  /// 只读提示词视图：按同口径预算截断后仅输出八格二级标题与 `- ${statement.text}`，
  /// 不拼行尾 `[kind:id@rev]` 内部证据标记，防止模型把存储元数据复述给用户。
  static String renderForPrompt(PortraitGrid grid) {
    final PortraitGrid clamped = renderDiagnostics(grid).grid;
    final StringBuffer buffer = StringBuffer();
    for (int i = 0; i < kPortraitCellOrder.length; i++) {
      final String cell = kPortraitCellOrder[i];
      if (i > 0) buffer.writeln();
      buffer.writeln('## $cell');
      for (final PortraitStatement statement
          in clamped[cell] ?? const <PortraitStatement>[]) {
        buffer.writeln('- ${statement.text}');
      }
    }
    return buffer.toString();
  }

  /// 带诊断的渲染（`05` §5.10 的 `truncatedCells` 由这里产出）。
  ///
  /// 截断只按陈述条为单位（整条丢，不切半个陈述），标题永不丢，
  /// 于是「某格被截空」仍然留下一个可见的空格标题，不会静默失明。
  static PortraitRenderResult renderDiagnostics(
    PortraitGrid grid, {
    int cellLimit = kPortraitMaxCellChars,
    int sectionLimit = kPortraitSectionChars,
  }) {
    // 深拷贝：截断是纯函数，绝不能回写调用方的 grid。
    final Map<String, List<PortraitStatement>> kept =
        <String, List<PortraitStatement>>{
      for (final String cell in kPortraitCellOrder)
        cell: List<PortraitStatement>.of(
          grid[cell] ?? const <PortraitStatement>[],
        ),
    };
    // 记的是「被截的先后」：诊断要能按发生顺序读，而不是让人再去排一次。
    final List<String> truncated = <String>[];
    void markTruncated(String cell) {
      if (!truncated.contains(cell)) truncated.add(cell);
    }

    // 第一遍：单格预算。
    for (final String cell in kPortraitCellOrder) {
      while (kept[cell]!.isNotEmpty &&
          _cellChars(kept[cell]!) > cellLimit) {
        kept[cell]!.removeLast();
        markTruncated(cell);
      }
    }

    // 第二遍：段预算，按契约给的顺序继续整条丢。
    for (final String cell in kPortraitTruncationCellOrder) {
      while (_sectionChars(kept) > sectionLimit && kept[cell]!.isNotEmpty) {
        kept[cell]!.removeLast();
        markTruncated(cell);
      }
    }
    // 兜底：三格清空仍超预算时才按八格逆序继续丢。按契约的字面（只授权三格）
    // 这段本不该有，但 2,000 的段预算要真是上限就必须留一条出口。实测口径：
    // 格预算 250 先落地后，八格全顶满的段长最多约 8×(7+251)+7 = 2,071，
    // 丢掉 open 一条（251）即回 1,820，故这段在实际输入下不可达；留着只为
    // 「段预算绝不超」这句承诺不被极端输入击穿，标题始终保留，不存在整格消失。
    for (final String cell in kPortraitCellOrder.reversed) {
      while (_sectionChars(kept) > sectionLimit && kept[cell]!.isNotEmpty) {
        kept[cell]!.removeLast();
        markTruncated(cell);
      }
    }

    return PortraitRenderResult(
      body: _compose(kept),
      grid: kept,
      truncatedCells: List<String>.unmodifiable(truncated),
      cellChars: <String, int>{
        for (final String cell in kPortraitCellOrder)
          cell: _cellChars(kept[cell]!),
      },
      sectionChars: _sectionChars(kept),
    );
  }

  /// 把任意 grid 归一成「落盘口径」：渲染一次（预算截断）再解析回来。
  ///
  /// 写入层用它把候选归一，于是判幂等、判反振荡、比较 diff 的口径与盘上
  /// 那份完全一致——否则超预算的候选每次都比盘上多几条，永远判不等。
  static PortraitGrid clamp(PortraitGrid grid) =>
      renderDiagnostics(grid).grid;

  /// 硬校验：只校验不静默丢弃或截断，任何超限/缺引用均返回逐条错误列表。
  static PortraitValidationResult validateGrid(
    PortraitGrid grid, {
    int maxStatementsPerCell = kPortraitMaxStatementsPerCell,
    int cellLimit = kPortraitMaxCellChars,
    int sectionLimit = kPortraitSectionChars,
  }) {
    final List<PortraitValidationIssue> issues = <PortraitValidationIssue>[];
    final List<String> truncated = <String>[];
    for (final String cell in kPortraitCellOrder) {
      final List<PortraitStatement> list = grid[cell] ?? const <PortraitStatement>[];
      if (list.length > maxStatementsPerCell) {
        truncated.add(cell);
        issues.add(
          PortraitValidationIssue(
            cell: cell,
            reason:
                '条目数超过上限 ($maxStatementsPerCell 条)，当前 ${list.length} 条；请合并或删减',
          ),
        );
      }
      for (int i = 0; i < list.length; i++) {
        final PortraitStatement item = list[i];
        if (item.text.trim().isEmpty) {
          issues.add(
            PortraitValidationIssue(
              cell: cell,
              statementIndex: i,
              reason: '陈述正文不能为空',
            ),
          );
        }
        if (item.evidenceRefs.isEmpty) {
          issues.add(
            PortraitValidationIssue(
              cell: cell,
              statementIndex: i,
              reason: '缺少有效 evidenceRefs 引用',
            ),
          );
        }
      }
      final int chars = _cellChars(list);
      if (chars > cellLimit) {
        if (!truncated.contains(cell)) truncated.add(cell);
        issues.add(
          PortraitValidationIssue(
            cell: cell,
            reason: '单格字符数超过上限 ($cellLimit 字)，当前 $chars 字；请精简表达',
          ),
        );
      }
    }
    final int total = _sectionChars(grid);
    if (total > sectionLimit) {
      issues.add(
        PortraitValidationIssue(
          cell: '_section',
          reason: '八格总渲染字符超过上限 ($sectionLimit 字)，当前 $total 字；请精简各格陈述',
        ),
      );
    }
    return PortraitValidationResult(
      issues: List<PortraitValidationIssue>.unmodifiable(issues),
      truncatedCells: List<String>.unmodifiable(truncated),
    );
  }

  /// 一格的字符数：只数陈述行本身，不含标题与空行。
  static int _cellChars(List<PortraitStatement> statements) {
    int total = 0;
    for (final PortraitStatement statement in statements) {
      total += statement.render().runes.length;
    }
    return total;
  }

  /// 段字符数按**最终正文**计（含标题与空行）：盘上那一份就是被预算约束的那一份。
  static int _sectionChars(Map<String, List<PortraitStatement>> grid) =>
      _compose(grid).runes.length;

  static String _compose(Map<String, List<PortraitStatement>> grid) {
    final StringBuffer buffer = StringBuffer();
    for (int i = 0; i < kPortraitCellOrder.length; i++) {
      final String cell = kPortraitCellOrder[i];
      if (i > 0) buffer.writeln();
      buffer.writeln('## $cell');
      for (final PortraitStatement statement
          in grid[cell] ?? const <PortraitStatement>[]) {
        buffer.writeln(statement.render());
      }
    }
    return buffer.toString();
  }

  /// 解析：只认得八格标题、空行与 `- ` 行；其余一律拒绝。
  ///
  /// 拒绝而不是忽略，是因为「多出来一段不是八格的正文」意味着生成器没按
  /// 契约产出，静默丢弃会让盘上快照与模型输出悄悄不一致。
  static PortraitGrid parse(String body) {
    final PortraitGrid grid = emptyPortraitGrid();
    int nextIndex = 0;
    String? current;
    final List<String> lines = body.split('\n');
    for (final String raw in lines) {
      final String line = raw.trimRight();
      if (line.trim().isEmpty) continue;
      if (line.startsWith('## ')) {
        final String heading = line.substring(3).trim();
        final int index = kPortraitCellOrder.indexOf(heading);
        if (index < 0) {
          throw PortraitBodyFormatException('portrait_cell_unknown:$heading');
        }
        // 顺序固定且不得重复/回退：下一个标题必须正好是下一格。
        if (index != nextIndex) {
          throw const PortraitBodyFormatException('portrait_cell_order');
        }
        nextIndex = index + 1;
        current = heading;
        continue;
      }
      if (current == null) {
        throw const PortraitBodyFormatException('portrait_body_before_heading');
      }
      if (!line.startsWith('- ')) {
        throw PortraitBodyFormatException('portrait_line_shape:$line');
      }
      final PortraitStatement? statement = PortraitStatement.tryParse(line);
      if (statement == null) {
        throw PortraitBodyFormatException('portrait_line_evidence:$line');
      }
      final List<PortraitStatement> cell = grid[current]!;
      if (cell.length >= kPortraitMaxStatementsPerCell) {
        throw PortraitBodyFormatException('portrait_cell_too_many:$current');
      }
      cell.add(statement);
    }
    if (current == null) {
      throw const PortraitBodyFormatException('portrait_body_empty');
    }
    if (nextIndex != kPortraitCellOrder.length) {
      throw const PortraitBodyFormatException('portrait_cell_order');
    }
    return grid;
  }
}

/// 一次八格渲染的结果与诊断（`05` §5.10 的 `renderDiagnostics` 载体）。
class PortraitRenderResult {
  const PortraitRenderResult({
    required this.body,
    required this.grid,
    this.truncatedCells = const <String>[],
    this.cellChars = const <String, int>{},
    this.sectionChars = 0,
  });

  /// 最终正文（已被预算约束）。
  final String body;

  /// 截断后实际渲染的八格（与 [body] 严格对应，写入层据此归一候选）。
  final PortraitGrid grid;

  /// 因预算被截断的格，按**实际截断先后**去重（`open` 先于 `patterns`）。
  final List<String> truncatedCells;

  /// 每格截断后的字符数（诊断用，不含标题）。
  final Map<String, int> cellChars;

  /// 整段字符数（含八格标题与空行，与落盘正文同一口径）。
  final int sectionChars;

  bool get wasTruncated => truncatedCells.isNotEmpty;
}

/// 证据集合哈希（`05` §5.8.3：幂等键 = persona_key + cell + evidence_set_hash）。
///
/// 算法与 `partner/evidence_set_hash.dart` 一致（排序后 sha256 前 16 位）。
/// 为什么不在数据层直接复用那个类：`lib/data/**` 不引用 `lib/partner/**`
/// （分层纪律），两份实现对同一输入必须给出同一串，测试 `portrait_store_test`
/// 里有一条对拍用例守着它。
abstract final class PortraitEvidenceSetHash {
  static const int length = 16;

  static String of(List<PortraitEvidenceRef> refs) {
    final List<PortraitEvidenceRef> sorted =
        List<PortraitEvidenceRef>.of(refs)..sort((a, b) {
          final int k = a.kind.compareTo(b.kind);
          if (k != 0) return k;
          final int i = a.id.compareTo(b.id);
          if (i != 0) return i;
          return a.revision.compareTo(b.revision);
        });
    final String joined = sorted.map((r) => '${r.kind}:${r.id}@${r.revision}')
        .join('|');
    final String digest = sha256.convert(utf8.encode(joined)).toString();
    return digest.substring(0, length);
  }
}

/// 跨伙伴共享用户画像使用的规范化人格键。
const String kSharedPortraitPersonaKey = 'shared';

/// 输入给生成器的一条 L3 证据（`05` §5.4.1：生成输入**只有** L3）。
class PortraitEvidenceItem {
  const PortraitEvidenceItem({
    required this.objectId,
    required this.kind,
    required this.revision,
    required this.type,
    required this.body,
    this.summary = '',
    this.occurredAt,
    this.salience = 0,
    this.independence = 'independent',
    this.personaKey = '',
  });

  final String objectId;
  final String kind;
  final int revision;
  final String type;
  final String body;
  final String summary;
  final DateTime? occurredAt;
  final double salience;

  /// 独立性标记：independent / duplicate / restatement / sourceless（`03` §3.8.3）。
  final String independence;

  /// 该条原始 L3 证据所属伙伴键（用于跨伙伴共享画像来源归属）。
  final String personaKey;

  PortraitEvidenceRef get ref =>
      PortraitEvidenceRef(kind: kind, id: objectId, revision: revision);
}

/// 一批证据（`05` §5.4.1 的「EvidenceSet」）。
class EvidenceSet {
  const EvidenceSet({required this.personaKey, required this.items});

  const EvidenceSet.empty(this.personaKey) : items = const <PortraitEvidenceItem>[];

  final String personaKey;
  final List<PortraitEvidenceItem> items;

  bool get isEmpty => items.isEmpty;

  List<PortraitEvidenceRef> get refs =>
      items.map((item) => item.ref).toList(growable: false);

  String get hash => PortraitEvidenceSetHash.of(refs);

  /// 去重后的来源（写入画像 front-matter 的 `sources`）。
  ///
  /// 形态是裸对象 ID：`05` §5.3.1 的 sources 语义是「这份快照从哪些对象派生」，
  /// 而裸 ID 正好是 `MemoryWriteValidator` 第 5 项可解析的形态之一。
  List<String> get sourceIds {
    final List<String> out = <String>[];
    for (final PortraitEvidenceItem item in items) {
      if (!out.contains(item.objectId)) out.add(item.objectId);
    }
    return out;
  }
}

/// L2 数值快照（`05` §5.4.1「L2 数值」）。与 `router.L2Snapshot` 同形，
/// 但数据层不能引用路由层，因此在这里给一个只读投影。
class L2State {
  const L2State({this.values = const <String, double>{}, this.sampleSize = 0});

  const L2State.empty() : values = const <String, double>{}, sampleSize = 0;

  final Map<String, double> values;
  final int sampleSize;

  bool get isEmpty => values.isEmpty;
}

/// 一份画像快照（`05` §5.3）。
class PortraitSnapshot {
  const PortraitSnapshot({
    required this.personaKey,
    required this.dateKey,
    required this.periodStart,
    required this.periodEnd,
    required this.revision,
    required this.status,
    required this.updatedAt,
    required this.grid,
    this.evidenceRefs = const <PortraitEvidenceRef>[],
    this.carried = false,
    this.carriedFrom,
    this.summary = 'L4 用户画像快照（八格）',
    this.evidenceSetHash = '',
  });

  final String personaKey;
  final String dateKey;
  final String periodStart;
  final String periodEnd;
  final int revision;
  final String status;
  final String updatedAt;
  final PortraitGrid grid;
  final List<PortraitEvidenceRef> evidenceRefs;
  final bool carried;
  final String? carriedFrom;
  final String summary;
  final String evidenceSetHash;

  String get objectId => portraitObjectId(personaKey, dateKey);

  String get relativePath => portraitRelativePath(dateKey);

  String get body => PortraitBody.render(grid);

  bool get isDraft => status == 'draft';

  /// 网格是否八格全空（`05` §5.8.5）。
  bool get isEmptyGrid =>
      kPortraitCellOrder.every((cell) => (grid[cell] ?? const []).isEmpty);

  /// 落盘 front-matter（`05` §5.3.1 的全部键）。
  ///
  /// [revision] 可覆盖：写入时 revision 由盘上基线 +1 得出，快照对象自己那份
  /// 只是「生成时的意图值」，以写入层的为准。
  Map<String, Object?> toFrontMatter({int? revision}) {
    final int effectiveRevision = revision ?? this.revision;
    return <String, Object?>{
      'id': objectId,
      'persona_key': personaKey,
      'type': 'portrait',
      'revision': effectiveRevision,
      'summary': summary,
      'updated_at': updatedAt,
      'sources': evidenceRefs.isEmpty
          ? const <String>[]
          : evidenceRefs.map((r) => r.id).toSet().toList(growable: false),
      'confidence': null,
      'status': status,
      'backing_mode': 'retiring',
      'period_start': periodStart,
      'period_end': periodEnd,
      'evidence_refs':
          evidenceRefs.map((r) => r.toJson()).toList(growable: false),
      'evidence_set_hash': evidenceSetHash,
      if (carried) 'carried': true,
      if (carried && carriedFrom != null) 'carried_from': carriedFrom,
    };
  }

  PortraitSnapshot copyWith({
    int? revision,
    String? updatedAt,
    bool? carried,
    String? carriedFrom,
  }) {
    return PortraitSnapshot(
      personaKey: personaKey,
      dateKey: dateKey,
      periodStart: periodStart,
      periodEnd: periodEnd,
      revision: revision ?? this.revision,
      status: status,
      updatedAt: updatedAt ?? this.updatedAt,
      grid: grid,
      evidenceRefs: evidenceRefs,
      carried: carried ?? this.carried,
      carriedFrom: carriedFrom ?? this.carriedFrom,
      summary: summary,
      evidenceSetHash: evidenceSetHash,
    );
  }
}

/// `resolve` 的三态结果（`05` §5.5.1）。
class ResolvedPortrait {
  const ResolvedPortrait({
    required this.covered,
    required this.message,
    this.snapshot,
  });

  final bool covered;
  final String message;
  final PortraitSnapshot? snapshot;

  bool get carried => snapshot?.carried ?? false;

  String? get carriedFrom => snapshot?.carriedFrom;

  DateTime? get date {
    final String? key = snapshot?.dateKey;
    return key == null ? null : tryParsePortraitDateKey(key);
  }
}

/// 单格 diff（`05` §5.5.3）。
class PortraitCellDiff {
  const PortraitCellDiff({
    required this.cell,
    required this.changed,
    required this.same,
    required this.onlyInA,
    required this.onlyInB,
  });

  final String cell;
  final bool changed;
  final bool same;
  final bool onlyInA;
  final bool onlyInB;
}

/// 两份快照的 diff，必须带两个日期与两个 revision。
class PortraitDiff {
  const PortraitDiff({
    required this.dateA,
    required this.dateB,
    required this.revisionA,
    required this.revisionB,
    required this.cells,
  });

  final String dateA;
  final String dateB;
  final int? revisionA;
  final int? revisionB;
  final List<PortraitCellDiff> cells;
}
