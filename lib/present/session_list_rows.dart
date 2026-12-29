/// 会话列表的物化（契约 `08` §8.4.1）。
///
/// ## 它解决什么
///
/// 完整对话页的会话面板要显示一张表：每行一条会话，带标题、最近一句话的摘要、
/// 时间。三样东西分散在两处——标题与自建会话的时间在 `partner_sessions`，
/// 摘要与主对话的时间在 `session_history`。**把它们拼成「行」这件事必须只有
/// 一处实现**：面板是唯一消费者，但摘要截断、时间换算、排序规则一旦分头写在
/// 页面与测试里，判据就会在两处慢慢分叉，而分歧只会在设备上表现为
/// 「时间显示成 UTC 原串」这类看得见却查不出的毛病。
///
/// 所以本文件是**纯函数**：吃两个表的行，吐一个已排好序的列表。不读库、
/// 不建 Widget、不认识页面状态——库怎么查由调用方决定（面板打开时一次取齐，
/// 不给每行单独起查询，§8.4.1b）。
///
/// ## 四条判定
///
/// - **谁进列表**（§8.4.1a）：主对话 `partner-main` 与自建会话 `ses-` 进；
///   `asg-` 是 Worker 会话（§8.4.2），不进——它是执行侧身份，画进会话列表
///   等于把「执行日志」冒充成「用户能接着说话的会话」。
/// - **主对话行界面合成**：它不落库（身份由 `PartnerSessionIds.mainConversation`
///   承担），所以表里没有这一行也要造出来，且恒在最上（位置约束，不参与
///   按时间排序）。主对话的时间取它自己历史里 seq 最大的那一行——包括
///   toolCall / digest，因为那才是「这个会话最后一次有动静」的时刻。
/// - **摘要只取对话正文**（§8.4.1b）：seq 最大、kind 为 user 或 assistant、
///   正文非空的那一条。工具调用与折叠摘要、空白正文都跳过并**继续往回找**——
///   跳过就收手会给出「还没有说话」，而用户明明刚说过话。
/// - **时间一律换本地时区**：库里存的是 UTC ISO-8601 串（`persistSession`
///   用 `toUtc().toIso8601String()`），直接显示就是那串 `...Z`。这里解析后
///   换本地再排版，读不出来时给「—」而不是把原串漏出去。
///
/// ## 不做什么
///
/// - 不写库、不改会话（常规列表跳过已归档行，已归档行由
///   [buildArchivedSessionListEntries] 单独物化；报告来源标注另有其处）；
/// - 不做全文搜索与分页（§10 划在波次之外）；
/// - 不把 Worker 列表混进来（§8.4.2 是另一个面）。
library;

import 'dart:convert';

import '../data/db/databases.dart';
import '../data/db/tables.dart';
import '../router/session_entry_json.dart';
import '../router/session_registry.dart';
import '../router/session_window.dart';

/// 自建会话的 id 前缀（壳侧 `StampedId.session` 生成，§8.4.1a）。
///
/// **前缀只是过滤手段，不是身份判据**：`ses-` 也被 Router 的会话代际 id
/// 使用（`session_rotation.dart::SessionRotationPolicy.beginNew`），
/// 但那些从不落 `partner_sessions`。所以「是不是自建会话」的答案是
/// 「在表里有没有这一行」，前缀只用来决定要不要读这一行。
const String kSelfBuiltSessionPrefix = 'ses-';

/// 主对话行的固定标题（§8.4.1b）。
const String kMainSessionTitle = '主对话';

/// 标题为空串时的显示文案（§8.4.1b）。
const String kUntitledSessionTitle = '未命名会话';

/// 一条对话正文都没有时的摘要（§8.4.1b）。
const String kEmptySessionSummary = '还没有说话';

/// 没有可用时间时的占位（§8.4.1b）。
const String kUnknownSessionTime = '—';

/// 摘要的截断长度，按**字**（rune）计，不按 UTF-16 码元（§8.4.1b）。
///
/// 按码元截会把一个 emoji 劈成两半，渲染出半个替换符；按字截才与用户
/// 眼里的「40 个字」一致。
const int kSessionSummaryMaxRunes = 40;

/// 摘要超长时的省略号（单字符，不是三个点）。
const String kSessionSummaryEllipsis = '…';

/// 会话面板里的一行（**已物化**：标题、摘要、时间文案、排序键都在里面）。
///
/// 页面只负责把它画出来，不再做任何字符串加工——加工散到界面里，
/// 测试就只能靠搭 Widget 去验字符串，判据会变得又慢又脆。
class PartnerSessionListEntry {
  const PartnerSessionListEntry({
    required this.id,
    required this.title,
    required this.summary,
    required this.timeLabel,
    required this.sortAt,
    required this.isMain,
    this.archived = false,
  });

  /// 会话 id（`partner-main` 或 `ses-...`）。
  final String id;

  /// 标题（主对话固定「主对话」，空标题给「未命名会话」）。
  final String title;

  /// 最近一句对话正文的摘要（已压成一行并截断）。
  final String summary;

  /// 已排版的本地时间文案（`yyyy-MM-dd HH:mm`，读不出来时「—」）。
  final String timeLabel;

  /// 排序键：常规自建会话取 `partner_sessions.updated_at`，已归档会话取
  /// `partner_sessions.archived_at`。
  ///
  /// **主对话恒为 null**：它靠位置置顶，不参与按时间排序（§8.4.1c）。
  final DateTime? sortAt;

  /// 是否主对话行（界面合成的行，没有删除 / 归档 / 取消置顶三个动作）。
  final bool isMain;

  /// 是否已归档（常规列表恒为 false，已归档列表恒为 true，§8.4.1d）。
  final bool archived;

  @override
  String toString() =>
      'PartnerSessionListEntry(id: $id, title: $title, summary: $summary, '
      'timeLabel: $timeLabel, sortAt: $sortAt, isMain: $isMain, '
      'archived: $archived)';
}

/// 一条只读旧往来的入口。它只描述本地归档索引与历史正文，不是可切换会话。
class PartnerConversationHistoryEntry {
  const PartnerConversationHistoryEntry({
    required this.id,
    required this.title,
    required this.summary,
    required this.timeLabel,
    required this.sortAt,
    required this.archived,
  });

  final String id;
  final String title;
  final String summary;
  final String timeLabel;
  final DateTime? sortAt;
  final bool archived;
}

/// 把主聊之外的本地旧记录物化为只读往来。
///
/// 只收当前伙伴在 `partner_sessions` 中的 `ses-` 行。时间优先取最后一条
/// 对话正文的真实时间，其次取该行更新时间，最后取归档时间。主聊只通过
/// 当前伙伴的 [mainSessionId] 排除，不能把别的伙伴主聊误当旧信。
List<PartnerConversationHistoryEntry> buildConversationHistoryEntries({
  required List<PartnerSessionRow> sessions,
  required List<SessionHistoryRow> historyRows,
  required String mainSessionId,
}) {
  final Map<String, List<SessionHistoryRow>> grouped = _groupPartnerHistory(historyRows);
  final List<PartnerConversationHistoryEntry> out = <PartnerConversationHistoryEntry>[];
  for (final PartnerSessionRow row in sessions) {
    if (!row.id.startsWith(kSelfBuiltSessionPrefix)) continue;
    if (_isMainSessionId(row.id, mainSessionId)) continue;
    final List<SessionHistoryRow> history = grouped[row.id] ?? const <SessionHistoryRow>[];
    final DateTime? lastConversationAt = _lastConversationStampOf(history);
    final DateTime? updatedAt = _parseStamp(row.updatedAt);
    final DateTime? archivedAt = _parseStamp(row.archivedAt ?? '');
    final DateTime? effectiveAt = lastConversationAt ?? updatedAt ?? archivedAt;
    out.add(
      PartnerConversationHistoryEntry(
        id: row.id,
        title: row.title.trim().isEmpty ? kUntitledSessionTitle : row.title,
        summary: _summaryOf(history),
        timeLabel: _timeLabelOf(effectiveAt),
        sortAt: effectiveAt,
        archived: _isArchived(row),
      ),
    );
  }
  out.sort(_conversationHistoryByTimeDesc);
  return List<PartnerConversationHistoryEntry>.unmodifiable(out);
}

bool _isMainSessionId(String id, String mainSessionId) =>
    id == mainSessionId ||
    id == PartnerSessionIds.mainConversation ||
    id.startsWith('${PartnerSessionIds.mainConversation}-');

DateTime? _lastConversationStampOf(List<SessionHistoryRow> rows) {
  for (int i = rows.length - 1; i >= 0; i -= 1) {
    final SessionHistoryRow row = rows[i];
    final SessionEntry? entry = _decode(row);
    if (entry == null) continue;
    if (entry.kind != SessionEntryKind.user &&
        entry.kind != SessionEntryKind.assistant &&
        entry.kind != SessionEntryKind.intermediate) {
      continue;
    }
    return row.updatedAt;
  }
  return null;
}

int _conversationHistoryByTimeDesc(PartnerConversationHistoryEntry a, PartnerConversationHistoryEntry b) {
  final DateTime? left = a.sortAt;
  final DateTime? right = b.sortAt;
  if (left == null && right == null) return a.id.compareTo(b.id);
  if (left == null) return 1;
  if (right == null) return -1;
  final int byTime = right.compareTo(left);
  return byTime != 0 ? byTime : a.id.compareTo(b.id);
}

/// 把两张表的行物化成会话面板的常规列表（契约 `08` §8.4.1、§8.4.1d）。
///
/// [sessions] 是 `partner_sessions` 的全部行，[historyRows] 是这些会话的
/// `session_history` 行（调用方按 id 集合一次取齐，§8.4.1b）。**两者都可以
/// 缺行**：主对话没有 `partner_sessions` 行是常态，新会话没有历史也是常态。
///
/// 已归档行（`archivedAt` 非空）跳过，不进常规列表。返回顺序即上屏顺序：
/// 主对话行在最前，其余按 [PartnerSessionListEntry.sortAt] 倒序，
/// 没有时间的排在最后。
List<PartnerSessionListEntry> buildSessionListEntries({
  required List<PartnerSessionRow> sessions,
  required List<SessionHistoryRow> historyRows,
  String mainSessionId = PartnerSessionIds.mainConversation,
}) {
  final Map<String, List<SessionHistoryRow>> historyBySession = _groupPartnerHistory(historyRows);

  final List<PartnerSessionListEntry> selfBuilt = <PartnerSessionListEntry>[];
  for (final PartnerSessionRow row in sessions) {
    // 主对话不落库，但万一有人把它写进了表，也只由下面那条合成行走上屏：
    // 两行同 id 会让点击行为变得不可预测。
    if (row.id == mainSessionId ||
        row.id == PartnerSessionIds.mainConversation ||
        row.id.startsWith('${PartnerSessionIds.mainConversation}-')) {
      continue;
    }
    if (!row.id.startsWith(kSelfBuiltSessionPrefix)) continue;
    // 已归档的自建会话不进常规列表（§8.4.1d）。
    if (_isArchived(row)) continue;
    final DateTime? updatedAt = _parseStamp(row.updatedAt);
    selfBuilt.add(
      PartnerSessionListEntry(
        id: row.id,
        title: row.title.trim().isEmpty ? kUntitledSessionTitle : row.title,
        summary: _summaryOf(historyBySession[row.id]),
        timeLabel: _timeLabelOf(updatedAt),
        sortAt: updatedAt,
        isMain: false,
      ),
    );
  }
  selfBuilt.sort(_byTimeDesc);

  final List<SessionHistoryRow> mainHistory = historyBySession[mainSessionId] ?? const <SessionHistoryRow>[];
  final PartnerSessionListEntry mainRow = PartnerSessionListEntry(
    id: mainSessionId,
    title: kMainSessionTitle,
    summary: _summaryOf(mainHistory),
    timeLabel: _timeLabelOf(_lastStampOf(mainHistory)),
    sortAt: null,
    isMain: true,
  );
  return <PartnerSessionListEntry>[mainRow, ...selfBuilt];
}

/// 把两张表的行物化成「已归档会话」二级面板的列表（契约 `08` §8.4.1d）。
///
/// 只收 `archivedAt` 非空且 id 以 `ses-` 开头的自建会话（主对话永不归档，
/// `asg-` 是 Worker 会话）。摘要口径与 [buildSessionListEntries] 逐字相同；
/// 时间取 `archivedAt`（本地时区 `yyyy-MM-dd HH:mm`），按归档时间倒序，
/// 同时间按 id 稳定。返回项的 [PartnerSessionListEntry.archived] 恒为 `true`。
List<PartnerSessionListEntry> buildArchivedSessionListEntries({
  required List<PartnerSessionRow> sessions,
  required List<SessionHistoryRow> historyRows,
  String mainSessionId = PartnerSessionIds.mainConversation,
}) {
  final Map<String, List<SessionHistoryRow>> historyBySession = _groupPartnerHistory(historyRows);

  final List<PartnerSessionListEntry> archived = <PartnerSessionListEntry>[];
  for (final PartnerSessionRow row in sessions) {
    if (row.id == mainSessionId ||
        row.id == PartnerSessionIds.mainConversation ||
        row.id.startsWith('${PartnerSessionIds.mainConversation}-')) {
      continue;
    }
    if (!row.id.startsWith(kSelfBuiltSessionPrefix)) continue;
    if (!_isArchived(row)) continue;
    final DateTime? archivedAt = _parseStamp(row.archivedAt ?? '');
    archived.add(
      PartnerSessionListEntry(
        id: row.id,
        title: row.title.trim().isEmpty ? kUntitledSessionTitle : row.title,
        summary: _summaryOf(historyBySession[row.id]),
        timeLabel: _timeLabelOf(archivedAt),
        sortAt: archivedAt,
        isMain: false,
        archived: true,
      ),
    );
  }
  archived.sort(_byTimeDesc);
  return archived;
}

bool _isArchived(PartnerSessionRow row) => (row.archivedAt ?? '').trim().isNotEmpty;

/// 按会话分组，只留 `origin = 'partner'` 的行，并在组内按 seq 升序。
///
/// **升序**是为了让「从最新往回找」变成一次倒序遍历：降序排序再取第一条
/// 也能得到同样结果，但那样 seq 相同的坏数据会取决于排序实现是否稳定。
Map<String, List<SessionHistoryRow>> _groupPartnerHistory(List<SessionHistoryRow> historyRows) {
  final Map<String, List<SessionHistoryRow>> grouped = <String, List<SessionHistoryRow>>{};
  for (final SessionHistoryRow row in historyRows) {
    if (row.origin != SessionHistoryOrigin.partner) continue;
    (grouped[row.sessionId] ??= <SessionHistoryRow>[]).add(row);
  }
  for (final List<SessionHistoryRow> rows in grouped.values) {
    rows.sort((SessionHistoryRow a, SessionHistoryRow b) => a.seq.compareTo(b.seq));
  }
  return grouped;
}

/// 摘要：seq 最大的那条**对话正文**，压成一行并截断（§8.4.1b）。
String _summaryOf(List<SessionHistoryRow>? rows) {
  if (rows == null || rows.isEmpty) return kEmptySessionSummary;
  for (int i = rows.length - 1; i >= 0; i -= 1) {
    final SessionEntry? entry = _decode(rows[i]);
    if (entry == null) continue;
    // 只认 user / assistant：toolCall、toolResult、digest 是给模型看的历史，
    // 拼进摘要就是把执行日志当成人话摆给用户（§8.4.1b 第二条）。
    if (entry.kind != SessionEntryKind.user && entry.kind != SessionEntryKind.assistant) {
      continue;
    }
    final String text = _oneLine(entry.text);
    if (text.isEmpty) continue;
    return _truncate(text);
  }
  return kEmptySessionSummary;
}

/// 主对话的时间：**不分 kind** 取 seq 最大的那一行的 `updated_at`。
///
/// 与摘要不同，这里要的是「最后一次有动静」的时刻——只发过工具调用、
/// 只折过摘要的会话也算动过，按对话正文取会显示成更早的时间。
DateTime? _lastStampOf(List<SessionHistoryRow> rows) {
  if (rows.isEmpty) return null;
  return rows.last.updatedAt;
}

/// 解码一条历史载荷；坏形状（不是 JSON、字段不对）返回 null 而不是抛。
///
/// 一条损坏的旧行不该让整个面板打不开——与 `decodeSessionEntry` 的读侧口径
/// 一致（`session_entry_json.dart`）。
SessionEntry? _decode(SessionHistoryRow row) {
  Object? raw;
  try {
    raw = jsonDecode(row.payload);
  } on FormatException {
    return null;
  }
  return decodeSessionEntry(raw);
}

/// 压成一行：换行、制表符与连续空白都折成一个空格，再去首尾空白。
String _oneLine(String text) => text.replaceAll(RegExp(r'\s+'), ' ').trim();

/// 按字（rune）截断到 [kSessionSummaryMaxRunes]，超出加省略号。
///
/// **按字不按码元**：`String.length` 数的是 UTF-16 码元，一个 emoji 占两个，
/// 按它截会把字劈成两半，屏幕上出现半个替换符。
String _truncate(String text) {
  final List<int> runes = text.runes.toList(growable: false);
  if (runes.length <= kSessionSummaryMaxRunes) return text;
  return '${String.fromCharCodes(runes.take(kSessionSummaryMaxRunes))}'
      '$kSessionSummaryEllipsis';
}

/// 把库里存的 UTC 时间串解析成时刻；读不出来返回 null（不猜、不用本机时间顶）。
DateTime? _parseStamp(String raw) {
  final String text = raw.trim();
  if (text.isEmpty) return null;
  return DateTime.tryParse(text);
}

/// 时刻 → 本地时间文案 `yyyy-MM-dd HH:mm`；没有时刻时给「—」。
String _timeLabelOf(DateTime? at) {
  if (at == null) return kUnknownSessionTime;
  // **必须 toLocal**：库里是 UTC，直接排版就是把 `...Z` 那套时间给用户看。
  final DateTime local = at.toLocal();
  final String month = local.month.toString().padLeft(2, '0');
  final String day = local.day.toString().padLeft(2, '0');
  final String hour = local.hour.toString().padLeft(2, '0');
  final String minute = local.minute.toString().padLeft(2, '0');
  return '${local.year.toString().padLeft(4, '0')}-$month-$day $hour:$minute';
}

/// 时间倒序；没有时间的排最后，时间相同按 id 排（保证顺序稳定可测）。
int _byTimeDesc(PartnerSessionListEntry a, PartnerSessionListEntry b) {
  final DateTime? left = a.sortAt;
  final DateTime? right = b.sortAt;
  if (left == null && right == null) return a.id.compareTo(b.id);
  if (left == null) return 1;
  if (right == null) return -1;
  final int byTime = right.compareTo(left);
  if (byTime != 0) return byTime;
  return a.id.compareTo(b.id);
}
