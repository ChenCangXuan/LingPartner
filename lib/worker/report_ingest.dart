/// 报告回收：把 Worker 的报告与当轮 `deliverables/presented` 交付物从会话事件流里捡回来（契约 `02` §2.5.5、§2.5.8、§2.5.9）。
///
/// 支持 `tool/call`、`tool/ptc-dispatch` 报告与 `deliverables/presented` 交付物事件；
/// 归属只从库里读，参数校验复刻 `WorkerReportCodec.parse`，解不出则不猜并越过游标。
library;

import 'dart:convert';

import 'package:drift/drift.dart' show Variable;
import 'package:dsh_client/dsh_client.dart';

import '../core/events/partner_domain_event_bus.dart';
import '../core/logging/app_logger.dart';
import '../core/partner/persona_keys.dart';
import '../core/utils/payload_bytes.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/report_delivery_store.dart';
import '../data/db/worker_assignment_store.dart';
import '../data/partner_progress_cadence_store.dart';
import '../router/report_pipeline.dart';
import '../router/report_router.dart';
import '../remote/host_link.dart' show hostErrorCodeOf;
import '../router/session_registry.dart';
import '../router/tools/session_tools.dart' show HostSessionViewSource;
import 'mission_board/mission_ack_sync.dart';
import 'deliverable_ingest_helper.dart';
import 'models/workpad_proof_models.dart';
import 'report_tool.dart';
import 'report_traffic_budget.dart';
import 'startup_reconcile.dart';
import 'work_delivery_bridge.dart';
import 'work_legacy_linkage.dart';

part 'report_ingest_coverage.dart';
part 'report_ingest_delivery.dart';
part 'report_ingest_events.dart';
part 'report_ingest_result_types.dart';

/// 回收结论的稳定码（**闭集**，可 grep、可分组统计）。
///
/// ## 与 spool 时代的差别（闭集变化）
///
/// 删掉三码：`malformed` / `noSessionHint` / `expired`。它们都是「一封信封认不出
/// 属于谁、先留着等下一次」的形态；事件流里**归属由被扫的会话本身给定**，没有
/// 「认不出」这个状态，也没有「留着」这个动作。`malformed` 的职责由
/// `unparsableReport` 接管（区别是后者带 seq 且不猜归属）。
///
/// 保留 `noAssignment`（行在扫描间隙被删，`recordReport` 返回 `assignment_not_found`）
/// 与 `ownerMismatch`（库内两个来源自相矛盾，与传输无关）。
///
/// 新增四码：`unparsableReport` / `backlog` / `unreachable` / `truncated`。
abstract final class IngestCodes {
  /// 落库成功。
  static const String written = 'written';

  /// 参数不合法（`unknown_state` / `missing_summary` / `summary_too_large` …）。
  static const String rejected = 'rejected';

  /// 终态重复上报（`TerminalReportGuard` 的拒绝码原样透出）。
  static const String duplicateTerminal = 'duplicate-terminal';

  /// 扫描到一半行没了（`recordReport` 返回 `assignment_not_found`）。
  static const String noAssignment = 'no-assignment';

  /// 归属与派活方不一致（`report/owner-mismatch`，数据错乱，不展示）。
  static const String ownerMismatch = ReportRouteCodes.ownerMismatch;

  /// 报告参数的 `arguments` 解不成 JSON 对象（§2.5.5）。
  ///
  /// **不猜归属、不重试**：原始 `seq` 与本次的**幂等键**（`key=`）进 `detail`，
  /// 游标越过它。
  static const String unparsableReport = 'unparsable_report';

  /// 单次回扫没追上（超过页数上限，§2.5.8）。**不阻塞启动**。
  static const String backlog = 'report_backlog';

  /// 会话被删 / 历史不可读（§2.5.8）。带 `session_id` 与最后一页的 `seq`。
  static const String unreachable = 'report_unreachable';

  /// 摘要超长被截断（只记日志，**不进结果**：一次回收不该出现两条结果）。
  static const String truncated = 'report_truncated';
}

/// 会话探针缓存（P0-1：报告回收隧道饱和根治）。
///
/// ## 为什么必须有这一层
///
/// 实机证据是每 5 秒全量拉 1800+ 会话、单次 9–53 秒、2–8MiB：回收拍把
/// `listSessionProbes` 当成每拍必做的动作，宿主端被反复拉爆。探针元数据
/// （running / updatedAt / blank）在几秒尺度上几乎不变，全量拉一次后缓存
/// 足够支撑后续若干拍；只有活跃工作线与近期变更会话才需要定向补看。
///
/// 时钟可注入，测试才能卡住刷新间隔的边界；下限 60 秒是硬底线，
/// 慢拉一次后额外拉长间隔（动态部分），不再按 5 秒节奏全量拉。
class SessionProbeCache {
  SessionProbeCache({
    required DateTime Function() clock,
    this.minRefreshInterval = const Duration(seconds: 60),
    // ignore: prefer_initializing_formals
  }) : _clock = clock;

  final DateTime Function() _clock;

  /// 最小刷新间隔的下限；动态延长只在此基线之上加。
  final Duration minRefreshInterval;

  Map<String, StartupSessionProbe> _snapshot =
      const <String, StartupSessionProbe>{};
  DateTime? _lastFullRefreshAt;
  bool _refreshInFlight = false;
  Duration _extraDelay = Duration.zero;

  Map<String, StartupSessionProbe> get snapshot => _snapshot;

  /// 有刷新在途时为真。此时回收拍必须只读快照，不能再发全量拉。
  bool get isRefreshing => _refreshInFlight;

  bool get needsRefresh {
    final DateTime? last = _lastFullRefreshAt;
    if (last == null) return true;
    return _clock().difference(last) >= minRefreshInterval + _extraDelay;
  }

  /// 由持有刷新的那一拍调用：在途期间别的拍一律只读快照。
  void beginRefresh() {
    _refreshInFlight = true;
  }

  void write(
    List<StartupSessionProbe> probes, {
    Duration elapsed = Duration.zero,
  }) {
    _snapshot = <String, StartupSessionProbe>{
      for (final StartupSessionProbe p in probes) p.sessionId: p,
    };
    _lastFullRefreshAt = _clock();
    _refreshInFlight = false;
    // 实测 9–53 秒一次的全量拉说明宿主已经吃力，下一轮间隔按实测延长，
    // 让回收拍把预算留给真正有报告的工作线。
    _extraDelay = elapsed > const Duration(seconds: 5)
        ? const Duration(seconds: 30)
        : Duration.zero;
  }

  void failRefresh() {
    _refreshInFlight = false;
  }
}

/// 单拍探针统计（附加可观测性，不是验收项）。
///
/// 汇总日志只放计数与耗时，不含会话 id、不含任何报告正文。
class ReportProbeTickStats {
  int fullPulls = 0;
  int cacheHits = 0;
  int probed = 0;
  int elapsedMs = 0;
}

/// 报告回收器（**生产唯一入口**，由 `runStartupReconcile` 调用）。
///
/// 幂等：游标之前的 `seq` 一律跳过，可以反复调。
class ReportIngest {
  ReportIngest({
    required this.store,
    required this.lookup,
    this.hostIdOf,
    this.generationOf,
    DateTime Function()? clock,
    this.personaKey = PartnerPersonaKeys.dafeiyu,
    this.maxPages = 5,
    this.pageSize = 50,
    String? Function(String workerSessionId)? dispatcherOf,
    String? reportTool,
    this.progressSyncMinutes,
    this.maxProbesPerTick = 24,
    this.maxBytesPerTick = 2 * 1024 * 1024,
    ReportTrafficBudget? budget,
    ReportProbeBackoff? backoff,
    this.personaScope,
    this.includeUnmanagedSessions = true,
    this.unmanagedIdleCutoff,
    this.unmanagedInitialMaxPages,
    this.label = 'report-ingest',
    SessionProbeCache? probeCache,
    HostSessionViewSource? sessionView,
    this.onAutoCompleteLinkedTask,
    this.legacyWorkLinkage,
  }) : budget =
           budget ??
           ReportTrafficBudget(
             maxSessionsPerTick: maxProbesPerTick,
             maxBytesPerTick: maxBytesPerTick,
           ),
       _backoff = backoff ?? ReportProbeBackoff(),
       _clock = clock ?? DateTime.now,
       probeCache =
           probeCache ?? SessionProbeCache(clock: clock ?? DateTime.now),
       // ignore: prefer_initializing_formals
       _sessionView = sessionView,
       _dispatcherOf = dispatcherOf ?? _sharedDispatcherOf,
       // 探针快照回填的报告工具名；空值（探针不可用）时用硬编码兜底。
       effectiveReportToolName =
           (reportTool != null && reportTool.trim().isNotEmpty)
           ? reportTool.trim()
           : reportToolName {
    // 诊断快照按标签取值（`reportTrafficSnapshot`），不需要反查回收器实例。
    registerReportTrafficCounters(label, counters);
  }

  /// 报告工具名的**兜底值**（硬编码常量，§2.5.2）。
  ///
  /// ## 为什么保留硬编码
  ///
  /// 报告工具名的真源是宿主配套包自报的值（探针快照的 `reportTool` 字段）。
  /// 探针不可用时（链路失败、宿主没装配套包）没有可回填的值，这时用这个常量
  /// 兜底，报告链不至于整条失聪。**兜底值只在探针给不出名字时生效**；探针
  /// 给出名字时以探针为准（见 [effectiveReportToolName]）。
  static const String reportToolName = kProgressReportToolName;

  /// 生效的报告工具名（**值空间**：宿主配套包自报的那一个工具名；探针给不出
  /// 时取 [reportToolName] 兜底值）。
  ///
  /// ## 为什么必须可注入
  ///
  /// 工具名由宿主侧决定，手机端不该替宿主假定死名字：配套包换个名字，手机端
  /// 就不该把整条报告链判成不认识。构造参数 `reportTool` 传的是探针快照回填
  /// 值，缺省（null 或空串）才回落硬编码兜底。
  final String effectiveReportToolName;

  /// 报告可能落在哪两类工具调用事件里（**闭集**，两个值；`02` §2.5.5）。
  ///
  /// - `tool/call`：非 PTC 宿主上的一次普通工具调用；
  /// - `tool/ptc-dispatch`：PTC 宿主（默认 preset）下的嵌套工具调用。
  ///
  /// `tool/ptc-dispatch-start` 是同一次嵌套调用的**过程事件**（无 `content`、
  /// 无 `isError`），按契约只作过程展示，**不进报告链**，所以不在这个闭集里。
  static const String toolCallEventType = 'tool/call';
  static const String ptcDispatchEventType = 'tool/ptc-dispatch';

  /// 进程级登记表（`PartnerSessionRegistry.shared`）。
  ///
  /// 默认实现走它：`AssignmentService` 在 `create` 返回**之前**就把「这条 Worker
  /// 是谁派的」写进去了。
  static String? _sharedDispatcherOf(String workerSessionId) =>
      PartnerSessionRegistry.shared.dispatcherOf(workerSessionId);

  final WorkerAssignmentStore store;

  /// 会话历史与会话清单的窄端口（生产实现持 `DshClient`，测试注入假实现）。
  final StartupSessionLookup lookup;
  final String? Function()? hostIdOf;
  final int? Function()? generationOf;
  int? _lastGeneration;
  String? _lastHost;
  DshClient? _lastConnection;

  final DateTime Function() _clock;

  /// 会话探针缓存（P0-1）：全量拉只在缓存过期且无刷新在途时做一次。
  final SessionProbeCache probeCache;

  /// 观察器已有的宿主会话视图；注入后优先用它修正缓存探针的 running 口径。
  /// 注入不了就退化为纯缓存，不为复用去改别人的签名。
  final HostSessionViewSource? _sessionView;

  /// 轻任务直达完成且绑定了 `linkedTaskId` 时的自动勾销回调（可空）。
  final Future<void> Function(String taskId, String assignmentId)?
  onAutoCompleteLinkedTask;
  final LegacyWorkLinkage? legacyWorkLinkage;

  /// 附加可观测性：每拍探针统计（不是验收项，只用于定位流量异常）。
  final ReportProbeTickStats probeTickStats = ReportProbeTickStats();

  /// 原生会话的默认人格，已有工作仍需独立核对来源和工作线。
  final String personaKey;

  /// 从可信的现有落库事实补全半身份结果；证据冲突或无法唯一确认时返回 null。
  ///
  /// 只读工作线、会话镜像和同 `(sessionId, seq)` 的报告总账。不会按当前连接、
  /// 当前人格或最近一条报告猜归属，调用方可保留原项等后续证据。
  static Future<IngestResult?> resolveOwnership(
    WorkerAssignmentStore store,
    IngestResult result,
  ) async {
    final String knownHost = result.reportHostId?.trim() ?? '';
    final String knownPersona = result.reportPersonaKey?.trim() ?? '';
    if (knownHost.isNotEmpty && knownPersona.isNotEmpty) return result;
    final ({String sessionId, int seq})? parsed =
        MissionControlSyncCoordinator.parseSessionAndSeq(result.entryId);
    if (parsed == null) return null;

    final List<WorkerAssignmentRow> rows = await (store.db.select(
      store.db.workerAssignments,
    )..where((table) => table.sessionId.equals(parsed.sessionId))).get();
    final Set<String> rowPersonas = <String>{
      for (final WorkerAssignmentRow row in rows)
        if (row.personaKey.trim().isNotEmpty) row.personaKey.trim(),
    };
    final Set<String> rowHosts = <String>{
      for (final WorkerAssignmentRow row in rows)
        if ((row.hostId ?? '').trim().isNotEmpty) row.hostId!.trim(),
    };
    if (rowHosts.length > 1 ||
        (knownHost.isNotEmpty &&
            rowHosts.isNotEmpty &&
            !rowHosts.contains(knownHost))) {
      return null;
    }

    final HostSessionMirrorStore mirrors = HostSessionMirrorStore(db: store.db);
    final HostSessionMirrorRow? mirror = await mirrors.mirrorOf(
      parsed.sessionId,
    );
    final String mirrorHost = mirror?.hostId.trim() ?? '';
    if (knownHost.isNotEmpty &&
        mirrorHost.isNotEmpty &&
        mirrorHost != knownHost) {
      return null;
    }
    if (rowHosts.isNotEmpty &&
        mirrorHost.isNotEmpty &&
        !rowHosts.contains(mirrorHost)) {
      return null;
    }

    final List<HostSessionReportRow> reports =
        (await (store.db.select(store.db.hostSessionReports)
                  ..where((table) => table.sessionId.equals(parsed.sessionId)))
                .get())
            .where((HostSessionReportRow report) => report.seq == parsed.seq)
            .toList(growable: false);
    final Set<String> reportPersonas = <String>{
      for (final HostSessionReportRow report in reports)
        if (report.personaKey.trim().isNotEmpty) report.personaKey.trim(),
    };

    if (knownPersona.isNotEmpty &&
        <String>{
          ...rowPersonas,
          ...reportPersonas,
        }.any((String persona) => persona != knownPersona)) {
      return null;
    }
    final Set<String> hostCandidates = <String>{
      if (knownHost.isNotEmpty) knownHost,
      ...rowHosts,
      if (mirrorHost.isNotEmpty) mirrorHost,
    };
    final Set<String> personaCandidates = <String>{
      if (knownPersona.isNotEmpty) knownPersona,
      ...rowPersonas,
      ...reportPersonas,
    };
    if (hostCandidates.length != 1 || personaCandidates.length != 1) {
      return null;
    }
    if (result.assignmentId?.trim().isNotEmpty != true) {
      return null;
    }
    return IngestResult(
      entryId: result.entryId,
      code: result.code,
      assignmentId: result.assignmentId,
      ownerSessionId: result.ownerSessionId,
      reportHostId: hostCandidates.single,
      reportPersonaKey: personaCandidates.single,
      persisted: result.persisted,
      wokeRouter: result.wokeRouter,
      askCreated: result.askCreated,
      detail: result.detail,
      reportedAt: result.reportedAt,
      reportState: result.reportState,
      summary: result.summary,
      deliveryRef: result.deliveryRef,
    );
  }

  /// 单次回扫的页数上限（§2.5.8：5 页 × 50 条）。
  final int maxPages;

  /// 每页条数（§2.5.8）。
  final int pageSize;

  /// 派活方查询（**与库里 `origin_session_id` 独立的第二个来源**）。
  ///
  /// 它只用来**发现矛盾**（`report/owner-mismatch`），**不用来选行**：选行只看
  /// `store.findBySessionId`。两者本该一致，不一致说明中间有东西坏了。登记表
  /// 不知道时给 null，那不是「不一致」而是「本进程没见过」。
  final String? Function(String workerSessionId) _dispatcherOf;

  /// 进度同步间隔（分钟）的取值口。缺省走盘（[PartnerProgressCadenceStore]），
  /// 盘上没有值时回落默认档位（[kPartnerProgressSyncIntervalDefaultMinutes]）。
  ///
  /// 注入口留给测试与「只跑一轮就退」的调用方：纯函数化之后，
  /// [ReportWakePolicy.decide] 的间隔仍然是外部给的确定值。
  final int Function()? progressSyncMinutes;

  /// 每拍最多问多少个会话的「真尾」（session/projections）。
  ///
  /// ## 为什么必须有这条上限
  ///
  /// 旧实现的静止跳过只覆盖「探针说它没在跑 且 库里没有 working 行」的会话。
  /// 实测 11-30 的现场是：1089 个在册会话里有大量会话的探针**拿不到**
  /// （probesBySession 里没有它，probe == null），旧代码对 probe == null
  /// 一律**不跳过**——于是每 5 秒把这 1089 个会话各问一次真尾，46 分钟里抛了
  /// 3336 次 DshRemoteException，同时还在持续下载。
  ///
  /// 上限把「一拍扫多少」变成显式预算：超出预算的会话**顺延**到下一拍，
  /// 靠轮转游标保证每个会话都会轮到（不饿死）。
  final int maxProbesPerTick;

  /// 每拍最多下载多少字节的历史（估算值）。
  final int maxBytesPerTick;

  /// 每拍流量预算（探会话数 / 下载字节）。**同一实例可跨人格共享**，
  /// 这样多个人格各一条回收链时，一拍的总开销仍然有界。
  final ReportTrafficBudget budget;

  /// 不可达会话的指数退避表。
  final ReportProbeBackoff _backoff;

  /// 人格过滤：非空时**只处理**该人格的在册行。
  ///
  /// 生产里每个人格各造一个回收器、共用一个库：不过滤时每个人格的拍都会把
  /// 别人格的会话全扫一遍（N 倍流量）。空值保留旧的全量行为（启动对账与测试
  /// 走这条路）。
  final String? personaScope;

  /// 是否扫描无工作线行（非伙伴派发）的电脑端会话。
  ///
  /// 生产环境多人格并行时只由首条回收链开启，避免多条链同时重复扫同一批历史会话。
  final bool includeUnmanagedSessions;

  /// 无工作线行且非运行中的电脑端会话陈旧阈值：超过该时长未更新时跳过探测，
  /// 一旦其 updatedAt 刷新进窗口内或切回运行态会自动恢复扫描。
  final Duration? unmanagedIdleCutoff;

  /// 无工作线行且首次建游标（`savedCursor == null`）时的最大回扫页数上限。
  ///
  /// 首次只取有限页数。更老的区间由后续回扫接续，预算耗尽不能证明已经到达起点。
  final int? unmanagedInitialMaxPages;

  /// 累计计数器（诊断快照与「还在不在偷跑流量」的判据）。
  final ReportTrafficCounters counters = ReportTrafficCounters();

  /// 诊断快照里这条链的标签（reportFeed.<label>），只用于区分实例，不含会话 id。
  final String label;

  /// 这条链的流量计数快照（给诊断页 / 诊断文本用）。
  ///
  /// 只放**计数**：会话数、字节数、命中/合并/退避次数。不含会话 id、不含正文。
  Map<String, Object?> trafficSnapshot() => <String, Object?>{
    ...counters.snapshot(),
    'label': label,
    'backingOff': _backoff.backingOffCount,
    'maxProbesPerTick': maxProbesPerTick,
    'maxBytesPerTick': maxBytesPerTick,
  };

  /// 本拍的轮转起点：上一拍从哪开始扫，这一拍接着往后轮，保证不饿死。
  int _rotation = 0;

  /// 唤醒基线（键为 assignmentId）。**不持久化**，见 [ReportWakeState] 注释。
  final Map<String, ReportWakeState> _wakeStates = <String, ReportWakeState>{};

  /// 已验证为空（tail == 0 且无游标）的会话集合，避免 5 秒拍空扫 history。
  final Set<String> _emptyZeroTailSessions = <String>{};

  /// 已见尾页但仍有区间未补齐，即使任务已经结束也需要继续回扫。
  final Set<String> _backlogSessions = <String>{};
  final _legacyPreviewUntil = <String, DateTime>{};

  /// 无工作线且已空闲会话的末次已扫 updatedAt，避免静止历史会话每 5 秒重问 tailSeq。
  final Map<String, DateTime> _idleProbedUpdatedAt = <String, DateTime>{};

  /// 本轮使用的同步间隔：drain() 开头读一次，整轮共用（热改下一拍生效）。
  Duration _syncInterval = const Duration(
    minutes: kPartnerProgressSyncIntervalDefaultMinutes,
  );

  /// 读本轮同步间隔。注入口优先；否则读盘，读不到（无盘 / 未设过 / 越界）回落
  /// 默认档位。下限夹到 1 分钟，避免盘上出现 0 导致「每条都唤醒」。
  Future<Duration> _resolveSyncInterval() async {
    int minutes;
    final int Function()? injected = progressSyncMinutes;
    if (injected != null) {
      minutes = injected();
    } else {
      int? stored;
      try {
        stored = await PartnerProgressCadenceStore()
            .readProgressSyncIntervalMinutes();
      } catch (error) {
        // 盘读不出来不该让整轮回收失败：报告照收，节奏走默认档。
        AppLogger.instance.w(
          '报告同步间隔读取失败 kind=${error.runtimeType}',
          tag: LogTag.worker,
        );
      }
      minutes = stored ?? kPartnerProgressSyncIntervalDefaultMinutes;
    }
    if (minutes < 1) minutes = 1;
    return Duration(minutes: minutes);
  }

  /// 回收一轮。**不抛**：单个会话的失败不该让整轮停下，更不该阻塞启动。
  ///
  /// 当 [targetSessionIds] 非空时（如 `partner.sync` 精确下发 `lastReportSeq` 变更表），
  /// 跳过全库探针扫描，仅定向拉取命中会话的增量报告与交付物。
  Future<List<IngestResult>> drain({Set<String>? targetSessionIds}) async {
    final Stopwatch sw = Stopwatch()..start();
    final List<IngestResult> results = <IngestResult>[];
    final source = _ReportSource(this);
    if (!source.current) return results;
    if (_lastHost != source.hostId ||
        _lastGeneration != source.generation ||
        !identical(_lastConnection, source.connection)) {
      _emptyZeroTailSessions.clear();
      _idleProbedUpdatedAt.clear();
      _backlogSessions.clear();
      _legacyPreviewUntil.clear();
      _wakeStates.clear();
      _backoff.clear();
      probeCache._lastFullRefreshAt = null;
      probeCache._snapshot = const {};
      _lastHost = source.hostId;
      _lastGeneration = source.generation;
      _lastConnection = source.connection;
    }
    // 间隔一轮读一次：改完下一拍生效（热改口径），整轮口径统一。
    _syncInterval = await _resolveSyncInterval();

    final Set<String>? explicitTargets =
        targetSessionIds != null && targetSessionIds.isNotEmpty
        ? <String>{
            for (final String id in targetSessionIds)
              if (id.trim().isNotEmpty) id.trim(),
          }
        : null;

    // 先做本地单表查询：若本链不扫非工作线会话且本库内该人格无未归档工作线，
    // 直接零网络返回，省掉多人格每 5 秒重复拉取并解析上千条电脑会话清单的开销。
    Set<String> activeSessionIds = const <String>{};
    List<WorkerAssignmentRow> allRows = const <WorkerAssignmentRow>[];
    Map<String, WorkerAssignmentRow>? rowsBySession;
    try {
      // 启动对账和常驻回收各有实例。启动对账可能刚在另一实例写下缺页。
      if (explicitTargets == null) {
        final pending = await _ReportCoverage.pending(store, source.hostId);
        if (!source.current) return results;
        _backlogSessions
          ..clear()
          ..addAll(pending);
      }
      allRows = await store.db.select(store.db.workerAssignments).get();
      rowsBySession = <String, WorkerAssignmentRow>{
        for (final WorkerAssignmentRow r in allRows) r.sessionId: r,
      };
      activeSessionIds = <String>{
        for (final WorkerAssignmentRow r in allRows)
          if (r.kind != 'local' && r.activity == 'working') r.sessionId,
      };
      if (explicitTargets == null && !includeUnmanagedSessions) {
        final bool hasScopedWorkline = allRows.any(
          (WorkerAssignmentRow r) =>
              r.kind != 'local' &&
              r.archivedAt == null &&
              (personaScope == null || r.personaKey == personaScope),
        );
        if (!hasScopedWorkline) {
          counters.ticks++;
          sw.stop();
          return results;
        }
      }
    } catch (error) {
      AppLogger.instance.w(
        '报告回收失败 stage=working-sessions '
        '${AppLogger.summarizeError(error, code: hostErrorCodeOf(error) ?? 'working-sessions')}',
        tag: LogTag.worker,
      );
      try {
        activeSessionIds = await store.workingSessionIds();
      } catch (_) {}
    }

    Set<String> sessionIds;
    Map<String, StartupSessionProbe> probesBySession =
        const <String, StartupSessionProbe>{};
    probeTickStats
      ..fullPulls = 0
      ..cacheHits = 0;
    if (explicitTargets != null && explicitTargets.isNotEmpty) {
      sessionIds = explicitTargets;
      for (final String sid in explicitTargets) {
        _idleProbedUpdatedAt.remove(sid);
      }
    } else {
      // P0-1：5 秒拍只定向看活跃工作线与近期变更会话；其余会话一律走缓存快照。
      final DateTime recentSinceAt = _clock().subtract(
        const Duration(seconds: 60),
      );
      final String recentSince = recentSinceAt.toIso8601String();
      final Set<String> targetedSessionIds = <String>{
        for (final WorkerAssignmentRow r in allRows)
          if (r.kind != 'local' &&
              r.archivedAt == null &&
              ((r.activity == 'working' && r.stopState == 'running') ||
                  r.updatedAt.compareTo(recentSince) >= 0))
            r.sessionId,
      };
      Set<String> probedIds = const <String>{};
      try {
        final Object activeLookup = lookup;
        if (activeLookup is StartupSessionProbeSource) {
          if (probeCache.isRefreshing) {
            probesBySession = Map<String, StartupSessionProbe>.of(
              probeCache.snapshot,
            );
            probeTickStats.cacheHits++;
          } else if (probeCache.needsRefresh) {
            final Stopwatch pullSw = Stopwatch()..start();
            try {
              probeCache.beginRefresh();
              final List<StartupSessionProbe> probes = await activeLookup
                  .listSessionProbes();
              pullSw.stop();
              if (!source.current) {
                probeCache.failRefresh();
                return results;
              }
              probeCache.write(probes, elapsed: pullSw.elapsed);
              probeTickStats.fullPulls++;
            } catch (_) {
              pullSw.stop();
              probeCache.failRefresh();
              rethrow;
            }
            probesBySession = Map<String, StartupSessionProbe>.of(
              probeCache.snapshot,
            );
          } else {
            probesBySession = Map<String, StartupSessionProbe>.of(
              probeCache.snapshot,
            );
            probeTickStats.cacheHits++;
          }
          probedIds = probesBySession.keys.toSet();
          sessionIds = <String>{...probesBySession.keys, ...targetedSessionIds};
          for (final String id in targetedSessionIds) {
            probesBySession.putIfAbsent(
              id,
              () => StartupSessionProbe(
                sessionId: id,
                updatedAt: recentSinceAt,
                running: true,
                blank: false,
              ),
            );
          }
          if (probedIds.isEmpty) {
            sessionIds = await lookup.listSessionIds();
          }
          final HostSessionViewSource? view = _sessionView;
          if (view != null) {
            probesBySession = <String, StartupSessionProbe>{
              for (final MapEntry<String, StartupSessionProbe> entry
                  in probesBySession.entries)
                entry.key: _applySessionView(entry.value, view),
            };
          }
        } else {
          sessionIds = await lookup.listSessionIds();
        }
      } catch (error) {
        AppLogger.instance.w(
          '报告回收失败 stage=list ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error) ?? 'session-list')}',
          tag: LogTag.worker,
        );
        return results;
      }
    }

    // ---- 3. 按预算调度（每拍只扫一部分会话，其余顺延）----
    //
    // ## 为什么要轮转
    //
    // 在册会话可达 1799 个，一拍扫完既超预算也超时。候选表按「需要探的会话」
    // 排好之后，从上一拍的起点接着往后取 `maxProbesPerTick` 个：被顺延的会话
    // 在后续拍里一定排到前面，不会被「总是同一批活跃会话」饿死。
    // 有派活行且还在干的会话排最前：预算再紧，本拍也要先看它们（报告随时到）。
    final List<String> candidates = _orderedCandidates(
      explicitTargets == null
          ? {...sessionIds, ..._backlogSessions}
          : sessionIds,
      probesBySession,
      activeSessionIds,
    );
    budget.beginTick();
    counters.ticks++;
    final int total = candidates.length;
    if (total == 0) {
      sw.stop();
      _logDrain(results, sw, total);
      return results;
    }
    final int start = _rotation % total;
    int visited = 0;
    int deferred = 0;
    // 两个上限都要看：探会话次数用完、或下载字节用完，这一拍就收手，
    // 剩下的会话顺延到下一拍（_rotation 已经记下从哪儿接着扫）。
    while (visited < total && budget.canProbeSession && budget.canDownload) {
      final String sessionId = candidates[(start + visited) % total];
      visited++;
      WorkerAssignmentRow? row;
      if (rowsBySession != null) {
        row = rowsBySession[sessionId];
      } else {
        try {
          row = await store.findBySessionId(sessionId);
        } catch (error) {
          AppLogger.instance.w(
            '报告回收失败 stage=lookup-row session=$sessionId '
            'kind=${error.runtimeType}',
            tag: LogTag.worker,
          );
          continue;
        }
      }
      final StartupSessionProbe? probe = probesBySession[sessionId];
      final bool hasActiveRow = row != null && row.activity == 'working';
      final bool isExplicitTarget =
          explicitTargets != null && explicitTargets.contains(sessionId);
      if (isExplicitTarget) {
        if (row != null &&
            personaScope != null &&
            row.personaKey != personaScope) {
          counters.skippedSessions++;
          continue;
        }
      } else if (!_shouldProbe(sessionId, probe, row, hasActiveRow)) {
        counters.skippedSessions++;
        continue;
      }
      // 真正决定探测前再读一次最新行，防止本拍前半段异步等待期间工作线状态已变化。
      if (rowsBySession != null) {
        try {
          row = await store.findBySessionId(sessionId);
        } catch (_) {}
      }
      if (!source.current) break;
      if (!source.accepts(row)) {
        counters.skippedSessions++;
        continue;
      }
      // 没有工作线行的会话也照常回扫：报告落 host_session_reports，
      // 但不碰工作线 / ask / 投递（02 §2.8.6 的无行报告回收）。
      budget.recordSessionProbe();
      counters.probedSessions++;
      budget.enterSession();
      try {
        final List<IngestResult> sessionResults = await _drainSession(
          sessionId,
          row,
          source,
        );
        results.addAll(sessionResults);
        // 不可达不是成功：_drainSession 已经在里面记过退避，这里再记一次成功
        // 会把刚写下的退避立刻清掉，坏会话又回到每拍重撞（实测 1089 个会话
        // 每 5 秒抛一次 DshRemoteException，全是这么来的）。
        final bool unreachable = sessionResults.any(
          (IngestResult r) => r.code == IngestCodes.unreachable,
        );
        // 不可达不清成功退避：否则刚写下的退避立刻被抹掉，坏会话又回到每拍重撞。
        if (!unreachable) {
          _backoff.recordSuccess(sessionId);
        }
        // 即使历史已终态会话当前不可达，只要其 updatedAt 未变且非 active，
        // 也记住已巡检时刻，避免每 5s 重复全量重扫同一条静止会话；一旦有新
        // 活动 updatedAt 变化或状态切回 running 就会自动重扫。
        if (probe != null && !probe.running && !hasActiveRow) {
          _idleProbedUpdatedAt[sessionId] = probe.updatedAt;
        } else {
          _idleProbedUpdatedAt.remove(sessionId);
        }
      } catch (error) {
        _idleProbedUpdatedAt.remove(sessionId);
        AppLogger.instance.w(
          '报告回收失败 session=$sessionId kind=${error.runtimeType}',
          tag: LogTag.worker,
        );
      } finally {
        budget.leaveSession();
      }
    }
    // 还有没轮到的会话：记一笔顺延，下一拍从 `start + visited` 接着扫。
    if (total - visited > 0) {
      deferred = total - visited;
      counters.budgetDeferred += deferred;
    }
    _rotation = total == 0 ? 0 : (start + visited) % total;
    if (deferred > 0) {
      AppLogger.instance.i(
        '报告回收顺延 sessions=$deferred budgetSessions=${budget.sessionsThisTick} '
        'budgetBytes=${budget.bytesThisTick}',
        tag: LogTag.worker,
      );
    }

    sw.stop();
    probeTickStats
      ..probed = budget.sessionsThisTick
      ..elapsedMs = sw.elapsedMilliseconds;
    // 附加可观测性（不是验收项）：把全量次数 / 缓存命中 / 本拍探数 / 耗时
    // 汇总成一条，现场一旦又出现每分钟几十 MiB，就能一眼看出是不是缓存失效。
    AppLogger.instance.i(
      '报告回收探针统计 fullPulls=${probeTickStats.fullPulls} '
      'cacheHits=${probeTickStats.cacheHits} probed=${probeTickStats.probed} '
      'ms=${probeTickStats.elapsedMs}',
      tag: LogTag.worker,
    );
    _logDrain(results, sw, total);
    return results;
  }

  /// 本轮的统一日志出口（成功与「只有耗时」两种情况）。
  void _logDrain(List<IngestResult> results, Stopwatch sw, int candidates) {
    if (results.isNotEmpty) {
      final int written = results
          .where((IngestResult r) => r.code == IngestCodes.written)
          .length;
      AppLogger.instance.i(
        '报告回收 count=${results.length} written=$written '
        'ms=${sw.elapsedMilliseconds} codes=${_codeHistogram(results)}',
        tag: LogTag.worker,
      );
    } else if (sw.elapsedMilliseconds > 250) {
      AppLogger.instance.i(
        '报告回收耗时较长 ms=${sw.elapsedMilliseconds} sessions=$candidates',
        tag: LogTag.worker,
      );
    }
  }

  /// 用观察器已有的宿主视图修正缓存探针的运行态。
  ///
  /// 视图说没观测到（null）时**不改缓存**，宁可多扫一拍也不猜「没在跑」。
  StartupSessionProbe _applySessionView(
    StartupSessionProbe probe,
    HostSessionViewSource view,
  ) {
    final bool? running = view.runningOf(probe.sessionId);
    if (running == null || running == probe.running) return probe;
    return StartupSessionProbe(
      sessionId: probe.sessionId,
      updatedAt: probe.updatedAt,
      running: running,
      blank: probe.blank,
    );
  }

  /// 候选会话的**顺序**：先按「必须探」的程度排，再按会话 id 兜底成确定顺序。
  ///
  /// ## 排序口径
  ///
  /// 1. 有工作线行且在跑（`working`）——报告最可能刚产生；
  /// 2. 探针说正在跑——同理；
  /// 3. 其余（静止 / 探针缺失）——**不是不探**，是排后面，轮转时照样轮到。
  ///
  /// 同档内按 id 排序而不是按清单给的顺序：`listSessionProbes` 的顺序由宿主
  /// 决定，每次可能不同；不固定顺序的话轮转游标会跳来跳去，饿死判定就不可
  /// 复现（测试也就写不出来了）。
  List<String> _orderedCandidates(
    Set<String> sessionIds,
    Map<String, StartupSessionProbe> probesBySession,
    Set<String> activeSessionIds,
  ) {
    final List<String> sorted = sessionIds.toList()..sort();
    final List<String> hot = <String>[];
    final List<String> warm = <String>[];
    final List<String> cold = <String>[];
    for (final String sessionId in sorted) {
      final StartupSessionProbe? probe = probesBySession[sessionId];
      // 正在干活的会话永远排最前：预算再紧，本拍也要先看它（报告随时到）。
      if ((probe != null && probe.running) ||
          activeSessionIds.contains(sessionId)) {
        hot.add(sessionId);
      } else if (probe != null && !probe.blank) {
        warm.add(sessionId);
      } else {
        cold.add(sessionId);
      }
    }
    return <String>[...hot, ...warm, ...cold];
  }

  /// 这一拍要不要探这个会话（**变化触发**，静止会话跳过）。
  ///
  /// ## 判据（按顺序，命中即返回）
  ///
  /// 1. 人格不匹配（[personaScope] 非空且行的 persona 不同）→ 不探；
  /// 2. 静止会话的 `updatedAt` 变了 → 探（先于退避：真在长新内容的会话不该
  ///    被上一拍的失败按住）；
  /// 3. 退避中的会话 → 不探（等退避到期）。**这一条必须排在所有「该探」的
  ///    早退判定之前**：探不通的会话多半带着活动行，若排在活动行判定之后，
  ///    它们每拍都会重撞远端；
  /// 4. 行在跑（`activity == 'working'`）→ **必须探**：报告随时可能到；
  /// 5. 探针说正在跑 → 必须探；
  /// 6. 探针缺失（`probe == null`）→ **按变化触发探**：旧代码在这里一律探，
  ///    正是 1089 个会话每 5 秒全扫的来源。这里改成只在「本轮还没成功探过它，
  ///    或者离上次成功探它已经超过一个同步间隔」时才探；
  /// 7. 探针说没在跑：`updatedAt` 变了才探（第 2 条已覆盖），空会话且无行直接跳过。
  bool _shouldProbe(
    String sessionId,
    StartupSessionProbe? probe,
    WorkerAssignmentRow? row,
    bool hasActiveRow,
  ) {
    if (personaScope != null && row != null && row.personaKey != personaScope) {
      return false;
    }
    if (!includeUnmanagedSessions && row == null) {
      return false;
    }
    if (unmanagedIdleCutoff != null &&
        row == null &&
        probe != null &&
        !probe.running &&
        !_backlogSessions.contains(sessionId)) {
      if (_clock().difference(probe.updatedAt) > unmanagedIdleCutoff!) {
        _idleProbedUpdatedAt[sessionId] = probe.updatedAt;
        return false;
      }
    }
    // 静止会话的 updatedAt 一变就放行一次，**先于退避**。
    //
    // 这一条不是给「探不通」的会话开的后门：[_idleProbedUpdatedAt] 只在
    // 「探针说没在跑、也没有活动行」时才写（见 drain 里那段），带活动行的
    // 会话每拍都会被清掉，所以靠这条绕过退避的必然是**真在长新内容的静止
    // 会话**——它们本来就该立刻重扫，压住反而会漏报。探不通的会话 updatedAt
    // 不动，下一拍照样被退避按住。
    if (probe != null) {
      final DateTime? lastProbedAt = _idleProbedUpdatedAt[sessionId];
      if (lastProbedAt != null && lastProbedAt != probe.updatedAt) {
        return true;
      }
    }
    // 退避必须先于下面所有「该探」的早退判定。
    //
    // 2026-12-01 报障取证：宿主侧有 1799 个在册会话，其中十来个永远探不通
    // （远端异常）。它们带着活动行，走到下面 hasActiveRow 就直接 return true，
    // 退避判定根本没机会执行——于是每拍都重新撞一遍远端，单拍耗时 6.5 秒、
    // 每 5 秒一拍，界面跟着发滞。
    //
    // 健康会话不会记失败，isEligible 恒为真，把退避提前不影响它们的时效；
    // 只有真探不通的会话才被按住。
    final deferredUntil = _legacyPreviewUntil[sessionId];
    if (deferredUntil != null &&
        row == null &&
        probe?.running != true &&
        _clock().isBefore(deferredUntil)) {
      return false;
    }
    _legacyPreviewUntil.remove(sessionId);
    if (!_backoff.isEligible(sessionId, counters.ticks)) {
      counters.backoffSkipped++;
      return false;
    }
    if (hasActiveRow || _backlogSessions.contains(sessionId)) return true;
    if (probe != null && probe.running) return true;
    if (probe != null) {
      if (probe.blank && row == null) return false;
      // 探得通的会话走到这里时退避恒放行（recordSuccess 会把失败计数清零），
      // 所以 updatedAt 一变就能立刻重探（第 2 条已先放过一次）；探不通的会话
      // 已在上面被退避按住，不存在「新内容被旧退避压住」的情况。
      final DateTime? lastProbedAt = _idleProbedUpdatedAt[sessionId];
      if (lastProbedAt != null) {
        return lastProbedAt != probe.updatedAt;
      }
    }
    if (probe == null) {
      // 探针缺失：没有 updatedAt 可比，退化成「按同步间隔轮询」。
      final DateTime? lastProbedAt = _idleProbedUpdatedAt[sessionId];
      if (lastProbedAt == null) return true;
      final DateTime now = _clock();
      return now.difference(lastProbedAt) >= _syncInterval;
    }
    return true;
  }

  /// 一个会话的回扫。**纯编排**：翻页 → 逐条解析 → 判归属 → 落库 → 推游标。
  Future<List<IngestResult>> _drainSession(
    String sessionId,
    WorkerAssignmentRow? row,
    _ReportSource source,
  ) async {
    if (!await source.matches(sessionId, row)) {
      return [
        IngestResult(
          entryId: 'session:$sessionId',
          code: IngestCodes.ownerMismatch,
          assignmentId: row?.id,
        ),
      ];
    }
    final window = await _ReportCoverage.load(store, source, sessionId);
    final savedCursor = window.bootstrap ? null : window.cursor;
    final cursor = window.cursor;
    final collected = <int, SessionLogEvent>{};
    int pages = 0;
    int oldestScanned = 0;
    int? beforeSeq = window.before;
    bool reachedStart = false;
    bool lastPageShort = false;
    bool lastPageReceived = false;
    IngestResult? unreachable;

    // 上界只取真实投影。重启后已有倒翻范围只恢复原来的 throughSeq。
    int? tail;
    Object? tailError;
    try {
      tail = await lookup.tailSeq(sessionId);
    } catch (error) {
      // 端口约定不抛；万一抛了，语义与「取不到」相同，别让它冒成翻页失败。
      // 但宿主码要留住：只有 runtimeType 的日志事后定不了因。
      tailError = error;
      tail = null;
    }
    if (tail == null) {
      counters.unreachable++;
      _backoff.recordFailure(sessionId, counters.ticks);
      final String? hostCode = tailError == null
          ? null
          : hostErrorCodeOf(tailError);
      AppLogger.instance.w(
        '报告回收不可达 session=$sessionId lastSeq=$oldestScanned '
        '${AppLogger.summarizeError(tailError, code: hostCode ?? 'tail-unknown')}',
        tag: LogTag.worker,
      );
      return <IngestResult>[
        IngestResult(
          entryId: 'session:$sessionId',
          code: IngestCodes.unreachable,
          assignmentId: row?.id,
          detail: 'session=$sessionId lastSeq=$oldestScanned',
        ),
      ];
    }

    if (!source.current) return const [];
    if (window.incomplete && tail < window.through!) {
      // 尾号回退不能证明旧区间消失，也不能拿越界值访问新的会话投影。
      counters.unreachable++;
      _backoff.recordFailure(sessionId, counters.ticks);
      return [
        IngestResult(
          entryId: 'session:$sessionId',
          code: IngestCodes.unreachable,
          assignmentId: row?.id,
        ),
      ];
    }
    if (savedCursor != null && tail <= savedCursor && !window.incomplete) {
      _backlogSessions.remove(sessionId);
      return const [];
    }
    if (savedCursor == null &&
        tail <= 0 &&
        _emptyZeroTailSessions.contains(sessionId)) {
      return const [];
    }
    if (tail > 0) _emptyZeroTailSessions.remove(sessionId);
    final observedTail = tail;
    final through = window.through ?? observedTail;
    final bool unmanagedInitialScan =
        row == null &&
        savedCursor == null &&
        !window.incomplete &&
        unmanagedInitialMaxPages != null &&
        unmanagedInitialMaxPages! > 0;
    final int effectiveMaxPages =
        unmanagedInitialScan && unmanagedInitialMaxPages! < maxPages
        ? unmanagedInitialMaxPages!
        : maxPages;

    window.through = through;
    while (pages < effectiveMaxPages && budget.canDownload && source.current) {
      final HistoryPage page;
      try {
        page = await lookup.page(
          sessionId,
          throughSeq: through,
          beforeSeq: beforeSeq,
          maxMessages: pageSize,
        );
      } catch (error) {
        counters.unreachable++;
        _backoff.recordFailure(sessionId, counters.ticks);
        AppLogger.instance.w(
          '报告回收不可达 session=$sessionId lastSeq=$oldestScanned '
          '${AppLogger.summarizeError(error, code: hostErrorCodeOf(error) ?? 'report-page-unreachable')}',
          tag: LogTag.worker,
        );
        unreachable = IngestResult(
          entryId: 'session:$sessionId',
          code: IngestCodes.unreachable,
          assignmentId: row?.id,
          detail: 'session=$sessionId lastSeq=$oldestScanned',
        );
        break;
      }
      pages++;
      // 宿主可能忽略条数限制，必须按实际下载的事件计入共享预算。
      final int pageBytes = estimatePayloadBytes(
        page.events
            .map(
              (SessionLogEvent e) => <String, Object?>{
                'seq': e.seq,
                'time': e.time.millisecondsSinceEpoch,
                'type': e.type,
                'data': e.data,
              },
            )
            .toList(),
      );
      budget.recordDownload(pageBytes);
      counters.downloadedBytes += pageBytes;
      counters.downloadedPages++;
      if (!source.current) return const [];
      // 只认原事件位置。工具结果的 sourceEventSeqs 可能只是引用，不能替代所指的报告。
      final upper = beforeSeq == null ? through : beforeSeq - 1;
      final received = <int>[];
      for (final event in page.events) {
        if (event.seq <= cursor || event.seq > upper) continue;
        if (window.includes(event.seq)) continue;
        collected.putIfAbsent(event.seq, () => event);
        received.add(event.seq);
      }
      // 仅首次建档允许以短页确定可见历史的起点。已有游标时，短页本身不能填平缺口。
      final short = page.events.length < pageSize;
      lastPageShort = short;
      lastPageReceived = received.isNotEmpty;
      // 一页可因上游截断而不足 pageSize。已知还有更早记录时，空页
      // 也只表示本轮没有进展，重开后仍需从同一个下沿往前取。
      if (window.bootstrap && (received.isNotEmpty || page.hasMore)) {
        window.expectsOlder =
            page.hasMore ||
            (!short &&
                unmanagedInitialScan &&
                (pages >= effectiveMaxPages || !budget.canDownload));
      }
      reachedStart =
          window.bootstrap &&
          short &&
          !page.hasMore &&
          (received.isNotEmpty ||
              (page.events.isEmpty && !window.expectsOlder));
      window.add(received, reachedStart: reachedStart);
      if (page.events.isEmpty && tail <= 0) {
        _emptyZeroTailSessions.add(sessionId);
      }
      if (received.isNotEmpty) {
        oldestScanned = received.reduce((a, b) => a < b ? a : b);
      }
      if (!window.incomplete ||
          short ||
          received.isEmpty ||
          window.before == beforeSeq ||
          window.before == null) {
        break;
      }
      beforeSeq = window.before;
    }

    if (unreachable != null && collected.isEmpty) return [unreachable];
    if (!source.current || pages == 0) return const [];
    final events = collected.values.toList()
      ..sort((a, b) => a.seq.compareTo(b.seq));
    final results = <IngestResult>[];
    final afterCommit = <Future<void> Function()>[];
    final beforeWake = _wakeStates[row?.id];
    var deferLegacyPreview = false;
    // 网络访问始终在事务外。并发回收同一批时，第二个写者重新读取已覆盖的位置。
    try {
      await store.db.transaction(() async {
        if (!await source.matches(sessionId, row)) {
          throw const _ReportSourceChanged();
        }
        final latest = await _ReportCoverage.load(store, source, sessionId);
        if (latest.cursor >= observedTail && !latest.incomplete) return;
        if (latest.through == null || through > latest.through!) {
          latest.through = through;
        }
        if (latest.bootstrap && source.hostId != null) {
          await _restoreReportBoundary(sessionId, row, events, latest);
        }
        for (final event in events) {
          if (latest.includes(event.seq)) continue;
          if (!source.current) throw const _ReportSourceChanged();
          final result = await _ingestEvent(
            sessionId,
            row,
            event,
            source,
            afterCommit,
            historical: event.seq < latest.latestReport,
          );
          if (result != null) {
            results.add(result);
            if (result.persisted) latest.latestReport = event.seq;
          }
        }
        if (latest.before == null ||
            (oldestScanned > 0 && oldestScanned < latest.before!)) {
          latest.expectsOlder = window.expectsOlder;
        }
        latest.add(collected.keys, reachedStart: reachedStart);
        // 补齐上一段时，尾号可能已经推进。新一段也要随本次事务持久化，
        // 否则进程在下一拍前退出，静止会话就可能再也不被探测。
        if (!latest.incomplete && latest.cursor < observedTail) {
          latest.through = observedTail;
        }
        deferLegacyPreview =
            source.hostId == null &&
            unmanagedInitialScan &&
            latest.bootstrap &&
            latest.incomplete &&
            latest.latestReport == 0 &&
            latest.spans.length == 1 &&
            latest.spans.single.end == through &&
            latest.spans.single.start ==
                through - effectiveMaxPages * pageSize + 1;
        await latest.save(
          this,
          legacyPreview: deferLegacyPreview,
          legacyShort:
              source.hostId == null && lastPageShort && lastPageReceived,
          legacyWindow:
              source.hostId == null &&
              savedCursor == null &&
              pages == maxPages &&
              budget.canDownload &&
              latest.latestReport == 0,
        );
        if (!await source.matches(sessionId, row)) {
          throw const _ReportSourceChanged();
        }
        if (latest.incomplete || latest.cursor < observedTail) {
          _backlogSessions.add(sessionId);
          if (deferLegacyPreview) return;
          results.add(
            IngestResult(
              entryId: 'session:$sessionId',
              code: IngestCodes.backlog,
              assignmentId: row?.id,
              detail:
                  'session=$sessionId pages=$pages cursor=${latest.cursor} '
                  'before=${latest.before} through=${latest.through}',
            ),
          );
        } else {
          _backlogSessions.remove(sessionId);
        }
      });
    } catch (error) {
      if (row != null) {
        if (beforeWake == null) {
          _wakeStates.remove(row.id);
        } else {
          _wakeStates[row.id] = beforeWake;
        }
      }
      if (error is _ReportSourceChanged) return const [];
      rethrow;
    }
    if (!source.current) return const [];
    if (deferLegacyPreview) {
      _legacyPreviewUntil[sessionId] = _clock().add(_syncInterval);
    }
    for (final notify in afterCommit) {
      await notify();
    }
    if (unreachable != null) results.add(unreachable);
    return results;
  }

  /// 一条事件 → 至多一条结果。**非报告事件返回 null**（跳过，但游标越过它）。
  Future<IngestResult?> _ingestEvent(
    String sessionId,
    WorkerAssignmentRow? row,
    SessionLogEvent event,
    _ReportSource source,
    List<Future<void> Function()> afterCommit, {
    required bool historical,
  }) async {
    if (isPresentedDeliverableEvent(event)) {
      await _acceptMaterials(
        sessionId,
        row,
        event,
        source,
        afterCommit,
        historical,
      );
      return null;
    }
    final _ReportEventShape? shape = _shapeOf(event);
    if (shape == null) return null;
    if (!kProgressReportToolNames.contains(shape.name)) return null;

    final String entryId = '$sessionId@${event.seq}';

    // 普通调用认 callId；PTC 先认 subCallId，旧宿主缺失时记录回退。
    final bool isPtc = event.type == ptcDispatchEventType;
    final String key = isPtc
        ? (shape.subCallId.isNotEmpty ? shape.subCallId : shape.callId)
        : shape.callId;
    final String? keyNote = (isPtc && shape.subCallId.isEmpty)
        ? 'subCallId 缺失，退回 callId'
        : null;
    if (key.trim().isEmpty) {
      // 没有幂等键就没法保证「同一次调用只落一行」，按解不出处理：不猜归属、
      // 不重试，游标照常越过。
      return IngestResult(
        entryId: entryId,
        code: IngestCodes.unparsableReport,
        assignmentId: row?.id,
        detail: 'seq=${event.seq} 幂等键缺失',
      );
    }

    // 普通调用给原始 JSON，PTC 也可能直接给解析后的对象。
    Object? decoded;
    final Object? rawArguments = shape.arguments;
    if (rawArguments is String) {
      try {
        decoded = jsonDecode(rawArguments);
      } catch (_) {
        decoded = null;
      }
    } else if (rawArguments is Map) {
      decoded = rawArguments;
    }
    if (decoded is! Map) {
      // 解不出就**不猜归属**：原始 seq 与幂等键进 detail，游标照常越过。
      return IngestResult(
        entryId: entryId,
        code: IngestCodes.unparsableReport,
        assignmentId: row?.id,
        detail: _detailOf(event.seq, shape, key, keyNote),
      );
    }
    final Map<String, Object?> arguments = <String, Object?>{
      for (final MapEntry<Object?, Object?> e in decoded.entries)
        '${e.key}': e.value,
    };

    // ---- 3. 参数校验（复用 `report_tool.dart`，不写第二份）----
    final ReportValidation validation = WorkerReportCodec.parse(arguments);
    if (!validation.ok) {
      return IngestResult(
        entryId: entryId,
        code: IngestCodes.rejected,
        assignmentId: row?.id,
        detail: validation.error,
      );
    }

    // ---- 4. 超长正文**截断**（不落盘，§2.5.5）----
    WorkerReport report = validation.report!;
    if (WorkerReportCodec.needsSpill(report.summary)) {
      final int fullBytes = utf8.encode(report.summary).length;
      // 必须走 copyWith：手写构造会把 plan / next / blocker / reportedAt 静默
      // 丢成 null，而这条路径只有超长报告才走到。
      report = report.copyWith(
        summary: WorkerReportCodec.truncate(report.summary),
      );
      // 只记日志、不进结果：同一次回收已经有一条结果了，再加一条截断结果
      // 会让「一次报告 = 一条结果」这条不变量失效。
      AppLogger.instance.i(
        '报告截断 session=$sessionId seq=${event.seq} '
        'code=${IngestCodes.truncated} bytes=$fullBytes',
        tag: LogTag.worker,
      );
    }
    // 时间戳一律用事件原始时间重建：模型自报的 reported_at 只做容错解析，
    // 排序与唤醒节流都以事件流为准。断网补回时它就是历史时间，不按本机时钟。
    report = report.copyWith(reportedAt: event.time);

    // 保留空白摘要对应的状态变化，摘要哈希与空串一致。
    final String summaryText = report.summary.trim().isEmpty
        ? ''
        : report.summary;

    // 没有工作线行：报告仍要落宿主会话报告总账，但绝不借工作线归属去写
    // worker_assignments / asks / delivery。这里的 call_id 是幂等键，同一份
    // 报告重放只会 insertOrIgnore，不覆盖 ingestedAt。
    final String? assignmentId = row?.id;
    if (assignmentId == null) {
      final HostSessionMirrorStore mirrorStore = HostSessionMirrorStore(
        db: store.db,
        clock: _clock,
      );
      final storedKey = await _unusedCallId(sessionId, source, key);
      if (storedKey == null) return null;
      final HostSessionMirrorRow? mirror = await mirrorStore.mirrorOf(
        sessionId,
      );
      final HostSessionReportRow? previousReport = await mirrorStore
          .latestReportForSession(sessionId);
      final WorkpadSnapshot previousWorkpad = previousReport == null
          ? WorkpadSnapshot.empty
          : HostSessionMirrorStore.decodeWorkpadJson(previousReport.planJson);
      final WorkpadSnapshot mergedWorkpad = report.applyWorkpadTo(
        previousWorkpad,
      );
      final List<ProofItem> previousProof = previousReport == null
          ? const <ProofItem>[]
          : HostSessionMirrorStore.decodeProofJson(previousReport.proofJson);
      final List<ProofItem> mergedProof = report.proof == null
          ? previousProof
          : (report.proof!.isEmpty
                ? const <ProofItem>[]
                : ProofItem.mergeProofItems(previousProof, report.proof!));
      final bool effectiveNeedsReview =
          report.needsReview ?? (previousReport?.needsReview == 1);
      final MissionReviewState previousReview = previousReport == null
          ? MissionReviewState.none
          : HostSessionMirrorStore.decodeReviewState(
              previousReport.reviewState,
            );
      final bool isDispatchedChild =
          (mirror?.dispatchedParentId?.trim().isNotEmpty ?? false) ||
          (mirror?.hierarchyDepth ?? 0) > 0;
      final MissionReviewState effectiveReviewState = isDispatchedChild
          ? MissionReviewState.none
          : (report.state == ReportState.completed
                ? (shouldEnterPendingReview(
                        isRemote: true,
                        needsReviewFlag: effectiveNeedsReview,
                        proof: mergedProof,
                        explicitlyRequestedReview: false,
                      )
                      ? MissionReviewState.pendingReview
                      : MissionReviewState.none)
                : (previousReview == MissionReviewState.reworkRequested
                      ? MissionReviewState.reworkRequested
                      : MissionReviewState.none));
      final String planJson = HostSessionMirrorStore.encodePlanAndWorkpadJson(
        plan: report.plan,
        workpad: mergedWorkpad,
      );
      await mirrorStore.insertReport(
        callId: storedKey,
        sessionId: sessionId,
        rootSessionId: mirror?.rootSessionId,
        parentSessionId: mirror?.dispatchedParentId,
        hierarchyDepth: mirror?.hierarchyDepth ?? 0,
        personaKey: personaKey,
        assignmentId: null,
        state: report.state.wire,
        summary: summaryText,
        expectsReply: report.expectsReply,
        planJson: planJson,
        nextText: report.next,
        blocker: report.blocker,
        seq: event.seq,
        reportedAt: (report.reportedAt ?? event.time).toIso8601String(),
        ingestedAt: _clock().toIso8601String(),
        proof: mergedProof,
        needsReview: effectiveNeedsReview,
        reviewState: effectiveReviewState,
        mutedOnBoard: previousReport?.mutedOnBoard == 1,
        linkedTaskId: previousReport?.linkedTaskId,
      );
      if (historical) {
        if (report.proof?.isNotEmpty ?? false) {
          await mirrorStore.updateSessionReportBoardState(
            sessionId: sessionId,
            incomingProof: report.proof,
          );
        }
        return null;
      }
      afterCommit.add(
        () async => PartnerDomainEventBus.shared.emit(
          WorklineUpdatedEvent(
            assignmentId: sessionId,
            activity: report.state == ReportState.completed
                ? 'idle'
                : (report.state == ReportState.failed ? 'error' : 'working'),
            occurredAt: _clock(),
          ),
        ),
      );
      return _rememberPendingDelivery(
        IngestResult(
          entryId: entryId,
          code: IngestCodes.written,
          // **归属就是它自己**：无工作线行的电脑自开会话是顶层根会话。修前这里
          // 给 null，而投递侧按 `ownerSessionId` 判在场——空归属被当成放行，整条
          // 非派发报告链 100% 绕过闸门。给会话自己的 id，闸门才问得到在场。
          ownerSessionId: sessionId,
          reportHostId: source.hostId,
          reportPersonaKey: personaKey,
          persisted: true,
          reportedAt: event.time,
          reportState: report.state.wire,
          summary: summaryText,
          detail: keyNote,
        ),
        source: source,
        sessionId: sessionId,
        seq: event.seq,
        eventKey: key,
        storedCallId: storedKey,
      );
    }

    // ---- 5. 归一化 + 归属判定 ----
    //
    // `ownerSessionId` 只从库里读（`origin_session_id`）；解析不到时回落主对话
    // ——那是唯一全局出口，也是「没有更具体信息时」唯一安全的落点。
    final String ownerSessionId = PartnerSessionIds.ownerSessionFor(
      personaKey: row?.personaKey,
      recordedOrigin: row?.originSessionId,
      fallbackScope: sessionId,
    );
    final ReportPipelineEvent pipelineEvent = ReportPipeline.normalize(
      assignmentId: row!.id,
      ownerSessionId: ownerSessionId,
      report: report,
      occurredAt: event.time,
    );

    // 派活方**从另一个来源取**（进程内登记表），只用于发现矛盾：把
    // ownerSessionId 同时当 dispatcher 会让这一步变成同义反复。
    final String? registered = _dispatcherOf(row.sessionId);
    final ReportRoute route = ReportRouter.route(
      pipelineEvent,
      dispatcherSessionId: registered ?? ownerSessionId,
    );
    if (!route.matchesOwner) {
      return IngestResult(
        entryId: entryId,
        code: IngestCodes.ownerMismatch,
        assignmentId: row.id,
        ownerSessionId: ownerSessionId,
        detail: route.reason,
      );
    }

    // 当前区间与业务行在外层同事务提交。单条报告不能越过早先的缺页。
    final deliveryKey = source.callKey(sessionId, key);
    final repeated = await _alreadyReported(
      row,
      deliveryKey,
      '$sessionId@$key',
    );
    if (repeated) {
      return IngestResult(
        entryId: entryId,
        assignmentId: row.id,
        code: report.state.isTerminal
            ? IngestCodes.duplicateTerminal
            : IngestCodes.written,
      );
    }
    if (historical) {
      await _acceptHistoricalReport(row, report, deliveryKey);
      if (report.proof?.isNotEmpty ?? false) {
        await observeWorkReportProof(
          database: store.db,
          hostId: source.hostId,
          sessionId: sessionId,
          row: row,
          eventRef: '$sessionId@${event.seq}',
          proof: report.proof!,
          rawProof: arguments['proof'],
          historical: true,
          eventTime: event.time,
        );
      }
      return null;
    }
    final ReportWriteResult write = await store.recordReport(
      assignmentId: row.id,
      report: report,
      deliveryId: 'dl-report-$deliveryKey',
      requestId: 'rep-$deliveryKey',
      deliveryMode: 'queue',
    );
    if (!write.persisted) {
      final String? error = write.error;
      // 终态重复上报是**正常拒绝**（`TerminalReportGuard`），单独给码，免得
      // 它和真正的失败混在一个计数里。
      final bool duplicate =
          error != null && error.startsWith('terminal_already');
      final bool missing = error == 'assignment_not_found';
      return IngestResult(
        entryId: entryId,
        code: duplicate
            ? IngestCodes.duplicateTerminal
            : (missing ? IngestCodes.noAssignment : IngestCodes.rejected),
        assignmentId: row.id,
        ownerSessionId: ownerSessionId,
        detail: error,
      );
    }
    if (report.proof?.isNotEmpty ?? false) {
      final observed = await observeWorkReportProof(
        database: store.db,
        hostId: source.hostId,
        sessionId: sessionId,
        row: row,
        eventRef: '$sessionId@${event.seq}',
        proof: report.proof!,
        rawProof: arguments['proof'],
        historical: false,
        eventTime: event.time,
      );
      if (observed > 0) {
        afterCommit.add(() => processPendingWorkDelivery(store.db));
      }
    }
    if (write.autoCompleteLinkedTaskId != null &&
        (onAutoCompleteLinkedTask != null || legacyWorkLinkage != null)) {
      afterCommit.add(() async {
        try {
          final guarded = await legacyWorkLinkage?.completeLinkedTaskIfBound(
            assignmentId: row.id,
            taskId: write.autoCompleteLinkedTaskId!,
            persona: personaKey,
            at: _clock(),
          );
          if (guarded == null) {
            await onAutoCompleteLinkedTask?.call(
              write.autoCompleteLinkedTaskId!,
              row.id,
            );
          }
        } catch (error) {
          AppLogger.instance.w(
            '轻任务直达完成自动勾销清单任务失败 assignment=${row.id} '
            'task=${write.autoCompleteLinkedTaskId} type=${error.runtimeType}',
            tag: LogTag.worker,
          );
        }
      });
    }
    // 终态收口由 recordReport 在同一事务里做（A-1）：completed 置 idle、
    // failed 置 error，并同步 stop_state='stopped' / 释放 continuity_key。
    // 这里不再补一次 setActivity('idle')：它会把 failed 的 error 覆盖回 idle，
    // 还会漏掉停止态与 key，正是「报告到了线还挂着」的旧病根。
    // ---- 7. 唤醒判定（v1.2 进度拐点）----
    //
    // 落库之后再算，且**只认落库成功的那一条**：没落库的报告不该推进基线。
    // now 用事件时间而不是本机时钟——断网补回的五条历史如果按本机 now 判，
    // 每条都瞬间满足间隔，会连叫五次。
    final DateTime occurredAt = report.reportedAt ?? event.time;
    final ReportWakeState? previous = _wakeStates[row.id];
    final bool shouldWake = ReportWakePolicy.decide(
      report: report,
      previous: previous,
      now: occurredAt,
      syncInterval: _syncInterval,
    );
    // 三项基线无条件刷新；lastDoneCount **只在真正唤醒时**前进：否则「完成数
    // 推进但间隔没到」的那条会把它记成已推进，之后同一批进度再也不唤醒。
    final String summaryHash = reportSummaryHash(
      report.state.wire,
      summaryText,
    );
    _wakeStates[row.id] = ReportWakeState(
      hadPlan: report.hasPlan,
      planSignature: ReportWakePolicy.signatureOf(report.plan),
      blockerNonEmpty: (report.blocker ?? '').isNotEmpty,
      lastDoneCount: shouldWake
          ? report.doneCount
          : (previous?.lastDoneCount ?? 0),
      lastWakeAt: shouldWake ? occurredAt : previous?.lastWakeAt,
      lastWakeSummaryHash: shouldWake
          ? summaryHash
          : (previous?.lastWakeSummaryHash ?? ''),
    );
    return _rememberPendingDelivery(
      IngestResult(
        entryId: entryId,
        code: IngestCodes.written,
        assignmentId: row.id,
        ownerSessionId: ownerSessionId,
        reportHostId: source.hostId,
        reportPersonaKey: row.personaKey,
        persisted: true,
        wokeRouter: shouldWake,
        askCreated: write.askCreated,
        reportedAt: occurredAt,
        reportState: report.state.wire,
        summary: summaryText,
        // 幂等键降级（`subCallId` 缺失退回 `callId`）要留痕：正常路径没有
        // detail，落库成功这一条才带。
        detail: keyNote,
      ),
      source: source,
      sessionId: sessionId,
      seq: event.seq,
      eventKey: key,
      storedCallId: null,
    );
  }

  /// 必须在内容写入的同一事务内推进。未连续的区间由 [_ReportCoverage] 单独保存。
  Future<void> _advanceCursor(String sessionId, int seq) async {
    await store.db.customStatement(
      'INSERT INTO report_cursor '
      '(session_id, last_processed_seq, updated_at) VALUES (?, ?, ?) '
      'ON CONFLICT(session_id) DO UPDATE SET '
      'last_processed_seq = MAX('
      'report_cursor.last_processed_seq, excluded.last_processed_seq), '
      'updated_at = excluded.updated_at',
      <Object?>[sessionId, seq, _clock().toIso8601String()],
    );
  }

  static String _codeHistogram(List<IngestResult> results) {
    final Map<String, int> counts = <String, int>{};
    for (final IngestResult r in results) {
      counts[r.code] = (counts[r.code] ?? 0) + 1;
    }
    final List<String> keys = counts.keys.toList()..sort();
    return <String>[for (final String k in keys) '$k:${counts[k]}'].join(',');
  }
}
