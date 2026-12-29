/// 报告回收 → 注意力收件箱的活水管道（D45；契约 `02` §2.11.1 / §2.5.8）。
///
/// ## 它补的是什么
///
/// 修前报告回收只跑一次：`lib/main.dart` 在连上宿主后
/// `unawaited(runStartupReconcile(...))`，之后再也不看事件流。于是**壳起来之后
/// 才完成的远程任务，报告永远进不了 Router 的上下文**——用户只看到工作线一直
/// 「在跑」。`IngestResult.wokeRouter` 更是全库没有消费者。
///
/// 本类每 [interval] 拍一次 [drain]（生产注入 `ReportIngest.drain`），把
/// 「真的写进库了」的结果翻成 [AttentionItem] 投进 [AttentionInbox]。下一轮
/// 对话时它们与观察段一起进 `AttentionBatcher.build`。
///
/// ## 两条丢弃条件
///
/// - `persisted == false`：没落库的报告（`no-assignment` / `unparsable_report` /
///   `unreachable` …）不是「有事发生」，投进上下文只会让模型对着一句
///   「报告已到」瞎猜是谁的；
/// - `code != IngestCodes.written`：同上，闭集里只有 `written` 表示落库成功。
///
/// 其余一律投：**报告到点就该让 Router 知道**，哪怕这一拍投不进去（收件箱满），
/// 下一拍 `drain` 的游标已经越过它——所以这里宁可投也不要静默丢。
///
/// ## 终态 vs 进度
///
/// 有报告状态就按状态判：`progress` 进摘要层，其余四种进立即层。
/// **判据用 `ReportState.wakesRouter` 而不是 `isTerminal`**——`blocked` 与
/// `waiting-human` 都不是终态（工作线没结束），但它们是「要人接手」，
/// 落摘要层就等于被当成可以晚点说的背景进度。状态拿不到（老数据、读库失败）
/// 才退回旧口径 `wokeRouter ? terminal : progress`。
///
/// ## 加急（拐点唤醒）
///
/// 进度报告被唤醒策略判成拐点（换计划 / 冒 blocker / 完成项推进）时
/// `wokeRouter` 为真，但它的 kind 仍是 `progress`。这类条目置
/// [AttentionItem.urgent]：层不动（不动层上限），但起轮判据认它，
/// 而且不受「人正盯着这条会话」的静音影响——直控 A 的场面里 B 报完成，
/// 就是靠这一位不被吞掉。
///
/// ## 原报时间
///
/// 断网补回一次会交出好几条，收件箱里全是「报告已到」，没有时间就分不清
/// 先后。回收侧给出 `reportedAt`（等于事件原始时间）时，本拍先按它排序再投，
/// 并在摘要末尾单起一行写 `原报 yyyy-MM-dd HH:mm`（转本机时区）。
///
/// ## 富摘要（W3；契约 `02` §2.12.1）
///
/// 一条「工作线 X 报告已到（终态）」对模型几乎没有信息量：它不知道干完了什么、
/// 卡在哪、要不要现在开口。所以这里把 [IngestResult.summary]（报告正文）拼成
/// **200–400 字的结构化摘要**交给收件箱：首行「报告已到」逐字保留，其后是
/// `报告状态：completed（已完成）`、`报告正文：` 加正文，末尾来源与原报时间。
///
/// 三条硬口径：
///
/// - **只进模型上下文，绝不直出气泡**：这条 text 只走 `AttentionItem.text` →
///   `AttentionBatcher` 的 `contextText`；上屏走的是运行器回复，两码事。
/// - 正文过 [truncateHeadTail] 收口（头 2/3、尾 1/3、中间记略去多少字），长报告
///   不会把单轮 24000 字符预算吃掉一大块。
/// - 摘要里**不出现任何内部字段名**：内部术语一旦写进可见文本，模型随手复述一句
///   就到了用户眼前。
///
/// ## 报告状态为什么要注入闭包
///
/// 现役路径上 `IngestResult.reportState` 就是报告自己的 state，只有老数据
/// （迁移前落的行、状态列空着的行）才没有。而
/// `workerReportTerminal` 涵盖 `completed` / `blocked` / `failed` /
/// `waiting-human` 四种。模型若只看 kind，分不清「干完了」与「卡住了」。
/// 故由装配层注入 [reportStateOf]，从 `WorkerAssignmentStore.findById` 的
/// `latestReportState` 取真值；**取不到（库异常或行不存在）返回 null**——
/// 「拿不到状态」不等于「没有报告」，不能因此不投。
///
/// ## 来源为什么要注入闭包（契约 `02` §2.8.4）
///
/// 自建会话归档后它的 Worker 不中止，报告仍然回主对话；契约要求这类报告
/// **标注来源**（「已归档会话《标题》」），否则用户分不清这份报告是主对话
/// 自己派的活还是某条已经归档的会话留下的。
///
/// 来源怎么算要知道「这条会话归档了没有、标题是什么」——那是伙伴库的事，
/// 本类只认 [AttentionItem] 与 [IngestResult]，不 import 数据库。故由装配层
/// 注入 [sourceLabelOf]，返回**已经翻成人话**的短语（如 `已归档会话《学习计划》`），
/// 本类只负责把它拼在句尾：`，来自${label}`。
///
/// **来源拿不到不影响投递**：读库异常当 null（与状态同口径），照常投出无来源
/// 那句。报告到了这件事比它来自哪里更要紧。
library;

import 'dart:async';

import '../app/runtime/steward/steward_decision.dart';
import '../core/logging/app_logger.dart';
import '../data/db/databases.dart' show PartnerDatabase;
import '../data/db/report_delivery_store.dart';
import '../remote/host_link.dart';
import '../router/attention_inbox.dart';
import '../router/event_batch.dart';
import '../router/model_client.dart';
import '../worker/mission_board/mission_ack_sync.dart';
import '../worker/report_ingest.dart';
import '../worker/report_tool.dart';
import 'host_link_health_bridge.dart';
import 'reconnect_digest.dart';
import 'report_digest.dart';
import 'report_inbox_digest.dart';
import 'steward_feed_gate.dart';
import 'steward_turn_gate.dart';
import 'steward_undelivered_ledger.dart';

part 'report_inbox_feed_delivery.dart';
part 'report_inbox_feed_persistence.dart';
part 'report_inbox_feed_ownership.dart';
part 'report_inbox_feed_offer.dart';
part 'report_inbox_feed_local_report.dart';
part 'report_inbox_feed_helpers.dart';

/// 待投的一条：结果本身 + 本拍的到达时刻（排序键，算一次）。
class _Pending {
  const _Pending(this.result, this.arrivedAt);

  final IngestResult result;

  /// 投进收件箱的到达时刻：报告自报的原文时间优先，没有才用本拍时钟。
  final DateTime arrivedAt;
}

/// 报告回收的轮询周期缺省值。
const Duration kDefaultReportFeedInterval = Duration(seconds: 5);

/// 把回收结果翻成注意力项并投进收件箱。
class ReportInboxFeed {
  ReportInboxFeed({
    required this.personaKey,
    required this.drain,
    required this.inbox,
    this.dataScope,
    this.ownershipOf,
    this.drainSessions,
    this.isReportHandled,
    DateTime Function()? clock,
    Duration interval = kDefaultReportFeedInterval,
    this.reportStateOf,
    this.sourceLabelOf,
    this.isUserForeground,
    this.linkConnected,
    this.disconnectedAt,
    this.clearDisconnectedAt,
    this.modelClientOf,
    this.onReconnectWindow,
    this.onReconnectWindowAsync,
    this.staleUnmanagedCutoff,
    this.dropUnmanaged = false,
    this.stewardGate,
    this.undelivered,
    this.turnGate,
  }) : interval = interval < const Duration(seconds: 1)
           ? const Duration(seconds: 1)
           : interval,
       _clock = clock ?? DateTime.now;

  /// 本桶归属的人格键（W2-1：报告流按人格分桶，不共用一条链）。
  ///
  /// 它只是桶的身份标签，投递逻辑仍全在 [drain] 里，这里不改 drain 的
  /// 任何行为——分桶要解决的是「两条链共用一个游标」，不是投递语义。
  final String personaKey;

  /// 数据层运行态的不透明身份，避免同机同人格跨库领取暂存项。
  final Object? dataScope;

  /// 半身份结果的只读补全口；返回 null 或异常时不入待发表、不外投。
  Future<IngestResult?> Function(IngestResult result)? ownershipOf;

  /// 取一批回收结果（生产注入 `ReportIngest.drain`；幂等，可反复调）。
  final Future<List<IngestResult>> Function() drain;

  /// 定向拉取指定会话集合的增量回收结果（`partner.sync` 变更提示直达入口）。
  final Future<List<IngestResult>> Function(Set<String> sessionIds)?
  drainSessions;

  /// 水位线已处置判定（默认直查 [MissionControlSyncCoordinator.shared.isRead]）。
  final bool Function(String sessionId, int reportSeq)? isReportHandled;

  final AttentionInbox inbox;
  final Duration interval;

  /// 读某条工作线的最新报告状态（见文件头「报告状态为什么要注入闭包」）。
  final Future<String?> Function(String assignmentId)? reportStateOf;

  /// 读报告来源的人话短语（见文件头「来源为什么要注入闭包」）。
  final Future<String?> Function(String ownerSessionId)? sourceLabelOf;

  /// 人是不是正盯着这条会话的直控面（契约 02 §2.4.9）。
  ///
  /// 命中时**只压进度报告的弹卡，不压落库**：drain 早在投递前就把报告写进库、
  /// 游标也一起越过，所以跳过 offerText 不会让报告丢，只是不再往 Router 上下文
  /// 里塞一条「进度报告已到」——人就在页面上，进度他自己看得见。终态报告照投：
  /// 「干完了 / 卡住了」是要人接手的事实，跟他在不在页面上无关。
  final bool Function(String ownerSessionId)? isUserForeground;

  /// 重连批窗口真值读取口（默认读取 [HostLinkHealthBridge.shared]）。
  final bool Function()? linkConnected;
  final DateTime? Function()? disconnectedAt;
  final void Function()? clearDisconnectedAt;

  /// 第二层长断网精炼模型客户端读取口（默认 null，即退回第一层）。
  final Future<RouterModelClient?> Function()? modelClientOf;

  /// 重连批窗口触发后的穿透层钩子（用于触发悬决审批立即重扫）。
  final void Function()? onReconnectWindow;

  /// 重连批窗口触发后的异步补发钩子（把离线期间的改动补给电脑端）。
  ///
  /// 与 [onReconnectWindow] 并列而不是合并：那一栏是同步 lambda，两个注入点都在用，
  /// 合并就得把它们的类型一起改成异步，无端添编译负担。这里要 await 网络往返，
  /// 故单开一栏，调用点在同步钩子之后以 `unawaited` 起，不阻塞本拍。
  final Future<void> Function()? onReconnectWindowAsync;

  /// 非伙伴派发（无工作线行）的陈旧历史报告阈值：原报时间早于此时长时只落库留底，
  /// 不唤醒实时注意力收件箱。null 时保持历史全投行为（兼容单测）。
  final Duration? staleUnmanagedCutoff;

  /// 为 true 时直接拦截全部非伙伴派发（assignmentId == null）的电脑自主会话报告，
  /// 仅保留落库留底，不向注意力收件箱投递唤醒项。
  ///
  /// **生产装配不再传它**（方案 2134 A2）：闸门改由 [stewardGate] 按在场态与
  /// 事件类别判，本开关只留给单测与调试当硬拦截用。
  final bool dropUnmanaged;

  /// 投递前的管家判定（方案 2134 §1.3 轴二）：给定会话与事件类别，返回出口。
  ///
  /// 只有 [StewardDecision.enqueue] 才放行到收件箱；其余出口一律只落库留底。
  /// 系统通知那条出口不在这里补发——同一份判定只能走一条出口，通知由
  /// `IdleCheckWatch` 统一发（见 `lib/app/runtime/attention_feeds.dart`）。


  /// A 态没投出去的报告去哪：未投递区间账本 + 转 C 态后的库补读。
  ///
  /// 修前这里是一份内存队列（上限 200），重连、切后台、溢出三处都会丢，
  /// 且进度报告会永久占槽。现在**一条都不压**：报告照常落库、游标照常前进，
  /// 只按 `(hostId, sessionId)` 记两个整数，转 C 态后从库补读重算富摘要。
  /// 装配点不传时为 null（只有单测会这样），此时退回「判据只判不记账」。
  StewardUndeliveredReplay? undelivered;

  /// 同轮事实 + 真实在场 + 连接代次的投递前闸门；不传时退回既有口径。
  ///
  /// **可重绑**（[bindDeliveryGate]）：同一人格先后两次装配（建连回调与会话页
  /// 各一次，或重连时先 `resetShared()` 再按人格重建）时，后到的那一次常带着
  /// 闸门而先到的没有。修前这里是 `final`，`ensureStarted` 复用旧实例时新参数
  /// 被整包丢掉，重连之后投递链上的闸门等于没装。绑定只增不减。
  StewardTurnGate? turnGate;

  /// 判据闭包同样可重绑（见 [bindDeliveryGate]）。
  StewardDecision Function(String sessionId, {required bool terminal})?
  stewardGate;

  /// 把后到的那一次装配带来的闸门/判据/账本补进这条已有的链。
  ///
  /// 只补不换：已装的不被 null 拆掉。返回本链现在有没有闸门。
  bool bindDeliveryGate({
    StewardTurnGate? turnGate,
    StewardDecision Function(String sessionId, {required bool terminal})?
    stewardGate,
    StewardUndeliveredReplay? undelivered,
  }) {
    if (turnGate != null) this.turnGate = turnGate;
    if (stewardGate != null) this.stewardGate = stewardGate;
    if (undelivered != null) this.undelivered = undelivered;
    return this.turnGate != null;
  }

  /// 同一数据层的后到装配可补上归属补全口；已有闭包不被 null 拆掉。
  void bindOwnership(
    Future<IngestResult?> Function(IngestResult result)? ownershipOf,
  ) {
    if (ownershipOf != null) this.ownershipOf = ownershipOf;
  }

  final DateTime Function() _clock;

  /// 进程级共享实例表：**按人格分桶**（W2-1）。
  ///
  /// ## 为什么要有这一层
  ///
  /// 两个装配点（lib/main.dart 轻量层、完整对话页）都要这一条轮询链，但
  /// **同一个人格只能有一条**：两条会各自 drain 同一个游标，同一条报告被投两次
  /// （收件箱按 id 去重能挡住重复，但计数器与日志会翻倍，排障时看不出
  /// 到底是一条还是两条链）。
  ///
  /// ## 为什么还要分桶
  ///
  /// 修复前全进程只有一个桶，两个装配点抢的也是同一个桶——人格一换，
  /// 另一人格还没走完的报告就再没有人替它抬进收件箱了：回收游标是
  /// 每人一份的，一个桶装两个人格时，先被 tick 的那个人格会把
  /// 另一人格的报告按「不归我」越过。分桶后每人格一条链、各推各的游标。
  ///
  /// ## 退出路径（主控裁定 C9）
  ///
  /// 页面 dispose **不** stop：切走再回来不该丢掉回收游标。
  /// 要停或换接线只有 [resetShared] 一个显式入口（测试隔离与重连用）。
  static final Map<String, ReportInboxFeed> _shared =
      <String, ReportInboxFeed>{};

  static Object dataScopeOf(PartnerDatabase database) =>
      _ReportInboxRegistry.dataScopeOf(database);

  /// 尚未被原电脑与原人格收件箱领取的通知数（诊断与回归断言用）。
  static int get ownedPendingCount => _ReportInboxRegistry.pendingCount;

  /// 启动对账结果进入归属感知的待投队列。
  ///
  /// 有匹配的当前电脑与原人格收件箱就立即尝试；断连或已切到别的主机/人格时
  /// 留在队列里，等原身份重新可用再领取。没有挂载任何收件箱也不丢。
  static Future<int> absorbOwned(
    List<IngestResult> results, {
    Object? dataScope,
    Future<IngestResult?> Function(IngestResult result)? ownershipOf,
  }) => _ReportInboxRegistry.absorbOwned(
    results,
    dataScope: dataScope,
    ownershipOf: ownershipOf,
  );

  /// 单桶时返回该实例，多桶 / 空桶时为 null。
  ///
  /// 多桶下返回 null 而不是「第一个桶」：返回第一个桶就等于偷回默认值，
  /// 调用方会以为拿到的是「当前那个」。
  static ReportInboxFeed? get shared =>
      _shared.length == 1 ? _shared.values.single : null;

  /// 取某个人格的桶（只读；未装配时为 null）。
  static ReportInboxFeed? forPersona(String personaKey) => _shared[personaKey];

  /// 装配并启动某个人格的共享实例。**同键幂等**；[replace] 为 true 时停旧建新。
  static ReportInboxFeed ensureStarted({
    required String personaKey,
    required Future<List<IngestResult>> Function() drain,
    required AttentionInbox inbox,
    Object? dataScope,
    Future<IngestResult?> Function(IngestResult result)? ownershipOf,
    Future<List<IngestResult>> Function(Set<String> sessionIds)? drainSessions,
    bool Function(String sessionId, int reportSeq)? isReportHandled,
    Future<String?> Function(String assignmentId)? reportStateOf,
    Future<String?> Function(String ownerSessionId)? sourceLabelOf,
    bool Function(String ownerSessionId)? isUserForeground,
    bool Function()? linkConnected,
    DateTime? Function()? disconnectedAt,
    void Function()? clearDisconnectedAt,
    Future<RouterModelClient?> Function()? modelClientOf,
    void Function()? onReconnectWindow,
    Future<void> Function()? onReconnectWindowAsync,
    Duration? staleUnmanagedCutoff,
    bool dropUnmanaged = false,
    StewardDecision Function(String sessionId, {required bool terminal})?
    stewardGate,
    StewardUndeliveredReplay? undelivered,
    StewardTurnGate? turnGate,
    DateTime Function()? clock,
    Duration interval = kDefaultReportFeedInterval,
    bool replace = false,
  }) => _ReportInboxRegistry.ensureStarted(
    personaKey: personaKey,
    drain: drain,
    inbox: inbox,
    dataScope: dataScope,
    ownershipOf: ownershipOf,
    drainSessions: drainSessions,
    isReportHandled: isReportHandled,
    reportStateOf: reportStateOf,
    sourceLabelOf: sourceLabelOf,
    isUserForeground: isUserForeground,
    linkConnected: linkConnected,
    disconnectedAt: disconnectedAt,
    clearDisconnectedAt: clearDisconnectedAt,
    modelClientOf: modelClientOf,
    onReconnectWindow: onReconnectWindow,
    onReconnectWindowAsync: onReconnectWindowAsync,
    staleUnmanagedCutoff: staleUnmanagedCutoff,
    dropUnmanaged: dropUnmanaged,
    stewardGate: stewardGate,
    undelivered: undelivered,
    turnGate: turnGate,
    clock: clock,
    interval: interval,
    replace: replace,
  );

  /// 停掉并丢弃全部桶（测试隔离与重连用；**页面 dispose 不调用**）。
  static void resetShared() {
    for (final ReportInboxFeed feed in _shared.values) {
      feed.stop();
    }
    _shared.clear();
  }

  Timer? _timer;
  bool _ticking = false;
  final Set<String> _queuedTargetSessions = <String>{};
  final List<IngestResult> _pendingAbsorbed = <IngestResult>[];

  static void clearOwnedForTesting() => _ReportInboxRegistry.clear();

  /// 因管家判据判「这一刻不投」而记进未投递区间的条数。
  int _accounted = 0;

  /// 拿不到会话归属、连区间都记不了的条数（fail-closed 的兜底，只有计数与日志）。
  int _unaccounted = 0;

  /// 因前提失效改记「等下次再投」的条数（不是丢弃，也不是判为不投）。
  int _deferred = 0;

  int _ticks = 0;
  int _offered = 0;
  int _skipped = 0;
  int _suppressed = 0;
  int _urgent = 0;

  bool get isRunning => _timer != null;
  int get tickCount => _ticks;

  /// 累计投进收件箱的条数。
  int get offeredCount => _offered;

  /// 累计因「没落库」被跳过的条数。
  int get skippedCount => _skipped;

  /// 累计因「人正盯着这条会话」被压下的进度报告条数（不是丢弃：报告已落库）。
  int get suppressedCount => _suppressed;

  /// 累计以加急位投进去的条数（拐点唤醒的进度报告，诊断用）。
  int get urgentCount => _urgent;

  /// 累计记进未投递区间的条数（A 态没投，等转 C 态补读）。
  int get accountedCount => _accounted;

  /// 累计「连区间都记不了」的条数（拿不到会话与 seq）。**不是零成本指标**：
  /// 每一条都意味着一条已越过游标、再也扫不到的报告，只能靠日志追。
  int get unaccountedCount => _unaccounted;

  /// 累计因前提失效（换主机 / 掉线 / 换代 / 出口变了）暂缓重投的条数。
  int get deferredCount => _deferred;

  /// 装配断言用：这条链到底有没有接上管家判据（修前零覆盖，靠它断言）。
  bool get hasStewardGate => stewardGate != null;

  /// 装配断言用：这条链到底有没有接上未投递区间账本。
  bool get hasUndeliveredWiring => undelivered != null;

  /// 诊断与装配断言用：按这条链**真正装上的**判据问一次出口（没装时为 null）。
  ///
  /// 走的是装配点塞进来的那个闭包本体，不是另造一份口径——所以它能证明
  /// 「装配点确实把 stewardGate 传进来了」，而不是只证明「判据类本身没问题」。
  StewardDecision? probeStewardGate(
    String sessionId, {
    required bool terminal,
  }) => stewardGate?.call(sessionId, terminal: terminal);

  /// 启动。**幂等**（`_timer ??=`）：页面重复 initState 不会造出第二个 Timer。
  void start() {
    _timer ??= Timer.periodic(interval, (Timer _) {
      unawaited(tick());
    });
  }

  /// 停止（测试隔离 / 重连前显式重置用）。页面 dispose **不调用**。
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// 启动对账或精准同步交来的结果进入本链。
  Future<int> absorb(List<IngestResult> results) =>
      _absorbIntoFeed(this, results);

  /// 跑一拍：取一批回收结果，投能投的那些。返回本拍投进去的条数。
  ///
  /// [targetSessionIds] 非空时优先走 [drainSessions] 精准拉取；本拍在跑时自动排队。
  Future<int> tick({Set<String>? targetSessionIds}) async {
    final Set<String>? explicitTargets =
        targetSessionIds != null && targetSessionIds.isNotEmpty
        ? <String>{
            for (final String id in targetSessionIds)
              if (id.trim().isNotEmpty) id.trim(),
          }
        : null;
    if (_ticking) {
      if (explicitTargets != null && explicitTargets.isNotEmpty) {
        _queuedTargetSessions.addAll(explicitTargets);
      }
      return 0;
    }
    _ticking = true;
    _ticks++;
    try {
      List<IngestResult> results;
      try {
        if (explicitTargets != null &&
            explicitTargets.isNotEmpty &&
            drainSessions != null) {
          results = await drainSessions!(explicitTargets);
        } else {
          results = await drain();
        }
        final List<IngestResult> unowned = await _stageDrainedResults(results);
        if (_pendingAbsorbed.isNotEmpty) {
          unowned.addAll(_pendingAbsorbed);
          _pendingAbsorbed.clear();
        }
        results = await _collectTickResults(unowned, turnGate?.capture());
      } catch (error) {
        if (error.runtimeType.toString() == 'DshClosedException') {
          // 底层客户端已被关闭：立即自停并从共享表摘除，根绝旧闭包定时狂抛 DshClosedException。
          stop();
          if (identical(_shared[personaKey], this)) {
            _shared.remove(personaKey);
          }
          AppLogger.instance.w(
            '报告回收检测到已关闭客户端，已自动停机等待重连重建 persona=$personaKey',
            tag: LogTag.router,
          );
          return 0;
        }
        // 回收失败不该让管道停摆：下一拍照常取。
        AppLogger.instance.w(
          '报告回收失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
          tag: LogTag.router,
        );
        return 0;
      }
      // 先把「真的写进库了」的筛出来，再按原文时间排一遍：断网补回一批会带回
      // 好几条，投递顺序必须跟真实发生顺序一致（见文件头「原报时间」）。
      // 到达时刻在这里一次算好，比较器里不再反复读时钟。
      final DateTime now = _clock();
      final bool Function(String sessionId, int reportSeq) handledCheck =
          isReportHandled ?? MissionControlSyncCoordinator.shared.isRead;
      final List<_Pending> batch = <_Pending>[];
      for (final IngestResult result in results) {
        if (!result.persisted || result.code != IngestCodes.written) {
          _resolveOwned(result);
          _skipped++;
          continue;
        }
        final ({String sessionId, int seq})? parsedEntry =
            MissionControlSyncCoordinator.parseSessionAndSeq(result.entryId);
        if (parsedEntry != null &&
            handledCheck(parsedEntry.sessionId, parsedEntry.seq)) {
          await _settleAndResolve(
            result,
            state: ReportDeliveryState.suppressed,
          );
          _skipped++;
          continue;
        }
        // 非伙伴派发（无工作线行）的陈旧历史报告只落库留底，不唤醒实时收件箱，
        // 避免连接电脑后把数天前的旧报告当成刚发生的事件反复唤醒对话。
        if (result.assignmentId == null &&
            staleUnmanagedCutoff != null &&
            result.reportedAt != null &&
            now.difference(result.reportedAt!) > staleUnmanagedCutoff!) {
          await _settleAndResolve(
            result,
            state: ReportDeliveryState.suppressed,
          );
          _skipped++;
          continue;
        }
        batch.add(_Pending(result, result.reportedAt ?? now));
      }
      // List.sort 不是稳定排序：同一时刻按 entryId 兜底，顺序才可复现。
      batch.sort((_Pending left, _Pending right) {
        final int byTime = left.arrivedAt.compareTo(right.arrivedAt);
        return byTime != 0
            ? byTime
            : left.result.entryId.compareTo(right.result.entryId);
      });

      if (batch.isNotEmpty) {
        final int? digestSent = await _deliverReconnectBatchIfAny(batch);
        if (digestSent != null) return digestSent;
      }

      int offered = 0;
      for (final _Pending pending in batch) {
        final IngestResult result = pending.result;
        final String? assignmentId = result.assignmentId;
        // 回收侧给的状态就是报告自己的 state，是最高优先的真值；没有才问库。
        String? reportState = result.reportState;
        if (reportState == null && assignmentId != null) {
          final Future<String?> Function(String)? reader = reportStateOf;
          if (reader != null) {
            try {
              reportState = await reader(assignmentId);
            } catch (error) {
              // **读不到就当 null，不是「没有报告」**（主控裁定 C3 补充）。
              AppLogger.instance.w(
                '报告状态读取失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
                tag: LogTag.router,
              );
              reportState = null;
            }
          }
        }
        // 状态能认出来就按状态定层（见文件头「终态 vs 进度」）；认不出才退回
        // wokeRouter 的老口径。加急只对「摘要层 + 被拐点唤醒」为真。
        final ReportState? parsed = reportState == null
            ? null
            : ReportState.tryParse(reportState);
        final bool terminal = parsed == null ? result.wokeRouter : parsed.wakesRouter;
        final bool urgent = !terminal && result.wokeRouter;
        // 闸门改由管家判定（方案 2134 A2）：非派发的电脑自开会话不再一刀切挡在
        // 门外，投递前问一次「这一刻该走哪个出口」。通知那条出口不在这里补发，
        // 同一份判定只走一条出口，否则同一件事会先弹通知、再被伙伴说一遍。
        final StewardTurnGate? guard = turnGate;
        final DeliverySnapshot? captured = guard?.capture();
        if (assignmentId == null) {
          if (dropUnmanaged) {
            await _settleAndResolve(
              result,
              state: ReportDeliveryState.suppressed,
            );
            _skipped++;
            continue;
          }
          final StewardDecision? verdict = StewardTurnGate.resolve(
            guard: guard,
            gate: stewardGate,
            result: result,
            terminal: terminal,
          );
          if (verdict != null && !verdict.deliversToInbox) {
            // 这条**不能丢**：回收游标已经越过它，丢了就再也不会回来。
            // 只有 board_only 记精确待补序号，silent/notify_only 不建债。
            await _accountSuppressed(result, verdict, terminal);
            continue;
          }
        }
        // 只有不带加急的进度报告会被静音；终态与加急一律照投。
        if (!terminal && !urgent && _isUserForeground(result.ownerSessionId)) {
          await _settleAndResolve(
            result,
            state: ReportDeliveryState.suppressed,
          );
          _suppressed++;
          continue;
        }
        final String? sourceLabel = await _sourceLabel(result.ownerSessionId);
        // 取来源也是异步间隙：送出前再判归属、再看一眼出口。前提没了就暂缓
        // 记账（不是判为不投，也不是 board_only 的债）。
        if (guard != null) {
          if (captured == null || !guard.stillValid(captured)) {
            await _deferForLater(
              result,
              terminal,
              'premise_lost',
              hostId: captured?.hostId,
            );
            continue;
          }
          if (assignmentId == null && !_exitStillDelivers(result, terminal)) {
            await _deferForLater(
              result,
              terminal,
              'exit_changed',
              hostId: captured.hostId,
            );
            continue;
          }
        }
        final bool accepted = _offerReport(
          result: result,
          pending: pending,
          reportState: reportState,
          terminal: terminal,
          urgent: urgent,
          sourceLabel: sourceLabel,
        );
        if (accepted) {
          offered++;
          _offered++;
          if (urgent) _urgent++;
        } else {
          _skipped++;
        }
        _resolveOwned(result);
      }
      // 一拍收尾前补一次：上一轮记下的未投递区间，已经转 C 态的就从库补读入箱。
      offered += await replayUndelivered(undelivered);
      return offered;
    } finally {
      _ticking = false;
      if (_queuedTargetSessions.isNotEmpty) {
        final Set<String> followUp = Set<String>.of(_queuedTargetSessions);
        _queuedTargetSessions.clear();
        unawaited(tick(targetSessionIds: followUp));
      }
    }
  }

  static bool deliverLocalReport({
    required String assignmentId,
    required String sessionId,
    required String title,
    required ReportState state,
    required String summary,
    required DateTime at,
    AttentionInbox? inbox,
  }) => _deliverLocalReport(
    assignmentId: assignmentId,
    sessionId: sessionId,
    title: title,
    state: state,
    summary: summary,
    at: at,
    inbox: inbox,
  );

  static bool _defaultLinkConnected() =>
      HostLinkHealthBridge.shared?.isConnected ?? false;

  static DateTime? _defaultDisconnectedAt() =>
      HostLinkHealthBridge.shared?.lastDisconnectedAt;

  static void _defaultClearDisconnectedAt() {
    HostLinkHealthBridge.shared?.clearDisconnectedAt();
  }

  static Future<RouterModelClient?> _nullModelClient() async => null;

  /// 诊断导出（**不含正文**；未投递区间的补读计数并进来）。
  List<String> dumpForDiagnostics() {
    final StewardUndeliveredReplay? replay = undelivered;
    return <String>[
      'ticks=$_ticks offered=$_offered skipped=$_skipped '
          'suppressed=$_suppressed urgent=$_urgent '
          'accounted=$_accounted unaccounted=$_unaccounted',
      if (replay != null) ...replay.dumpForDiagnostics(),
    ];
  }
}
