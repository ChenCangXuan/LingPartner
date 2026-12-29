/// 批处理三层闸门（契约 `02` §2.11；RW-11）。
///
/// **一次 Router turn = 一个消费单位**（§2.11.5）：一轮之内到达的全部准入事件
/// 一起进上下文、产出一条回复；turn 成功则整批置 `handled`，失败则整批进
/// `needs-repair`。不做逐条重试——一次 turn 的副作用无法按条归因。
///
/// 三层闸门（§2.11.2，数值来自 DeepSeekBot，照抄）：
/// - 立即类条目上限 **20**（人类消息除外：人的消息不排队）；
/// - 报告/生命周期/定时类单元上限 **20**（与立即类分开计）；
/// - 单来源候选池上限 **100**（按 §2.11.1 的九种输入类型分池，不是 channel——
///   本工程没有 channel 概念）；
/// - 单轮总字符预算 **24000**（真正的约束是这个，不是条数）。
///
/// **程序层只做确定性判断**（§2.11.4）：条数、字符、已知噪音类型。本文件因此
/// 刻意**不提供**任何「重要性评分」「语义分类」入口——谁在程序层判语义，谁就
/// 违反了 C7。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'budget.dart';

/// 头 2/3 + 尾 1/3 截断（`02` §2.12.1；纯函数、字符口径、UTF-8 边界）。
String truncateHeadTail(String text, int maxChars) {
  if (maxChars <= 0) return '';
  final List<String> runes = text.runes
      .map((int point) => String.fromCharCode(point))
      .toList(growable: false);
  if (runes.length <= maxChars) return text;
  final int headChars = (maxChars * 2) ~/ 3;
  final int tailChars = maxChars - headChars;
  final int omitted = runes.length - maxChars;
  final String marker = '…（略去 $omitted 字符）';
  final StringBuffer out = StringBuffer();
  out.writeln(runes.sublist(0, headChars).join());
  out.writeln(marker);
  out.write(runes.sublist(runes.length - tailChars).join());
  return out.toString();
}

/// 九种输入类型（§2.11.1 表七种 + 2026-11-16 裁定一补的 `promiseOrSilence` +
/// v1.3-W4 补的 `reconnectDigest`）。
  ///
  /// **闭集**：没出现在表里的输入不得进队列。第八种由 2026-11-16 裁定一增补，
  /// 第九种由 v1.3-W4 断网重连裁定增补；再多一种都必须先改契约（§2.11.1 表），
  /// 不许在代码里顺手加。
enum AttentionKind {
  /// 用户消息：立即，**无上限**，优先于所有后台事件。
  userMessage('user_message', AttentionLane.immediate, limit: 0),

  /// Worker 报告（终态）：`completed`/`blocked`/`waiting-human`/`failed`。
  workerReportTerminal('worker_report_terminal', AttentionLane.immediate, limit: 20),

  /// Worker 报告（进度）：合并进一次调用。
  workerReportProgress('worker_report_progress', AttentionLane.digest, limit: 20),

  /// 观察活动段（**不是帧**：帧先进聚合层，只有变化段进 Router）。
  observationSegment('observation_segment', AttentionLane.digest, limit: 20),

  /// 提醒到点（精确闹钟触发）。
  reminderDue('reminder_due', AttentionLane.immediate, limit: 20),

  /// 审批 / 提问请求：阻塞用户，最高优先。
  approvalRequest('approval_request', AttentionLane.immediate, limit: 20),

  /// 系统健康：引擎状态、网络状态。
  systemHealth('system_health', AttentionLane.digest, limit: 20),

  /// 承诺到点 / 沉默兜底（2026-11-16 裁定一补的第八种）。
  ///
  /// 来源有两处，共用这一个类型：`SpeakPromiseLedger` 里到点未兑现的承诺
  /// （带登记时的理由），以及 `SpeakDeadlineWatch` 判出的沉默超限
  /// （有活在工作线上、却太久没开口）。
  ///
  /// `limit: 1`：一轮最多叫醒一次。叫两次只会让 Router 同一件事回两遍。
  /// `immediate`：到点就得说，不能等下一批摘要。
  promiseOrSilence('promise_or_silence', AttentionLane.immediate, limit: 1),

  /// 重连简报（v1.3-W4 补的第九种：`02` §2.12.3）。
  ///
  /// 断网恢复后由壳侧将本批报告压成一条摘要：走 `digest` 层（不当门铃），
  /// `limit: 1` 保证一轮最多一条简报；整批含终态时置 `urgent` 让起轮判据认它。
  reconnectDigest('reconnect_digest', AttentionLane.digest, limit: 1);

  const AttentionKind(this.wire, this.lane, {required this.limit});

  final String wire;
  final AttentionLane lane;

  /// 单来源单轮的条数上限（0 = 无上限，仅用户消息）。
  final int limit;

  /// 单来源候选池上限（§2.11.2 的 100，按输入类型分池）。
  static const int sourcePoolLimit = 100;
}

/// 两条投递通道（注意：这**不是** DeepSeekBot 的 channel，是批处理的立即/摘要分层）。
enum AttentionLane { immediate, digest }

/// 报告条目在回合结束时的真实结果，不等同于外部渠道已送达。
enum ReportSettlement {
  /// 回合内容已写入伙伴历史，但本条没有可确认的可见表达。
  historySaved,

  /// 回合产生了可见回复并成功写入伙伴历史。
  expressed,

  /// 模型主动静默或命中复读；本事件终止，不再反复起轮。
  suppressed,
}

/// 一条待处理输入。
class AttentionItem {
  const AttentionItem({
    required this.id,
    required this.kind,
    required this.text,
    required this.arrivedAt,
    this.reportHostId,
    this.personaKey,
    this.reportState,
    this.urgent = false,
    this.sourceSessionId,
    this.reportSummary,
    this.onSettled,
    this.requeueOnFailure = true,
    this.careDecisionId,
    this.carePlanVersion,
    this.careOccurrenceId,
  });

  final String id;
  final AttentionKind kind;

  /// 正文（进上下文时会被截断到 1000 字符并附剩余量）。
  final String text;

  final DateTime arrivedAt;

  /// 报告所属电脑。与 [personaKey]、[id] 一起构成报告的完整身份。
  final String? reportHostId;

  /// 报告归属的人格。旧调用方不传时保持为空，继续按原路径消费。
  final String? personaKey;

  /// 终态报告的状态值（`completed`/`blocked`/`waiting-human`/`failed`），其余为 null。
  final String? reportState;

  /// 「就算走的是摘要层，也算立即」的加急位（契约 `02` §2.12.1）。
  ///
  /// 它**不扩 [AttentionKind] 闭集**，也不改两层的条数上限：加急只是让
  /// [AttentionInbox.hasImmediate] 判真（起轮），条目本身仍按 kind 的层入批。
  /// 用途只有一个——进度报告被拐点判定叫醒时（换计划、blocker、完成项推进），
  /// 这条进度虽然谈不上终态，却已经是「该开口了」，不能因为它在摘要层就被
  /// 起轮判据忽略，也不能因为用户正盯着这条会话的场面被静音。
  final bool urgent;

  /// 报告来源会话的 id（只有报告类条目有）。
  ///
  /// 收件箱本身不读库，也拿不到「这条报告属于哪个会话」；而防复读要按
  /// (session_id, state, summary_hash) 三元组比对，投递侧必须把它一路带下来，
  /// 否则消费侧只能拿人话标签（「来自手机」）去猜会话。
  final String? sourceSessionId;

  /// 报告的原文摘要（只有报告类条目有，已按投递侧规则截断）。
  ///
  /// 与 text 分开：text 是拼好人话的上下文摘要（含状态词、来源、时间），
  /// 只适合喂模型；防复读的哈希必须吃原文，否则同一份报告隔一分钟再投一次、
  /// 只因时间戳变了就哈希不同，去重直接失效。
  final String? reportSummary;

  /// 回合最终保存或静默后调用的交付结算回调；仅持久待投来源会传入。
  final Future<void> Function(ReportSettlement outcome)? onSettled;

  bool get hasDeliverySettlement => onSettled != null;

  /// 回合失败或被打断时是否立即回灌同一收件箱。
  ///
  /// 报告待投沿用这一行为；承诺由自己的看门狗按退避重新领取，不能因为
  /// 模型失败或静默就在下一拍无间隔地再叫一次。
  final bool requeueOnFailure;

  /// 主动关怀候选的决定编号与计划版本（仅计划关怀条目携带，不进上下文正文）。
  final String? careDecisionId;
  final int? carePlanVersion;
  final String? careOccurrenceId;

  bool get hasCareDecision =>
      careDecisionId != null && careDecisionId!.isNotEmpty;

  Future<void> notifySettled(ReportSettlement outcome) async {
    final Future<void> Function(ReportSettlement)? callback = onSettled;
    if (callback != null) await callback(outcome);
  }

  static final RegExp _legacyWatchdogId =
      RegExp(r'^watchdog-[A-Za-z0-9_][A-Za-z0-9_.:-]*-[1-9][0-9]*$');

  /// 老巡检的窗号不是报告 ID；按类型、来源字段和原格式识别，不检查正文。
  bool get isLegacyWatchdogWindow =>
      kind == AttentionKind.workerReportProgress &&
      sourceSessionId == null &&
      reportSummary == null &&
      _legacyWatchdogId.hasMatch(id);
}

/// §2.11.2 的四个数值。**全部可注入**：测试要能把上限压到 3 而不是造 30 条。
class BatchLimits {
  const BatchLimits({
    this.immediateLimit = 20,
    this.digestLimit = 20,
    this.sourcePoolLimit = AttentionKind.sourcePoolLimit,
    this.totalCharBudget = 24000,
    this.itemCharLimit = 1000,
    this.reconnectDigestCharLimit = kReconnectDigestItemCharLimit,
  });

  /// 立即类条目上限（用户消息不计入）。
  final int immediateLimit;

  /// 报告/生命周期/定时类单元上限。
  final int digestLimit;

  /// 单来源候选池上限。
  final int sourcePoolLimit;

  /// 单轮总字符预算（真正的约束）。
  final int totalCharBudget;

  /// 单条消息截断长度（§2.11.2 末段）。
  final int itemCharLimit;

  /// 重连简报条目的单独上限（§2.12.2 给 [AttentionKind.reconnectDigest] 的豁免档）。
  ///
  /// 它作为收件箱条目仍受单条 1000 约束时会被按句切并追加哈希尾——断网回来
  /// 第一条就是被砍的摘要，正是用户投诉的那个形态。故按 kind 单独取上限。
  final int reconnectDigestCharLimit;
}

/// 重连简报条目的字符上限（§2.12.2 豁免档）。
///
/// **与 `lib/present/reconnect_digest.dart::kReconnectDigestLayer1MaxChars` 同值**：
/// 那边是第一层成品的产出上限（2800），这边是投递层的单条截断上限。两者必须
/// 相等，否则产出的简报仍会在投递时被砍——但本文件**不 import** 那一层：
/// `lib/router/` 不依赖 `lib/present/`（依赖方向是 present -> router）。
/// 改一处必须同步改另一处，`test/router/event_batch_test.dart` 有同值断言。
const int kReconnectDigestItemCharLimit = 2800;

/// 一次批处理的结果。
class BatchResult {
  const BatchResult({
    required this.admitted,
    required this.deferred,
    required this.omittedImmediate,
    required this.omittedDigest,
    required this.contextText,
    required this.mergePrompt,
    required this.usedChars,
    this.foldedCount = 0,
  });

  /// 本轮准入的条目（按到达顺序；同一 turn 的消费集）。
  final List<AttentionItem> admitted;

  /// 因条数/预算超限被延后的条目（**不丢弃**，留给后续 turn）。
  final List<AttentionItem> deferred;

  /// 立即层被延后的条数（段尾文案用）。
  final int omittedImmediate;

  /// 摘要层被延后的条数（段尾文案用）。
  final int omittedDigest;

  /// 注入文本（含合并提示与两个段尾说明）。
  final String contextText;

  /// 合并提示（条目 > 1 时非空，§2.11.6）。
  final String mergePrompt;

  final int usedChars;

  /// 被单来源候选池上限挡下的条数（「已折叠」）。
  ///
  /// 与 [omittedImmediate] / [omittedDigest] **分开**：那两项是「本层溢出、下一批
  /// 接着送」，这一项是「同一来源太密、早期保留、其余折叠」（`02` §2.12.2 第三行）。
  /// 混成一个数会让段尾把「已折叠」说成「还有 N 条在下一批」——两者对模型含义不同：
  /// 前者会再来，后者不会。
  final int foldedCount;

  bool get isEmpty => admitted.isEmpty;

  /// 本轮的消费集 ID（供准入账本一次性置 handled）。
  List<String> get admittedIds =>
      <String>[for (final AttentionItem item in admitted) item.id];
}

/// 批处理闸门。**纯函数**：不读时钟、不写任何东西。
abstract final class AttentionBatcher {
  /// §2.11.6 的合并提示原文。
  static String mergePromptFor(int count) =>
      '[Inbox] $count attention items are ready. Handle them together where '
      'useful and in parallel where independent; long-running work belongs in '
      'Assignment Sessions.';

  /// §2.11.3 的两句段尾文案。
  static String digestTail(int omitted) =>
      '$omitted further messages are not in this digest section.';

  static String contextTail(int omitted) =>
      '$omitted earlier or intervening messages remain pending for later turns.';

  /// 单来源池溢出的段尾（`02` §2.12.2 第三行「超出的标已折叠，件数如实写」）。
  ///
  /// 与上面两句分开：那两句说的是「下一批还会来」，这一句说的是「同源太密，
  /// 只留了最早的、其余折叠掉」——对模型是两种不同预期，不能合成一个数。
  static String foldedTail(int folded) =>
      '$folded messages beyond the per-source pool are folded; the earliest ones were kept.';

  /// 批处理。
  ///
  /// 顺序（不可换）：
  /// 1. 按输入类型分池，每池只保留**最早的** [BatchLimits.sourcePoolLimit] 条
  ///    ——这是「候选池」而不是「准入」，超出的进 deferred；
  /// 2. 立即层按到达顺序准入，用户消息不受 20 限制；
  /// 3. 摘要层按到达顺序准入；
  /// 4. 计算注入文本，逐条截断到 [BatchLimits.itemCharLimit]；
  /// 5. 总字符预算 24000：超了就把**最后进入的那条**退回 deferred（不做语义取舍）。
  static BatchResult build({
    required List<AttentionItem> items,
    BatchLimits limits = const BatchLimits(),
  }) {
    // 已取出、待组装的旧巡检窗口也不计入汇总、不交给模型或回队。
    final List<AttentionItem> sorted = items
        .where((AttentionItem item) => !item.isLegacyWatchdogWindow)
        .toList()
      ..sort((AttentionItem a, AttentionItem b) {
        final int byTime = a.arrivedAt.compareTo(b.arrivedAt);
        if (byTime != 0) return byTime;
        return a.id.compareTo(b.id); // 同一毫秒：id 字典序保证确定性
      });

    // ---- 第 1 步：分池截断（单来源候选池 100）----
    final Map<AttentionKind, int> poolCount = <AttentionKind, int>{};
    final List<AttentionItem> pooled = <AttentionItem>[];
    final List<AttentionItem> deferred = <AttentionItem>[];

    // 池截断的条目**不算「本层溢出」**：它们是被 §2.12.2 的候选池上限挡下的，
    // 与立即/摘要两层的条数上限不是同一回事。它们既进 deferred（不丢），
    // 也单独计数进 foldedCount，段尾另写一句「已折叠」（见 _render）。
    final Set<String> poolTruncatedIds = <String>{};
    for (final AttentionItem item in sorted) {
      final int used = poolCount[item.kind] ?? 0;
      if (used >= limits.sourcePoolLimit) {
        deferred.add(item);
        poolTruncatedIds.add(item.id);
        continue;
      }
      poolCount[item.kind] = used + 1;
      pooled.add(item);
    }

    // ---- 第 2、3 步：两层准入 ----
    int immediateCount = 0; // 用户消息不计
    int digestCount = 0;
    final Map<AttentionKind, int> kindCount = <AttentionKind, int>{};
    final List<AttentionItem> admitted = <AttentionItem>[];
    for (final AttentionItem item in pooled) {
      final int kindUsed = kindCount[item.kind] ?? 0;
      if (item.kind.limit > 0 && kindUsed >= item.kind.limit) {
        deferred.add(item);
        continue;
      }
      if (item.kind == AttentionKind.userMessage) {
        // 人的消息不排队：不计入立即类上限。
        admitted.add(item);
        kindCount[item.kind] = kindUsed + 1;
        continue;
      }
      if (item.kind.lane == AttentionLane.immediate) {
        if (immediateCount >= limits.immediateLimit) {
          deferred.add(item);
          continue;
        }
        immediateCount++;
      } else {
        if (digestCount >= limits.digestLimit) {
          deferred.add(item);
          continue;
        }
        digestCount++;
      }
      kindCount[item.kind] = kindUsed + 1;
      admitted.add(item);
    }

    // ---- 第 4、5 步：文本与总字符预算 ----
    //
    // 段尾文案的数字**必须**跟着 deferred 走（否则用户看到的「还有 N 条」是假的），
    // 但它同时受字符预算约束：预算很小时，正文放得下、段尾放不下，此时先丢摘要层
    // 段尾、再丢立即层段尾，绝不为了写一句说明而撑破预算。
    final List<AttentionItem> kept = List<AttentionItem>.of(admitted);
    // 「已折叠」件数与「下一批还有 N 条」是两个数：前者被候选池挡下，不会再以
    // 同一条回来；后者是条数/预算挡下的，下一批接着送。段尾两处都要如实写。
    final int foldedCount = poolTruncatedIds.length;
    String text = _render(
      kept,
      limits,
      immediateOverflow: _overflowOf(deferred, poolTruncatedIds, AttentionLane.immediate),
      digestOverflow: _overflowOf(deferred, poolTruncatedIds, AttentionLane.digest),
      foldedCount: foldedCount,
    );
    while (kept.isNotEmpty && text.length > limits.totalCharBudget) {
      // 从**尾部**退回：尾部通常是后台事件，人的消息优先保住。
      final AttentionItem removed = kept.removeLast();
      deferred.add(removed);
      text = _render(
        kept,
        limits,
        immediateOverflow: _overflowOf(deferred, poolTruncatedIds, AttentionLane.immediate),
        digestOverflow: _overflowOf(deferred, poolTruncatedIds, AttentionLane.digest),
        foldedCount: foldedCount,
      );
    }

    // 兜底：极端预算（比单条正文还小）下 _render 已退成空串；这里再兜一次，
    // 保证 usedChars 永不超过预算——预算这条不该靠调用方自觉。
    if (text.length > limits.totalCharBudget) text = '';

    final int omittedImmediate = deferred
        .where((AttentionItem i) => i.kind.lane == AttentionLane.immediate)
        .length;
    final int omittedDigest = deferred
        .where((AttentionItem i) => i.kind.lane == AttentionLane.digest)
        .length;

    // deferred 必须按到达顺序归还：下一轮从最早的一条开始消费。
    // 初版把「预算退回」的条目按摘下顺序追加，得到的队列是倒序——下一轮会
    // 先处理最新的事件，而丢下的是更早的。这条在测试里被测出来了。
    deferred.sort(_byArrival);

    return BatchResult(
      admitted: kept,
      deferred: deferred,
      omittedImmediate: omittedImmediate,
      omittedDigest: omittedDigest,
      contextText: text,
      mergePrompt: kept.length > 1 ? mergePromptFor(kept.length) : '',
      usedChars: text.length,
      foldedCount: foldedCount,
    );
  }

  /// 本层溢出条数：同层的 deferred 条目，**排除**候选池截断（见 [poolTruncatedIds]）。
  static int _overflowOf(
    List<AttentionItem> deferred,
    Set<String> poolTruncatedIds,
    AttentionLane lane,
  ) => deferred
      .where(
        (AttentionItem i) => i.kind.lane == lane && !poolTruncatedIds.contains(i.id),
      )
      .length;

  static String _render(
    List<AttentionItem> items,
    BatchLimits limits, {
    required int immediateOverflow,
    required int digestOverflow,
    required int foldedCount,
  }) {
    // 一条都没有就什么都不写：否则段尾会单独成文，把 usedChars 顶到预算之外。
    if (items.isEmpty) return '';

    final StringBuffer out = StringBuffer();
    final List<AttentionItem> immediate = items
        .where((AttentionItem i) => i.kind.lane == AttentionLane.immediate)
        .toList(growable: false);
    final List<AttentionItem> digest = items
        .where((AttentionItem i) => i.kind.lane == AttentionLane.digest)
        .toList(growable: false);

    if (immediate.isNotEmpty) {
      out.writeln('## 立即');
      for (final AttentionItem item in immediate) {
        out.writeln('- ${_line(item, charLimitFor(item, limits))}');
      }
    }
    if (digest.isNotEmpty) {
      if (out.isNotEmpty) out.writeln();
      out.writeln('## 摘要');
      for (final AttentionItem item in digest) {
        out.writeln('- ${_line(item, charLimitFor(item, limits))}');
      }
    }
    String text = out.toString().trimRight();

    // 段尾：立即层的「还有 N 条在下一批」更重要，先加；摘要层的其次。
    // 加不下就跳过——宁可不写这句，也不让注入文本超过预算。
    final List<String> tails = <String>[
      if (immediateOverflow > 0) contextTail(immediateOverflow),
      if (digestOverflow > 0) digestTail(digestOverflow),
      if (foldedCount > 0) foldedTail(foldedCount),
    ];
    for (final String tail in tails) {
      final String candidate = '$text\n\n$tail';
      if (candidate.length <= limits.totalCharBudget) text = candidate;
    }
    return text;
  }

  /// 到达顺序的比较器：时间升序，同一毫秒按 id 字典序（确定性）。
  static int _byArrival(AttentionItem a, AttentionItem b) {
    final int byTime = a.arrivedAt.compareTo(b.arrivedAt);
    if (byTime != 0) return byTime;
    return a.id.compareTo(b.id);
  }

  /// 句末标点（截断时用来避免切在半个句子里）。
  static const String _sentenceEnds = '。！？；\n.!?;';

  /// 单条条目的字符上限：重连简报单独一档，其余按全局 [BatchLimits.itemCharLimit]。
  static int charLimitFor(AttentionItem item, BatchLimits limits) =>
      item.kind == AttentionKind.reconnectDigest
      ? limits.reconnectDigestCharLimit
      : limits.itemCharLimit;

  static String _line(AttentionItem item, int itemCharLimit) {
    final String tag = item.reportState == null
        ? item.kind.wire
        : '${item.kind.wire}/${item.reportState}';
    final String body = item.text;
    if (body.length <= itemCharLimit) return '[$tag] $body';
    // 超长：截到句末，并**如实**标注还剩多少、全文多长、全文摘要。
    // 摘要取的是**全文**而不是截断后的前缀——前缀相同、后半不同的两份报告
    // 必须能被区分开，否则模型会以为两条是同一件事。
    final int cut = _sentenceCut(body, itemCharLimit);
    final int rest = body.length - cut;
    return '[$tag] ${body.substring(0, cut)}'
        '…（剩 $rest 字符，全文 ${body.length} 字符，摘要 ${_digestOf(body)}）';
  }

  /// 在 [limit] 之内找最后一个句末标点；半个句子都找不着就硬切。
  ///
  /// 先只扫后半段（前 500 字符就切会让剩下的信息量太少），扫不到再退到全文：
  /// 宁可截短一点也不切在半个句子上——「整段截断在字符边界，不留半条」是
  /// `02` §2.12.2 的硬要求，后半段没标点不构成切半句的理由。
  static int _sentenceCut(String body, int limit) {
    for (int i = limit - 1; i >= limit ~/ 2; i--) {
      if (_sentenceEnds.contains(body[i])) return i + 1;
    }
    for (int i = (limit ~/ 2) - 1; i >= 0; i--) {
      if (_sentenceEnds.contains(body[i])) return i + 1;
    }
    return limit;
  }

  /// 全文摘要（sha256 前 8 位十六进制）。
  static String _digestOf(String body) =>
      sha256.convert(utf8.encode(body)).toString().substring(0, 8);
}

/// 准入状态（§2.11.5 的消费单位语义）。
enum AdmissionStatus { pending, handled, needsRepair, retryable }

/// 准入账本：一批一次消费，不做逐条重试。
class AdmissionLedger {
  AdmissionLedger();

  final Map<String, AdmissionStatus> _status = <String, AdmissionStatus>{};

  AdmissionStatus statusOf(String id) => _status[id] ?? AdmissionStatus.pending;

  int countOf(AdmissionStatus status) =>
      _status.values.where((AdmissionStatus s) => s == status).length;

  void admit(Iterable<String> ids) {
    for (final String id in ids) {
      _status[id] = AdmissionStatus.pending;
    }
  }

  /// turn 成功：**整批**置 handled（包括本轮没进上下文但被准入的条目）。
  void onTurnSucceeded(Iterable<String> ids) {
    for (final String id in ids) {
      _status[id] = AdmissionStatus.handled;
    }
  }

  /// turn 失败：副作用已开始的置 needs-repair，未开始的置 retryable
  /// （§2.14，由调用方按 [sideEffectStarted] 区分）。
  void onTurnFailed(Iterable<String> ids, {Set<String> sideEffectStarted = const <String>{}}) {
    for (final String id in ids) {
      _status[id] = sideEffectStarted.contains(id)
          ? AdmissionStatus.needsRepair
          : AdmissionStatus.retryable;
    }
  }
}

/// 供 §2.11.1 三条硬规则之一的可执行断言：观察帧**不得**直接进 Router 队列。
///
/// 这里不给「帧」这一种输入类型——它在类型层面就不存在（闭集只有九种：
/// 第八种是 2026-11-16 裁定一补的 `promiseOrSilence`，第九种是 v1.3-W4
/// 补的 `reconnectDigest`，观察只有 `observationSegment`）。这条类不是逻辑，
/// 是给测试和审阅者的锚点。
abstract final class BatchInvariants {
  /// 九种输入类型的个数（§2.11.1 表七种 + 裁定一 `promiseOrSilence` + v1.3-W4 `reconnectDigest`）。
  static const int kindCount = 9;

  /// 立即/摘要两层的条目上限（§2.11.2）。
  static const int layerLimit = 20;

  /// 单来源候选池上限。
  static const int sourcePool = 100;

  /// 单轮总字符预算。
  static const int totalChars = 24000;

  /// 单条截断长度。
  static const int itemChars = 1000;

  /// 估算一条批处理文本的 token 数（与装配器同一口径）。
  static int estimateTokens(String text) => TokenEstimator.estimate(text);
}
