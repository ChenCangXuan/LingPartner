/// Worker 报告契约（契约 `02` §2.6；RW-6 的纯逻辑面）。
///
/// `update_task_progress` 是 Worker 对外暴露的唯一报告工具（§2.5.1）；旧名只用于历史事件回读。必填参数仍是三个：
/// `state` / `summary` / `expects_reply`；v1.2 起另有三个**可选扩展**
/// （`plan` / `next` / `blocker`）与一个**事件侧时间戳** `reported_at`。
/// 旧三参 100% 兼容：缺省时不产出任何扩展键，toJson 仍是三键。不引入 `causation` /
/// `correlation` / `artifact references`——DeepSeekBot 的 ADR 宣称有这三个字段，
/// **源码里没有**（`DB/runtime/dsh-bot-agent-adapter.ts`）。因果关系用
/// `assignment_session_id` + turn 号重建，产物用文件路径写在 `summary` 里。
///
/// 本文件只做三件事：参数校验、五态语义、超长报告的**截断**。**不碰数据库、
/// 不碰文件系统**：报告走会话事件流（`02` §2.5.5），壳侧不为报告落盘
/// （`07` §7.10.4），所以「超长正文另存一份、库里只留引用」那条路已随 spool
/// 一起退役——超过 inline 上限的摘要**就地截断**并留一个 `[truncated: N bytes]`
/// 标记，全文只存在于宿主的事件流里。
///
/// 「三写同事务」（RW-6）依赖 `assignments` 表的字段定义；把纯逻辑与落库分开，
/// 是为了让表的变更不阻塞语义。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'models/workpad_proof_models.dart';

/// v1.3 对外暴露的报告工具名（02 §2.5.1）。
const String kProgressReportToolName = 'update_task_progress';

/// v1.3 报告工具名兼容集合（02 §2.5.1）。
///
/// 新会话只应产出新名；旧名只用于历史事件与既有工作线回读。
const Set<String> kProgressReportToolNames = <String>{
  kProgressReportToolName,
  legacyReportToOrchestratorToolName,
};

/// 旧报告工具名：**纯字符串常量**，只作历史回读比对。
///
/// 严禁拿它构造 ToolSpec / LocalTool，否则会把旧名重新暴露给模型。
const String legacyReportToOrchestratorToolName = 'report_to_orchestrator';

/// 报告摘要的规范哈希（契约 `02` §2.12.1；比对键 = 状态 + 换行 + 规范化摘要）。
///
/// **口径（W3 钉死）**：`state` 原样参与（闭集，写侧保证无空白），`summary`
/// 先去首尾空白、再把连续空白折成单个空格——模型同一句话换个换行或缩进
/// 不该被当成一句「新说过的话」。取 sha256 十六进制的**前 16 位**：台账列只用来
/// 比对，16 位十六进制的碰撞概率对「一个伙伴 24 小时内的报告」绰绰有余，
/// 而把 64 位整串写进唯一索引只是白占索引体积。
String reportSummaryHash(String state, String summary) {
  final String normalized = summary.trim().replaceAll(RegExp(r'\s+'), ' ');
  final String digest = sha256
      .convert(utf8.encode('$state\n$normalized'))
      .toString();
  return digest.substring(0, 16);
}

/// 后台唤醒轮的单口径处理提示（装入 `<partner_senses>` 感知框，不进 `messages[0]`）。
const String kWorkerReportHandlingAppendix =
    '此刻是后台刚递来进展轻拍你，他并没有开口说话；普通中间进度直接回 `[[SILENT]]`；完成、失败或卡住需要拍板时，用平时口吻一两句话把核心结论说清，绝不照抄原文或漏掉结论。';

/// 报告状态。**闭集五态**（§2.6.1）。
enum ReportState {
  /// 阶段性产出，任务还在跑。默认不唤醒 Router。
  progress('progress', wakesRouter: false),

  /// 任务完成，交付物已就位。必唤醒。
  completed('completed', wakesRouter: true),

  /// 缺条件、缺信息，需要 Router 决策才能继续。必唤醒。
  blocked('blocked', wakesRouter: true),

  /// 需要**人类**决定（不是 Router 能定的）。必唤醒。
  waitingHuman('waiting-human', wakesRouter: true),

  /// 任务失败，带原因。必唤醒。
  failed('failed', wakesRouter: true);

  const ReportState(this.wire, {required this.wakesRouter});

  final String wire;

  /// 是否必唤醒 Router（§2.6.2）。
  ///
  /// `progress` 的唤醒条件是**另一条规则**（`expects_reply=true`），不是这个字段——
  /// 所以这里给 false，由 [WorkerReport.wakesRouter] 把它和 expectsReply 合起来判。
  final bool wakesRouter;

  /// 是否**终结任务**（`completed` / `failed`）。
  ///
  /// **不是「四态之一」**——这是 2026-11-02 的实现层澄清（契约 `02` §2.6.2 已同步）：
  /// `blocked` / `waiting-human` 是**本轮暂停**，Router 回话后 Worker 会继续跑，
  /// 最后正常落 `completed`。把 `blocked` 当成不可再改的终结状态，会让
  /// 「Worker 卡住 → Router 解锁 → Worker 做完」这条最常见的链路走不通。
  bool get isTerminal =>
      this == ReportState.completed || this == ReportState.failed;

  /// 是否**暂停本轮**（`blocked` / `waiting-human`）。
  ///
  /// 这两个状态会唤醒 Router，但**不终结任务**：Worker 可能被解锁后继续。
  bool get isPaused =>
      this == ReportState.blocked || this == ReportState.waitingHuman;

  static ReportState? tryParse(Object? value) {
    if (value is! String) return null;
    for (final ReportState state in values) {
      if (state.wire == value) return state;
    }
    return null;
  }
}

/// 报告里的一条计划项（v1.2 扩展，§2.5.2）。
///
/// plan 是**可选**的：Worker 愿意就报，不报不影响任何旧链路。契约里它是
/// 「进度拐点」的判据之一（首次给出、结构变化），所以这里必须是可以逐字段比较的
/// 值对象，而不是一段拼好的字符串。
class ReportPlanItem {
  const ReportPlanItem({this.id, required this.text, required this.status});

  /// 闭集四值。
  static const List<String> statuses = <String>[
    'pending',
    'active',
    'done',
    'blocked',
  ];

  /// 兼容别名：宿主侧 v1.1-W5 的老 schema 用 in_progress，解析时归一化成 active。
  /// 只在入口归一化，出参一律是闭集值。
  static const String activeAlias = 'in_progress';

  /// 计划项最多几条。
  static const int maxItems = 50;

  /// 项的自定义标识，可空。由 Worker 自定，壳侧只要求「给了就是字符串」。
  final String? id;

  /// 项的正文，非空。
  final String text;

  /// 闭集状态（[statuses] 之一）。
  final String status;

  bool get isDone => status == 'done';

  /// 解析一条计划项；非法返回 null，由调用方统一转 bad_plan。
  static ReportPlanItem? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? rawText = raw['text'];
    if (rawText is! String || rawText.trim().isEmpty) return null;
    final Object? rawStatus = raw['status'];
    if (rawStatus is! String) return null;
    final String status = rawStatus == activeAlias ? 'active' : rawStatus;
    if (!statuses.contains(status)) return null;
    final Object? rawId = raw['id'];
    String? id;
    if (rawId != null) {
      if (rawId is! String) return null;
      final String trimmed = rawId.trim();
      id = trimmed.isEmpty ? null : trimmed;
    }
    return ReportPlanItem(id: id, text: rawText, status: status);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    if (id != null) 'id': id,
    'text': text,
    'status': status,
  };
}

/// 一次报告（§2.6.1 的三个必填参数 + v1.2 扩展 + host_kit 2.3.0 活目标板与交付凭证字段）。
class WorkerReport {
  const WorkerReport({
    required this.state,
    required this.summary,
    this.expectsReply = false,
    this.turnNumber,
    this.plan,
    this.next,
    this.blocker,
    this.reportedAt,
    this.objective,
    this.constraints,
    this.decisions,
    this.proof,
    this.needsReview,
  });

  final ReportState state;

  /// **唯一的内容通道**（§2.6.1）。结果、阻塞点或要问的问题。
  final String summary;

  /// 「Router 不回答我就继续不了了，报完我结束本 turn，等你回话」。
  final bool expectsReply;

  /// Worker 侧的 turn 号（用于重建因果关系，不来自参数）。
  final int? turnNumber;

  /// 计划项列表（v1.2 扩展）。null 与空列表是两件事：null 表示本轮没报计划，
  /// 空列表表示「本轮明确没有计划项」。
  final List<ReportPlanItem>? plan;

  /// 下一步要做什么（v1.2 扩展，可空）。
  final String? next;

  /// 卡在哪（v1.2 扩展，可空）。由空变非空是一个进度拐点。
  final String? blocker;

  /// 报告的事件原始时间（v1.2 扩展）。
  ///
  /// 模型自报的 reported_at 只做容错解析；落库与排序一律用事件流的 time，
  /// 见 report_ingest.dart::ReportIngest._ingestEvent。
  final DateTime? reportedAt;

  /// 活目标板北极星目标（可空；显式空串表示清空，null 表示本轮未传、沿用旧值）。
  final String? objective;

  /// 活目标板硬约束列表（可空；显式空数组表示清空，null 表示本轮未传、沿用旧值）。
  final List<String>? constraints;

  /// 活目标板已定决策列表（可空；显式空数组表示清空，null 表示本轮未传、沿用旧值）。
  final List<String>? decisions;

  /// 交付成果凭证（host_kit 2.3.0；null 表示未传、沿用旧值，显式空数组表示清空，非空则按 `(kind, value)` 幂等合并）。
  final List<ProofItem>? proof;

  /// 是否需要人工确认验收（host_kit 2.3.0；可空）。
  final bool? needsReview;

  /// 本条报告是否携带任意活目标板更新字段。
  bool get hasWorkpadUpdate =>
      objective != null || constraints != null || decisions != null;

  /// 将本条报告携带的活目标板字段按「缺省沿用、显式覆写」规则合并到 [previous]。
  WorkpadSnapshot applyWorkpadTo(WorkpadSnapshot previous) {
    if (!hasWorkpadUpdate) return previous;
    return WorkpadSnapshot(
      objective: objective != null ? objective!.trim() : previous.objective,
      constraints: constraints != null
          ? List<String>.unmodifiable(constraints!)
          : previous.constraints,
      decisions: decisions != null
          ? List<String>.unmodifiable(decisions!)
          : previous.decisions,
    );
  }

  /// 是否带了非空计划。
  bool get hasPlan => plan != null && plan!.isNotEmpty;

  /// 计划项总数。
  int get totalCount => plan?.length ?? 0;

  /// 已完成项数。
  int get doneCount => plan?.where((ReportPlanItem i) => i.isDone).length ?? 0;

  /// 复制一份并替换部分字段。
  ///
  /// 存在的唯一理由是超长摘要的截断重建：那里必须搬走 plan / next / blocker /
  /// reportedAt / workpad / proof / needsReview，手写构造会把新字段静默丢成 null。
  WorkerReport copyWith({
    String? summary,
    DateTime? reportedAt,
    String? objective,
    List<String>? constraints,
    List<String>? decisions,
    List<ProofItem>? proof,
    bool? needsReview,
  }) => WorkerReport(
    state: state,
    summary: summary ?? this.summary,
    expectsReply: expectsReply,
    turnNumber: turnNumber,
    plan: plan,
    next: next,
    blocker: blocker,
    reportedAt: reportedAt ?? this.reportedAt,
    objective: objective ?? this.objective,
    constraints: constraints ?? this.constraints,
    decisions: decisions ?? this.decisions,
    proof: proof ?? this.proof,
    needsReview: needsReview ?? this.needsReview,
  );

  /// 是否立刻叫醒 Router（§2.6.2 + §2.6.4 步 4）。
  ///
  /// 终态必唤醒；`progress` 只在 `expects_reply=true` 时唤醒。
  bool get wakesRouter => state.wakesRouter || expectsReply;

  /// 是否产生 open ask（§2.6.5）。
  bool get createsOpenAsk => expectsReply;

  /// 清掉旧 ask 的唯一条件：**终结任务的报告**（`completed` / `failed`）。
  ///
  /// `blocked` / `waiting-human` **不清**——它们本身就是在问问题，清掉自己的
  /// ask 等于「刚问完就忘」。
  bool get clearsOpenAsk => state.isTerminal;

  /// 三个必填键的旧形状。**逐字不变**，新字段一律走 [toWire]。
  Map<String, Object?> toJson() => <String, Object?>{
    'state': state.wire,
    'summary': summary,
    if (expectsReply) 'expects_reply': true,
  };

  /// 对外线格式：旧三键在前，扩展键**只在有值时**出现。
  ///
  /// 时间戳出 UTC ISO8601，本地时间只出现在给人看的文案里。
  Map<String, Object?> toWire() => <String, Object?>{
    ...toJson(),
    if (plan != null)
      'plan': <Map<String, Object?>>[
        for (final ReportPlanItem item in plan!) item.toJson(),
      ],
    if (next != null) 'next': next,
    if (blocker != null) 'blocker': blocker,
    if (objective != null) 'objective': objective,
    if (constraints != null) 'constraints': constraints,
    if (decisions != null) 'decisions': decisions,
    if (proof != null)
      'proof': <Map<String, Object?>>[
        for (final ProofItem item in proof!) item.toJson(),
      ],
    if (needsReview != null) 'needsReview': needsReview,
    if (reportedAt != null) 'reported_at': reportedAt!.toUtc().toIso8601String(),
  };
}

/// 参数校验结果。
class ReportValidation {
  const ReportValidation.ok()
    : ok = true,
      error = null,
      report = null;

  const ReportValidation.fail(String this.error)
    : ok = false,
      report = null;

  const ReportValidation.parsed(WorkerReport this.report)
    : ok = true,
      error = null;

  final bool ok;

  /// 稳定错误码（`missing_state` / `unknown_state` / `missing_summary` /
  /// `summary_too_large` / `bad_expects_reply` / `bad_plan` / `bad_next` /
  /// `bad_blocker` / `bad_objective` / `bad_constraints` / `bad_decisions` /
  /// `bad_proof` / `bad_needs_review`）。
  final String? error;

  final WorkerReport? report;
}

/// 超长报告的处理阈值（§2.6.3 的 inline / 硬上限两档）。
abstract final class ReportLimits {
  /// inline 上限：4096 字节。以下原样进 Router 输入。
  ///
  /// 由 2048 抬到 4096 的理由：700 汉字约 2100 字节，富摘要上限提到 700 字符后
  /// 2048 会把大量本可完整容纳的报告截掉；4096 约容 1365 汉字，实测正文中位 173、
  /// p90 356 字符，绝大多数一次到位。契约 `02` §2.5.4 的三档表与本值同批更新。
  static const int inlineBytes = 4096;

  /// 截断后保留的字节数（`02` §2.5.5 的「壳侧不落盘」）。
  ///
  /// 与 [inlineBytes] 同值：两值若不等，就会出现「刚好超过 inline 上限的报告
  /// 被截到比上限还短」这种自相矛盾的档位。
  static const int truncatedBytes = 4096;

  /// 硬上限：1 MiB。以上由**插件侧**拒绝（`assets/host_kit/lib/report_tool.mjs::execute`），
  /// 壳侧不重复判定——同一条规则写两遍就会有两份阈值。
  static const int hardBytes = 1024 * 1024;
}

/// 报告参数的解析与校验。**纯函数**。
abstract final class WorkerReportCodec {
  static const int _objectiveMaxChars = 500;
  static const int _boardListMaxItems = 15;
  static const int _boardItemMaxChars = 150;
  static const int _proofLabelMaxChars = 120;
  static const int _proofValueMaxChars = 300;
  static const int _proofPathMaxChars = 500;

  /// 解析工具参数（`update_task_progress` 的 arguments，旧名仅历史兼容）。
  ///
  /// 参数非法时返回稳定错误码而不是抛：模型看到的错误要能自己纠正，
  /// 抛异常会打断整个 Worker turn（与 `tool_api.dart` 的同一条纪律）。
  static ReportValidation parse(Map<String, Object?> arguments) {
    final Object? rawState = arguments['state'];
    if (rawState == null) {
      return const ReportValidation.fail('missing_state');
    }
    final ReportState? state = ReportState.tryParse(rawState);
    if (state == null) {
      return const ReportValidation.fail('unknown_state');
    }
    final Object? rawSummary = arguments['summary'];
    if (rawSummary is! String || rawSummary.isEmpty) {
      return const ReportValidation.fail('missing_summary');
    }
    final Object? rawExpects = arguments['expects_reply'];
    if (rawExpects != null && rawExpects is! bool) {
      return const ReportValidation.fail('bad_expects_reply');
    }
    if (utf8.encode(rawSummary).length > ReportLimits.hardBytes) {
      // 硬上限以上直接拒绝，不落盘（§2.6.3）。
      return const ReportValidation.fail('summary_too_large');
    }
    // v1.2 的三个可选扩展。缺省与 null 都合法，一旦给了就按闭集强校验：
    // 放过一条带坏 plan 的报告等于让拐点判定拿脏数据开工。
    final Object? rawPlan = arguments['plan'];
    List<ReportPlanItem>? plan;
    if (rawPlan != null) {
      if (rawPlan is! List || rawPlan.length > ReportPlanItem.maxItems) {
        return const ReportValidation.fail('bad_plan');
      }
      plan = <ReportPlanItem>[];
      for (final Object? rawItem in rawPlan) {
        final ReportPlanItem? item = ReportPlanItem.tryParse(rawItem);
        if (item == null) return const ReportValidation.fail('bad_plan');
        plan.add(item);
      }
    }
    final Object? rawNext = arguments['next'];
    if (rawNext != null && (rawNext is! String || rawNext.trim().isEmpty)) {
      return const ReportValidation.fail('bad_next');
    }
    final Object? rawBlocker = arguments['blocker'];
    if (rawBlocker != null && (rawBlocker is! String || rawBlocker.trim().isEmpty)) {
      return const ReportValidation.fail('bad_blocker');
    }
    // host_kit 2.2.0 活目标板三字段（缺省沿用，显式 '' / [] 表示清空）。
    final Object? rawObjective = arguments['objective'];
    String? objective;
    if (rawObjective != null) {
      if (rawObjective is! String || rawObjective.runes.length > _objectiveMaxChars) {
        return const ReportValidation.fail('bad_objective');
      }
      objective = rawObjective.trim();
    }
    final List<String>? constraints = _parseBoardList(arguments['constraints']);
    if (arguments['constraints'] != null && constraints == null) {
      return const ReportValidation.fail('bad_constraints');
    }
    final List<String>? decisions = _parseBoardList(arguments['decisions']);
    if (arguments['decisions'] != null && decisions == null) {
      return const ReportValidation.fail('bad_decisions');
    }
    // host_kit 2.3.0 交付凭证与验收标记。
    final Object? rawProof = arguments['proof'];
    List<ProofItem>? proof;
    if (rawProof != null) {
      proof = _parseProofList(rawProof);
      if (proof == null) {
        return const ReportValidation.fail('bad_proof');
      }
    }
    final Object? rawNeedsReview = arguments.containsKey('needsReview')
        ? arguments['needsReview']
        : arguments['needs_review'];
    if (rawNeedsReview != null && rawNeedsReview is! bool) {
      return const ReportValidation.fail('bad_needs_review');
    }
    // reported_at 容错：解析不出来就置 null，**不拒报告**——时间戳缺失
    // 不是内容错误，而且真正落库用的还是事件流的 time。
    final Object? rawReportedAt = arguments['reported_at'];
    DateTime? reportedAt;
    if (rawReportedAt is String) {
      reportedAt = DateTime.tryParse(rawReportedAt);
    } else if (rawReportedAt is int) {
      reportedAt = DateTime.fromMillisecondsSinceEpoch(rawReportedAt, isUtc: true);
    }
    return ReportValidation.parsed(
      WorkerReport(
        state: state,
        summary: rawSummary,
        expectsReply: rawExpects as bool? ?? false,
        plan: plan,
        next: rawNext as String?,
        blocker: rawBlocker as String?,
        reportedAt: reportedAt,
        objective: objective,
        constraints: constraints,
        decisions: decisions,
        proof: proof,
        needsReview: rawNeedsReview as bool?,
      ),
    );
  }

  static List<String>? _parseBoardList(Object? raw) {
    if (raw == null) return null;
    if (raw is! List || raw.length > _boardListMaxItems) return null;
    final List<String> out = <String>[];
    for (final Object? entry in raw) {
      if (entry is! String) return null;
      final String trimmed = entry.trim();
      if (trimmed.isEmpty || entry.runes.length > _boardItemMaxChars) {
        return null;
      }
      out.add(trimmed);
    }
    return List<String>.unmodifiable(out);
  }

  static List<ProofItem>? _parseProofList(Object? raw) {
    if (raw is! List || raw.length > kMaxProofItems) return null;
    final List<ProofItem> out = <ProofItem>[];
    for (final Object? entry in raw) {
      if (entry is! Map) return null;
      final ProofKind? kind = ProofKind.tryParse(entry['kind']);
      if (kind == null) return null;
      final Object? rawLabel = entry['label'];
      final Object? rawValue = entry['value'];
      if (rawLabel is! String || rawValue is! String) return null;
      final String label = rawLabel.trim();
      final String value = rawValue.trim();
      if (label.isEmpty ||
          value.isEmpty ||
          rawLabel.runes.length > _proofLabelMaxChars ||
          rawValue.runes.length > _proofValueMaxChars) {
        return null;
      }
      final Object? rawPath = entry['pathOrUrl'] ?? entry['path_or_url'];
      String? pathOrUrl;
      if (rawPath != null) {
        if (rawPath is! String) return null;
        final String trimmed = rawPath.trim();
        if (trimmed.isEmpty || rawPath.runes.length > _proofPathMaxChars) {
          return null;
        }
        pathOrUrl = trimmed;
      }
      out.add(
        ProofItem(
          kind: kind,
          label: label,
          value: value,
          pathOrUrl: pathOrUrl,
        ),
      );
    }
    return out.isEmpty
        ? const <ProofItem>[]
        : ProofItem.mergeProofItems(const <ProofItem>[], out);
  }

  /// 摘要是否需要截断（超过 inline 上限，§2.6.3）。
  ///
  /// 名字沿用历史上的 `needsSpill`，但语义已变：**不再落盘**，只是「该截断」。
  static bool needsSpill(String summary) =>
      utf8.encode(summary).length > ReportLimits.inlineBytes;

  /// 把超长摘要截到 [ReportLimits.truncatedBytes] 字节，并追加截断标记。
  ///
  /// **头 2/3 + 尾 1/3（按字节切）**，不是「只保留前缀」。方向改过的理由是实测：
  /// 11 份含待拍板的长汇报里 9 份的待拍板句落在第 200 字符之后、多数在结尾——
  /// 只截头会把「实际发布待你发话」这类结论整句丢掉，而尾 1/3 恰好救得回来。
  /// 比例沿用 `02` §2.12.1 既有的头 2/3 + 尾 1/3，不新造。
  ///
  /// 切点一律落在 UTF-8 字符边界上（续字节 `10xxxxxx`），不会切出半个汉字——
  /// 按字节硬切会让库里存进替换字符，而那是**不可逆的内容损坏**。
  /// 标记里的 N 是**原始**字节数，让读的人知道丢了多少。
  ///
  /// **两个切点的回退方向相反，且都只会让成品变短**：头段切点向前回退
  /// （头只会少留几字节），尾段切点向后推进（尾只会少留几字节）。尾段若也
  /// 向前回退，尾巴就比预算长出 k 字节，整条成品会顶穿上限——5000 份中英
  /// emoji 混合样本里实测有 1753 份超限（最大 4099 字节）。因此本方法保证
  /// 「头 + 标记 + 尾」的字节数恒不超过 [ReportLimits.truncatedBytes]。
  static String truncate(String summary) {
    final List<int> bytes = utf8.encode(summary);
    if (bytes.length <= ReportLimits.truncatedBytes) return summary;
    final String marker = '\n[truncated: ${bytes.length} bytes]';
    // 标记也要占字节：不预留就会稳定超出 `truncatedBytes`。
    final int markerBytes = utf8.encode(marker).length;
    final int budget = ReportLimits.truncatedBytes - markerBytes;
    if (budget < 8) {
      // 额度连标记都放不下：只留头段，宁可少留也不让成品超上限。
      final int headOnly = _utf8BoundaryBefore(
        bytes,
        ReportLimits.truncatedBytes,
      );
      return utf8.decode(bytes.sublist(0, headOnly));
    }
    final int headBudget = (budget * 2) ~/ 3;
    final int tailBudget = budget - headBudget;
    final int headEnd = _utf8BoundaryBefore(bytes, headBudget);
    final int tailStart = _utf8BoundaryAfter(bytes, bytes.length - tailBudget);
    final String head = utf8.decode(bytes.sublist(0, headEnd));
    final String tail = tailStart >= headEnd
        ? utf8.decode(bytes.sublist(tailStart))
        : '';
    return '$head$marker$tail';
  }

  /// 头段切点：把字节下标**向前**挪到最近的 UTF-8 字符边界。
  ///
  /// 结果不超过 `index`：宁可少留一个字符，也不让成品超上限。
  static int _utf8BoundaryBefore(List<int> bytes, int index) {
    int at = index < 0 ? 0 : (index > bytes.length ? bytes.length : index);
    while (at > 0 && at < bytes.length && (bytes[at] & 0xC0) == 0x80) {
      at--;
    }
    return at;
  }

  /// 尾段切点：把字节下标**向后**挪到最近的 UTF-8 字符边界。
  ///
  /// 结果不小于 `index`，所以尾巴不超过预算：尾段少留几字节，成品才不超上限。
  static int _utf8BoundaryAfter(List<int> bytes, int index) {
    int at = index < 0 ? 0 : (index > bytes.length ? bytes.length : index);
    while (at < bytes.length && (bytes[at] & 0xC0) == 0x80) {
      at++;
    }
    return at;
  }
}

/// 报告的终态唯一性判定（§2.6.2 末段的纪律）。
///
/// 「一个 Worker 可以报多次 `progress`，但终态只报一次」——这里的「终态」按
/// 2026-11-02 的澄清只指 `completed` / `failed`（任务真正结束）。`blocked` /
/// `waiting-human` 是暂停，可以出现多次。
///
/// 这条不能只靠 Worker 自觉——它必须是一个可判定的状态检查。
abstract final class TerminalReportGuard {
  /// 返回 null 表示允许；否则是稳定拒绝码。
  ///
  /// [alreadyTerminal] 是该 Worker 是否已经报过终态。
  static String? check(WorkerReport report, {required bool alreadyTerminal}) {
    if (report.state.isTerminal && alreadyTerminal) {
      return 'terminal_already_reported:${report.state.wire}';
    }
    return null;
  }
}
