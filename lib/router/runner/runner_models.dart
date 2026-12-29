/// 伙伴对话运行器的对外值对象与事件号水位模型。
///
/// 由 `lib/router/conversation_runner.dart` 统一重新导出，保持既有调用方与测试零改动。
library;

import '../../core/partner/present_result.dart' show SavedNoteRef;
import '../../ui/partner/partner_context_anchor.dart';
import '../event_batch.dart';
import '../input_ref.dart';
import '../model_client.dart';
import '../partner_host_turn_arbiter.dart' show TurnPriority;
import '../session_entry_json.dart' show PersistedChatAttachment;
import '../session_window.dart';

/// 由实际准入事实识别的回复来源；不要从正文猜测。
enum PartnerReplyOrigin {
  ordinary,
  workReport,
  approvalRequest;

  static PartnerReplyOrigin fromAdmitted(
    List<AttentionItem> admitted, {
    required bool hasUserInput,
    required bool createdWorkline,
  }) {
    if (hasUserInput) return PartnerReplyOrigin.ordinary;
    // 真正待办的主机请求使用 ask-<eventId>；answered- 前缀是已答回执。
    if (admitted.any((AttentionItem item) =>
        item.kind == AttentionKind.approvalRequest &&
        item.id.startsWith('ask-') &&
        item.id.length > 'ask-'.length)) {
      return PartnerReplyOrigin.approvalRequest;
    }
    // Watchdog/断连也可用 Worker 枚举叫醒伙伴，但没有真正的报告来源字段。
    if (!createdWorkline &&
        admitted.isNotEmpty &&
        admitted.every((AttentionItem item) =>
            (item.kind == AttentionKind.workerReportTerminal ||
                item.kind == AttentionKind.workerReportProgress) &&
            (item.sourceSessionId?.trim().isNotEmpty ?? false) &&
            (item.reportState?.trim().isNotEmpty ?? false) &&
            item.reportSummary != null)) {
      return PartnerReplyOrigin.workReport;
    }
    return PartnerReplyOrigin.ordinary;
  }
}

/// 一轮对话的可观察结果（供 UI 与日志用，不暴露模型原文）。
class PartnerReply {
  const PartnerReply({
    required this.text,
    required this.ok,
    required this.errorCode,
    required this.modelCalls,
    required this.toolCalls,
    this.assignmentIds = const <String>[],
    this.proposalIds = const <String>[],
    this.savedNotes = const <SavedNoteRef>[],
    this.reminderOccurrenceIds = const <String>[],
    this.isReminderOnly = false,
    this.origin = PartnerReplyOrigin.ordinary,
    this.writeBackFailed = false,
    this.writeBackStatusCode,
    this.foldWriteBackFailed = false,
    this.silent = false,
    this.cancelled = false,
    this.superseded = false,
    this.absorbed = false,
    this.hiddenReply = false,
    this.finalText = '',
    this.userSeq,
    this.replySeq,
    this.processSeqs = const <int>[],
  });

  /// 伙伴要说的话。失败时是给用户看的稳定文案，不是异常字符串。
  ///
  /// 一轮里既有过程正文又有终态结论时，这里是拼好的整段（历史正文、
  /// 轻量层回填、导出文本都读它）；只有终态那一句见 [finalText]。
  final String text;

  /// 终态结论那一句（不含本轮中途说出口的过程正文）。
  ///
  /// 为空是常态：静默轮、失败轮、以及「终态与过程重复被去重掉」的轮次。
  final String finalText;
  final bool ok;

  /// 失败时的稳定码（`not-configured` / `network` / `engine-unavailable` …）。
  /// 成功时为 null。
  final String? errorCode;

  final int modelCalls;
  final int toolCalls;

  /// 本轮 `create_assignment` 真正建成的工作线 id（按调用顺序，可空）。
  final List<String> assignmentIds;

  /// 本轮通过写链冻结的待确认提案 id（如 `task_create` 等返回 `pending_confirmation` 的工具）。
  final List<String> proposalIds;
  final List<SavedNoteRef> savedNotes;

  /// 本轮实际准入的到点提醒键（按准入顺序去重），不代表已展示给用户。
  final List<String> reminderOccurrenceIds;

  /// 只有纯提醒系统轮才可按上述键合并外部通知，不能据此删改会话正文。
  final bool isReminderOnly;

  final PartnerReplyOrigin origin;

  /// 本轮的会话条目 / 折叠产物没有真的写进 session_history。
  ///
  /// 与 [ok] 正交：模型确实回了话，[ok] 仍为 true。
  final bool writeBackFailed;

  /// 写回失败时的稳定码（成功时为 null）。
  ///
  /// 闭集：`session-history-write-failed` 与 `session-history-write-blocked`。
  final String? writeBackStatusCode;

  /// 本轮折叠产物没落库，即本次折叠未完成。
  final bool foldWriteBackFailed;

  /// 本轮被用户中止（逻辑中止）。
  final bool cancelled;

  /// 阶段一全双工抢占合入：本轮已被紧接而来的新用户输入合并重发，调用方无需再上屏。
  final bool superseded;

  /// 阶段二全双工注入：本条用户消息已被并入正在进行的回复循环中统一作答。
  final bool absorbed;

  /// 本轮是系统唤醒的静默轮：伙伴没有任何对外产出，[ok] 仍为 true，[text] 恒为空串。
  final bool silent;

  /// 本轮有正文但不上屏：照常写会话历史与防复读台账，仅隐藏本轮气泡。
  final bool hiddenReply;

  /// 本轮落库的用户消息 `seq`（实时回填气泡，确保刚发新消息立即可回复定位）。
  final int? userSeq;

  /// 本轮落库的终态回复消息 `seq`。
  final int? replySeq;

  /// 本轮落库的过程正文（intermediate）消息 `seq` 列表（按时序升序）。
  final List<int> processSeqs;

  /// 写回状态的结构化单行（日志与诊断共用这一份措辞）。
  String get writeBackLogFields {
    final String plain = writeBackFailed ? 'failed' : 'ok';
    final String code = writeBackFailed
        ? ' code=${writeBackStatusCode ?? 'unknown'}'
        : '';
    final String fold = foldWriteBackFailed ? 'failed' : 'ok';
    return 'writeBack=$plain$code foldWriteBack=$fold';
  }

  /// 只换写回相关字段，其余原样保留（可选覆盖静默/中止/抢占/吸收/隐藏位）。
  PartnerReply withWriteBack({
    required bool writeBackFailed,
    String? writeBackStatusCode,
    required bool foldWriteBackFailed,
    bool? silent,
    bool? cancelled,
    bool? superseded,
    bool? absorbed,
    bool? hiddenReply,
    int? userSeq,
    int? replySeq,
    List<int>? processSeqs,
    List<SavedNoteRef>? savedNotes,
    List<String>? reminderOccurrenceIds,
    bool? isReminderOnly,
    PartnerReplyOrigin? origin,
  }) => PartnerReply(
    text: text,
    ok: ok,
    errorCode: errorCode,
    modelCalls: modelCalls,
    toolCalls: toolCalls,
    assignmentIds: assignmentIds,
    proposalIds: proposalIds,
    savedNotes: savedNotes ?? this.savedNotes,
    reminderOccurrenceIds: reminderOccurrenceIds ?? this.reminderOccurrenceIds,
    isReminderOnly: isReminderOnly ?? this.isReminderOnly,
    origin: origin ?? this.origin,
    writeBackFailed: writeBackFailed,
    writeBackStatusCode: writeBackStatusCode,
    foldWriteBackFailed: foldWriteBackFailed,
    silent: silent ?? this.silent,
    cancelled: cancelled ?? this.cancelled,
    superseded: superseded ?? this.superseded,
    absorbed: absorbed ?? this.absorbed,
    hiddenReply: hiddenReply ?? this.hiddenReply,
    finalText: finalText,
    userSeq: userSeq ?? this.userSeq,
    replySeq: replySeq ?? this.replySeq,
    processSeqs: processSeqs ?? this.processSeqs,
  );

  /// 阶段一抢占合入后的空回执（由合并后的新一轮承接最终回答）。
  factory PartnerReply.superseded() => const PartnerReply(
    text: '',
    ok: false,
    errorCode: cancelledCode,
    modelCalls: 0,
    toolCalls: 0,
    cancelled: true,
    superseded: true,
  );

  /// 阶段二无缝注入并被当前活跃轮次承接的空回执。
  factory PartnerReply.absorbed() => const PartnerReply(
    text: '',
    ok: true,
    errorCode: null,
    modelCalls: 0,
    toolCalls: 0,
    silent: true,
    absorbed: true,
  );

  /// 本轮被用户中止（逻辑中止）。
  factory PartnerReply.cancelled() => const PartnerReply(
    text: '',
    ok: false,
    errorCode: cancelledCode,
    modelCalls: 0,
    toolCalls: 0,
    cancelled: true,
  );

  /// 被用户中止的稳定码。
  static const String cancelledCode = 'cancelled';

  static PartnerReply failure(
    String code,
    String text, {
    bool writeBackFailed = false,
    String? writeBackStatusCode,
    bool foldWriteBackFailed = false,
  }) => PartnerReply(
    text: text,
    ok: false,
    errorCode: code,
    modelCalls: 0,
    toolCalls: 0,
    writeBackFailed: writeBackFailed,
    writeBackStatusCode: writeBackStatusCode,
    foldWriteBackFailed: foldWriteBackFailed,
  );
}

/// 一次写回动作的结果。
///
/// 区分三种状态：没有写库动作、写了且成功、写了但失败。
class WriteBackReport {
  const WriteBackReport._({
    required this.attempted,
    required this.rows,
    this.statusCode,
    this.errorType,
  });

  /// 本轮没有写库动作（没接写库口，或所有行都已在库里）。
  const WriteBackReport.writeSkipped() : this._(attempted: false, rows: 0);

  /// 写库成功。
  const WriteBackReport.writeSucceeded({required int rows})
    : this._(attempted: true, rows: rows);

  /// 写库失败：`statusCode` 是稳定码，`errorType` 只放异常类型名。
  const WriteBackReport.writeFailed({
    required String statusCode,
    required int rows,
    String? errorType,
  }) : this._(
         attempted: true,
         rows: rows,
         statusCode: statusCode,
         errorType: errorType,
       );

  /// 本轮是否真的尝试过写库。
  final bool attempted;

  /// 本次载荷的行数（成功是写入行数，失败是被拒的行数）。
  final int rows;

  /// 失败时的稳定码；成功或未尝试时为 null。
  final String? statusCode;

  /// 失败时的异常类型名（不含异常文本）。
  final String? errorType;

  /// 写库失败（与「没尝试」严格区分）。
  bool get failed => statusCode != null;

  @override
  String toString() =>
      'WriteBackReport(attempted: $attempted, rows: $rows, '
      'statusCode: $statusCode, errorType: $errorType)';
}

/// 一轮对话的忙碌快照（只读、无副作用）。
///
/// [isUserTurnBusy] 只对用户主动轮为真：系统唤醒轮即便正在跑也不算忙。
class PartnerTurnBusySnapshot {
  const PartnerTurnBusySnapshot({
    required this.isUserTurnBusy,
    required this.busyStartedAt,
  });

  /// 用户主动发起的那一轮是否还在跑（不含壳侧系统轮）。
  final bool isUserTurnBusy;

  /// 忙碌从何时起算（用户按下发送的那一刻）；不忙时为 null。
  final DateTime? busyStartedAt;

  /// 空快照（不忙）。
  static const PartnerTurnBusySnapshot idle = PartnerTurnBusySnapshot(
    isUserTurnBusy: false,
    busyStartedAt: null,
  );

  @override
  String toString() =>
      'PartnerTurnBusySnapshot(busy: $isUserTurnBusy, '
      'startedAt: $busyStartedAt)';
}

/// 回合落库完成后的进程级触达通知载荷。
///
/// 由 `PartnerConversationRunner` 在本轮历史写回落库后触发，供应用级外部触达兜底
/// （后台 Hades 悬浮气泡 / 系统通知 / 应用内轻量通知胶囊）消费，不依赖界面控制器存活。
class PersistedTurnNotice {
  const PersistedTurnNotice({
    required this.personaKey,
    required this.sessionId,
    required this.reply,
    required this.displayText,
    required this.userInitiated,
    required this.assemblyEntry,
  });

  final String personaKey;
  final String sessionId;
  final PartnerReply reply;
  final String displayText;
  final bool userInitiated;
  final String assemblyEntry;
}

/// 回合落库完成后的触达分发钩子签名。
typedef TurnPersistedHook = Future<void> Function(PersistedTurnNotice notice);

/// 一轮的输入。
class PartnerUtterance {
  const PartnerUtterance({
    required this.text,
    required this.at,
    this.userInitiated = true,
    this.allowSilent = false,
    this.contentParts = const <ModelContentPart>[],
    this.persistedAttachments = const <PersistedChatAttachment>[],
    this.contextAnchor,
    this.inputRef,
    this.surfaceHint,
    this.handleExternalReachabilityExternally = false,
    this.isCorrection = false,
    this.turnPriority,
  });

  /// 由壳侧起的一轮（收件箱里有条目要消化），不是用户说的话。
  const PartnerUtterance.system({
    required this.at,
    this.allowSilent = true,
    this.surfaceHint,
    this.handleExternalReachabilityExternally = false,
    this.isCorrection = false,
    this.turnPriority = TurnPriority.background,
  }) : text = '',
       userInitiated = false,
       contentParts = const <ModelContentPart>[],
       persistedAttachments = const <PersistedChatAttachment>[],
       contextAnchor = null,
       inputRef = null;

  final String text;
  final DateTime at;
  final String? surfaceHint;

  /// 这一轮是不是用户主动说的（默认真）。壳侧起轮时为假，见 [system]。
  final bool userInitiated;

  /// 本轮许可模型真静默。
  final bool allowSilent;

  /// 调用方是否已自行承接本轮的外部表面投递（如原生轻量输入窗流式收尾），
  /// 为 true 时跳过进程级落库完成触达钩子以防重复弹窗。
  final bool handleExternalReachabilityExternally;

  /// 多模态用户输入附加内容块（图片/文档文本片段）。
  final List<ModelContentPart> contentParts;

  /// 需要随本轮用户发言持久化写入 `session_history` 元数据的附件摘要。
  final List<PersistedChatAttachment> persistedAttachments;

  /// 可选的界面事项引用锚点（`@[Quote]`），落库写入元数据并在发模前拉取实时详情注入本轮用户侧输入。
  final PartnerContextAnchor? contextAnchor;

  /// 用户提交时取得，系统唤醒不占用用户消息身份。
  final InputRef? inputRef;

  /// 调用方显式标记这是一条更正/改口/撤回/停止类发言。
  final bool isCorrection;

  /// 可选的显式受理优先级；为 null 时按发言内容与来源自动判定。
  final TurnPriority? turnPriority;
}

/// 会话事件号的只增不减水位。
///
/// 取号规则：`next = max(水位, 窗口末条 seq, 末条 digest 的 lineage) + 1`，
/// 取完后把水位推到它，保证折叠回退或库内存在坏行时绝不撞号覆盖原始行。
class SessionSeqWatermark {
  SessionSeqWatermark._(this._value);

  /// 按窗口里出现过的最大事件号与库内下界 [floor] 封顶；空窗口且无下界为 0。
  factory SessionSeqWatermark.of(SessionWindow? window, {int floor = 0}) {
    final int fromWindow =
        (window == null || window.entries.isEmpty)
            ? 0
            : _maxSeqIn(window.entries);
    return SessionSeqWatermark._(fromWindow > floor ? fromWindow : floor);
  }

  /// 当前水位：最后一次发出的事件号（从未发过为 0）。
  int _value;

  /// 当前水位（供测试与诊断读，不参与取号）。
  int get value => _value;

  /// 把水位抬到至少 [floor]（只增不减）。
  void raiseTo(int floor) {
    if (floor > _value) _value = floor;
  }

  /// 取下一个事件号，并把水位推到它。
  int next(SessionWindow window) {
    final List<SessionEntry> entries = window.entries;
    int used = _value;
    if (entries.isNotEmpty) {
      final SessionEntry last = entries.last;
      if (last.seq > used) used = last.seq;
      for (final int seq in last.lineage ?? const <int>[]) {
        if (seq > used) used = seq;
      }
    }
    final int next = used + 1;
    _value = next;
    return next;
  }

  static int _maxSeqIn(List<SessionEntry> entries) {
    int max = 0;
    for (final SessionEntry entry in entries) {
      if (entry.seq > max) max = entry.seq;
      for (final int seq in entry.lineage ?? const <int>[]) {
        if (seq > max) max = seq;
      }
    }
    return max;
  }
}
