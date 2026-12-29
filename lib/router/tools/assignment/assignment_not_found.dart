/// `assignment-not-found` 拒投回执的构造与候选查询（契约 `02` §2.7.5，裁定 2026-12-12）。
///
/// ## 为什么单独一个文件
///
/// `assignment_request_flow.dart` 属已拆模块（`scripts/check_file_size_ratchet.py`
/// 硬上限 700 行），`worker_assignment_store.dart` 有存量棘轮上限（1600 行，只降不升）。
/// 拒投逻辑与候选查询合计六十多行，塞回任一处都会顶破上限。抽出来既守住两道门，
/// 也让「编号写错怎么答」只有一个出处。
///
/// ## 它解决什么
///
/// 改前：`wa-` 开头的编号在账本里查不到时，会被当成电脑端会话编号直投，换回
/// 电脑端一句「找不到该会话」——既不说明「你给的是工作线编号」，也不给正确的
/// 候选，模型只能去翻全量会话列表，翻着翻着就养成了「干脆直接用会话编号」的
/// 坏习惯（实测 13 份归档里 40 次失败，37 次是这一类）。
///
/// 改后：明确拒绝，并把**可直接复用**的候选（工作线 id 与对应会话 id 都给）
/// 一并回给模型，拿到就能重投。
library;

import '../../../data/db/databases.dart';
import '../../../data/db/worker_assignment_store.dart';

/// 工作线编号的族前缀（`WorkerAssignmentStore.insertWorkerRow` 生成 `wa-<微秒>[-序号]`）。
///
/// **只用来识别「必然是工作线编号」的那一侧**，不用来识别会话编号：会话编号的
/// 形状不是穷举闭集（契约 `06` §6.2.3 列了三种，壳侧自建会话的 `ses-` 不在其中），
/// 按前缀白名单认会话号会误拒。身份判据始终是「账本里有没有这一行」。
const String kWorklineIdPrefix = 'wa-';

/// 拒投回执里最多给几条候选（够用且不撑爆上下文）。
const int kAssignmentNotFoundCandidateLimit = 3;

/// 这个入参看起来像不像工作线编号（只判前缀，不查表）。
bool looksLikeWorklineId(String raw) =>
    raw.trim().startsWith(kWorklineIdPrefix);

/// 从工作线编号里取出内嵌的微秒时间戳（`wa-<微秒>[-序号]` → 微秒）。
///
/// 取不到返回 null（形态不对就退回「最近更新」排序，不猜）。
int? worklineStampOf(String raw) {
  final String s = raw.trim();
  if (!s.startsWith(kWorklineIdPrefix)) return null;
  final String rest = s.substring(kWorklineIdPrefix.length);
  final int dash = rest.indexOf('-');
  final String digits = dash < 0 ? rest : rest.substring(0, dash);
  if (digits.isEmpty) return null;
  for (int i = 0; i < digits.length; i++) {
    final int c = digits.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) return null;
  }
  return int.tryParse(digits);
}

/// 拒投回执的候选：按**编号内嵌时间戳的接近度**排序，取最近的 N 条。
///
/// ## 为什么按时间戳而不是按「最近更新」
///
/// 工作线编号形如 `wa-<微秒>[-序号]`，前段就是建账时刻。伙伴拿错编号几乎都是
/// 笔误——漏掉末尾序号、少打/多打一位数字——这时它与正确编号的内嵌时间戳只差
/// 几微秒到几秒。实测样本：错号 `wa-1796996527868480` 与真号
/// `wa-1796996527868495-2` 只差 15 微秒，而「最近更新」排序会把一条刚动过的
/// 无关工作线排到它前面。
///
/// 按标题算相似度更差：既要多读正文，也会把「名字像但不是它」的条目顶上来。
///
/// ## 兜底
///
/// 入参取不出时间戳（形态不对）时退回「最近更新在前」——**不猜**，也不因为
/// 算不出相似度就不给候选。
///
/// 归档行**照常返回**：归档只影响默认可见性，不影响事实查询（§2.13.4），
/// 而且伙伴很可能就是要给一条刚归档的工作线重投。
Future<List<WorkerAssignmentRow>> candidateWorklinesFor(
  WorkerAssignmentStore store,
  String personaKey,
  String wanted, {
  int limit = kAssignmentNotFoundCandidateLimit,
}) async {
  if (limit <= 0) return const <WorkerAssignmentRow>[];
  final List<WorkerAssignmentRow> rows = await store.listForPersona(
    personaKey,
    includeArchived: true,
  );
  final int? want = worklineStampOf(wanted);
  if (want == null) return rows.take(limit).toList(growable: false);
  final List<({WorkerAssignmentRow row, int delta})> scored =
      <({WorkerAssignmentRow row, int delta})>[];
  for (final WorkerAssignmentRow r in rows) {
    final int? stamp = worklineStampOf(r.id);
    if (stamp == null) continue;
    scored.add((row: r, delta: (stamp - want).abs()));
  }
  if (scored.isEmpty) return rows.take(limit).toList(growable: false);
  // 距离升序；同距离按 id 倒序（确定性，且同批建账时更近的那条在前）。
  scored.sort((({WorkerAssignmentRow row, int delta}) a, ({WorkerAssignmentRow row, int delta}) b) {
    final int byDelta = a.delta.compareTo(b.delta);
    if (byDelta != 0) return byDelta;
    return b.row.id.compareTo(a.row.id);
  });
  return <WorkerAssignmentRow>[
    for (final ({WorkerAssignmentRow row, int delta}) s
        in scored.take(limit))
      s.row,
  ];
}

/// 构造 `assignment-not-found` 回执。
///
/// [personaKey] 限定的候选**不跨人格**：工作线按 `persona_key` 隔离，跨人格给候选
/// 等于泄露其他人格的工作线存在性（红线）。查不到就是查不到，不提示「属于另一个人格」。
Future<Map<String, Object?>> buildAssignmentNotFoundRecord({
  required WorkerAssignmentStore store,
  required String personaKey,
  required String wanted,
  required String requestId,
}) async {
  List<WorkerAssignmentRow> candidates;
  try {
    candidates = await candidateWorklinesFor(store, personaKey, wanted);
  } on Object {
    // 取候选失败不该把「编号没命中」升级成另一个失败：照样拒绝，只是不给候选。
    candidates = const <WorkerAssignmentRow>[];
  }
  return <String, Object?>{
    'outcome': 'assignment-not-found',
    'retryable': false,
    'wanted': wanted,
    'requestId': requestId,
    'hint':
        '你给的是工作线编号（wa- 开头），伙伴账本里没有这一行。'
        '工作线编号写错时不会自动改成会话编号投递；'
        '请从 candidates 里挑正确的 assignmentId 重投，'
        '或用 list_assignments 查当前工作线。',
    'candidates': <Map<String, Object?>>[
      for (final WorkerAssignmentRow c in candidates)
        <String, Object?>{
          'assignmentId': c.id,
          'sessionId': c.sessionId,
          'title': c.title,
          'activity': c.activity,
          'stopState': c.stopState,
          'updatedAt': c.updatedAt,
        },
    ],
    'message': candidates.isEmpty
        ? '账本里没有这条工作线编号，也没有可用的候选；请先用 list_assignments 查看现有工作线'
        : '账本里没有这条工作线编号；candidates 是最接近的 ${candidates.length} 条，'
              '可直接用其中的 assignmentId 重投',
  };
}
