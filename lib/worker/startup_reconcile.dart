/// 启动期接线（`02` §2.14 对账 + §2.6.4 报告回收；RW-6/RW-14/RW-24）。
///
/// ## 为什么这个文件存在
///
/// 两件「必须在引擎可用之后做一次」的事，此前**都没有生产调用点**：
///
/// | 事 | 主体 | 原来的调用点 |
/// |---|---|---|
/// | 崩溃对账 | `WorkerAssignmentStore.reconcileOnStartup` | **零** |
/// | 报告回收 | `ReportIngest.drain` | **零**（本包新建） |
///
/// 两者的共同点是**都需要活的 DSH client**（对账要查会话是否存在），所以都
/// 不能放进 `lib/router/`（RW-2 的反向断言：Router 不得 import 引擎层）。它们
/// 也不该散落在 `lib/main.dart` 里——那是装配层，不该知道对账的判据。
///
/// 本文件就是那个装配点：**一个函数、一次调用、两件事**。
///
/// ## 为什么两件事必须一起做、且对账先跑
///
/// 顺序有语义：先对账（把上次崩溃留下的 `working + running` 收场），再回收
/// 报告（把宿主事件流里积压的 `tool/call` 落库）。反过来的话，一条「崩溃前就
/// 已产生、进程没来得及回收」的报告会在对账把行置成 `error` 之后才落库，于是那一行同时
/// 是 `activity=error` 与 `latestReportState=completed`——两个字段分列本身是
/// 对的（`tables.dart` 的类注释），但**对账必须先跑**，否则它会看见一条本该
/// 被报告收场的行还没收场。
///
/// ## 不做什么
///
/// - 不建 client、不建连（那是 `RemoteSessionPort` 的事）；
/// - 不决定要不要重投（`CrashReconciler` 给 `retryable`，重投由 Router 决定）；
/// - 不写库（对账写库在 `reconcileOnStartup` 里，回收写库在 `recordReport` 里）。
///
/// ## 报告从哪来
///
/// **事件流，不读任何 spool 目录**（`02` §2.5.5、`07` §7.10.4）。报告是宿主侧
/// 的一条 `tool/call` 事件，回收就是按 `report_cursor.last_processed_seq` 用
/// `session/page` 往回翻页（§2.5.8）。壳侧不为报告落盘，也没有中间文件要清理。
library;

import 'package:dsh_client/dsh_client.dart';

import '../core/logging/app_logger.dart';
import '../core/partner/persona_keys.dart';
import '../remote/host_link.dart';
import '../remote/host_session_directory.dart' show HostSessionDirectory;
import '../data/db/databases.dart';
import '../data/db/worker_assignment_store.dart';
import '../data/partner_data_layer.dart';
import 'crash_reconcile.dart';
import 'assignment_work_identity.dart';
import 'execution_port.dart';
import 'local_row_reconcile.dart';
import 'report_ingest.dart';
import 'work_legacy_linkage.dart';

/// 一次启动接线的结果。
class StartupReconcileReport {
  const StartupReconcileReport({
    this.reconcile = const <ReconcileDecision>[],
    this.ingest = const <IngestResult>[],
    this.localClosed = const <WorkerAssignmentRow>[],
    this.error,
  });

  /// 对账判定（每条在途派活一条）。
  final List<ReconcileDecision> reconcile;

  /// 报告回收结果（每个信封一条）。
  final List<IngestResult> ingest;

  /// 本机行收尾结果（每条被收场的本机在途行一条）。
  final List<WorkerAssignmentRow> localClosed;

  /// 整体失败的原因（**只记类型名**）。失败时两个列表都可能为空。
  final String? error;

  /// 需要人看的分支（`needs-repair`）。
  int get frozen =>
      reconcile.where((ReconcileDecision d) => d.freezeForHuman).length;

  /// 可以安全重投的条数（`side_effect_started_at IS NULL`）。
  int get retryable =>
      reconcile.where((ReconcileDecision d) => d.retryable).length;

  /// 真的落库的报告条数。
  int get reportsWritten =>
      ingest.where((IngestResult r) => r.persisted).length;

  Map<String, Object?> toJson() => <String, Object?>{
    'reconcile': <Object?>[
      for (final ReconcileDecision d in reconcile) d.toJson(),
    ],
    'ingest': <Object?>[for (final IngestResult r in ingest) r.toJson()],
    'frozen': frozen,
    'retryable': retryable,
    'reportsWritten': reportsWritten,
    'localClosed': localClosed.length,
    if (error != null) 'error': error,
  };

  @override
  String toString() =>
      'StartupReconcile(reconcile=${reconcile.length}, frozen=$frozen, '
      'retryable=$retryable, reports=${ingest.length}, written=$reportsWritten'
      '${error == null ? '' : ', error=$error'})';
}

/// 会话存在性查询与会话历史的窄端口（对账与报告回收共用；测试注入假实现）。
///
/// **为什么要这一层**：`DshClient` 是具体类、只能靠真实 WebSocket 构造，单测里
/// 造不出来（与 `dsh_session_port.dart` 的 `DshSessionTransport` 同一理由）。
/// 把用到的**一个**能力抽出来后，「会话不存在时判可重投」这类判据就能在纯单测
/// 里咬住，不必拉一个真引擎。
abstract class StartupSessionLookup {
  /// 该 Host 上现存会话的 id 集合。
  ///
  /// 抛错表示「问不到」——调用方必须把它当**不确定**，不能当「不存在」。
  Future<Set<String>> listSessionIds();

  /// 该会话**当前可读的最大 seq**（`session/projections` 的 `asOfSeq`）。
  ///
  /// ## 为什么需要它
  ///
  /// `session/page` 的尾页语义是「以 `throughSeq` 结尾」，于是取尾页必须知道
  /// 会话现在到哪。真宿主对 `throughSeq` 做**越界校验**：大于该会话的历史条数
  /// 直接拒（`session history cut <throughSeq> exceeds <maxSeq>`）。所以这个
  /// 上界只能**问**出来，不能由壳自己编一个常数顶上——D158 就是这么撞墙的。
  ///
  /// ## 取不到就返回 null，**不抛**
  ///
  /// 会话不存在、宿主报不可读、投影里 `asOfSeq` 为负，三种情况一律归一到
  /// null。**不抛**是刻意的：抛错会被上层误当成「翻页失败」，而这两件事的
  /// 处置不同（取不到尾位置 = 无从下手；翻页失败 = 已知上界但读不到）。
  /// 真实错误由随后的 [page] 原样转发去暴露。
  Future<int?> tailSeq(String sessionId);

  /// 取一个会话的一页事件。
  ///
  /// 语义与 `DshClient.history` 一致：给 [beforeSeq] 时返回严格早于它的
  /// 一段；不给时返回**恰好以 [throughSeq] 结尾**的尾页。
  ///
  /// ## [throughSeq] 为负 = 「取当前尾部」
  ///
  /// 传负数时由实现方自行解析真尾（本文件用 [tailSeq]，解析不到按 0 转发）；
  /// 非负值保持**原样转发**。这条约定与
  /// `lib/remote/session_tool_port.dart::RemoteSessionHostGateway.readHistory`
  /// 完全一致，两处不再有第二套语义。
  ///
  /// 抛错表示「读不到」（会话被删、历史不可读）——回收方据此记
  /// `report_unreachable`，**不猜**。
  Future<HistoryPage> page(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int? maxMessages,
  });
}

/// 明确声明该会话端口只承载受信任的本机报告来源。
///
/// 生产 `DshStartupSessionLookup` 面向远端电脑，不实现此标记；测试或进程内
/// 本机通道必须显式声明，不能仅凭主机标识为空或同号会话获得本机行的处理权。
abstract interface class TrustedLocalSessionLookup {}

/// 宿主会话列表条目的轻量探针元数据，用于跳过未变动的空闲会话全量扫描。
class StartupSessionProbe {
  const StartupSessionProbe({
    required this.sessionId,
    required this.updatedAt,
    required this.running,
    required this.blank,
  });

  final String sessionId;
  final DateTime updatedAt;
  final bool running;
  final bool blank;
}

/// 可选能力接口：提供列表元数据以避免周期轮询对历史静止会话重复发 `projections`。
abstract interface class StartupSessionProbeSource {
  Future<List<StartupSessionProbe>> listSessionProbes();
}

/// 用真实 `DshClient` 实现 [StartupSessionLookup]。
///
/// 支持静态绑定与 [DshStartupSessionLookup.dynamic] 动态取值两种构造：
/// 后台轮询消费者应使用动态构造读取当前活连接，避免重连后继续调用已关闭的旧客户端。
class DshStartupSessionLookup
    implements StartupSessionLookup, StartupSessionProbeSource {
  const DshStartupSessionLookup(DshClient client)
    : _client = client,
      _clientProvider = null,
      _directoryProvider = null;

  const DshStartupSessionLookup.dynamic(
    DshClient? Function() currentClient, {
    HostSessionDirectory? Function()? directory,
  }) : _client = null,
       _clientProvider = currentClient,
       _directoryProvider = directory;

  final DshClient? _client;
  final DshClient? Function()? _clientProvider;
  final HostSessionDirectory? Function()? _directoryProvider;

  /// 当前活跃客户端；使用动态构造时实时调用提供方，断连期间返回 null。
  DshClient? get client =>
      _clientProvider != null ? _clientProvider() : _client;

  DshClient _requireLiveClient() {
    final DshClient? active = client;
    if (active == null) {
      throw const HostLinkError(
        HostLinkErrorKind.unreachable,
        '远程电脑尚未连接',
        retryable: true,
        code: 'HOST_DISCONNECTED',
      );
    }
    return active;
  }

  Future<List<SessionSummary>> _loadSessions() {
    final DshClient live = _requireLiveClient();
    final HostSessionDirectory? directory = _directoryProvider?.call();
    if (directory != null) {
      return directory.listSessions();
    }
    return live.listSessions();
  }

  @override
  Future<Set<String>> listSessionIds() async {
    final List<SessionSummary> sessions = await _loadSessions();
    return <String>{
      for (final SessionSummary s in sessions)
        if (!s.isSubagent) s.sessionId,
    };
  }

  @override
  Future<List<StartupSessionProbe>> listSessionProbes() async {
    final List<SessionSummary> sessions = await _loadSessions();
    return <StartupSessionProbe>[
      for (final SessionSummary s in sessions)
        if (!s.isSubagent)
          StartupSessionProbe(
            sessionId: s.sessionId,
            updatedAt: s.updatedAt,
            running: s.running,
            blank: s.blank,
          ),
    ];
  }

  @override
  Future<int?> tailSeq(String sessionId) async {
    final DshClient? active = client;
    if (active == null) return null;
    final SessionProjections? projections;
    try {
      projections = await active.projections(sessionId);
    } catch (error) {
      // 端点报错一律当「取不到」，不抛：抛出去会被上层误记成翻页失败。
      // 但必须留下可归因的错误码，否则无法区分宿主不支持、权限不足还是断网。
      AppLogger.instance.w(
        '启动会话尾部序号读取失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
        tag: LogTag.engine,
      );
      return null;
    }
    if (projections == null) return null; // 未知会话
    final int asOfSeq = projections.asOfSeq;
    if (asOfSeq < 0) return null; // 宿主没给（fromJson 的缺省值）
    return asOfSeq;
  }

  @override
  Future<HistoryPage> page(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int? maxMessages,
  }) async {
    final DshClient active = _requireLiveClient();
    int cut = throughSeq;
    if (cut < 0) {
      // 「取当前尾部」：先问真尾，问不到按 0 转发（空会话的唯一合法值）。
      // 不拿任何哨兵顶上——真宿主对越界 throughSeq 直接拒（见 D158）。
      final int? tail = await tailSeq(sessionId);
      cut = tail ?? 0;
    }
    return active.history(
      sessionId,
      throughSeq: cut,
      beforeSeq: beforeSeq,
      maxMessages: maxMessages,
    );
  }
}

/// 启动接线的**唯一入口**。`lib/main.dart` 只需一行：
///
/// ```dart
/// unawaited(runStartupReconcile(
///   lookup: DshStartupSessionLookup(client),
///   layer: partnerDataLayer,
/// ));
/// ```
///
/// **为什么返回 Future 而不是 void**：调用方通常不 await（启动不该被对账
/// 阻塞），但测试与诊断入口需要拿到结果。`unawaited` 是调用方的选择。
///
/// **不抛**：对账或回收失败都不该让启动失败——引擎能跑起来比统计准确重要。
/// 失败原因进 [StartupReconcileReport.error] 与日志。
///
/// ## 报告回收不需要路径参数
///
/// 报告从**事件流**来（§2.5.5），所以这里既不算 rootfs、也不读 spool 目录：
/// 回收只需要 [lookup] 的翻页能力，而它已经是构造参数。这也顺带消掉了
/// 内核时代那个「壳与 guest 路径不同名」的坑——路径算错时的症状是「报告永不
/// 落库、一条错误也没有」。
Future<StartupReconcileReport> runStartupReconcile({
  required StartupSessionLookup lookup,
  required PartnerDataLayer layer,
  ExecutionPort? execution,
  String? Function()? hostIdOf,
  String personaKey = PartnerPersonaKeys.dafeiyu,
  DateTime Function()? clock,
  bool Function(String assignmentId)? hasLocalExecutor,
  AssignmentWorkIdentityPort? workIdentity,
}) async {
  final WorkerAssignmentStore store = WorkerAssignmentStore(
    db: layer.partnerDatabase,
    clock: clock,
  );
  try {
    // ---- 1. 崩溃对账（先跑：把上次没落定的在途行收场）----
    //
    // 会话清单**只读一次**：一轮对账里所有行面对的是同一份事实。逐行去查会
    // 让「第 3 行判完之后会话被归档」变成一个静默的不一致。
    Set<String>? sessions;
    final List<ReconcileDecision> decisions = await store.reconcileOnStartup(
      personaKey: personaKey,
      sessionExists: (String assignmentId) async {
        final WorkerAssignmentRow? row = await store.findById(assignmentId);
        if (row == null) return false;
        try {
          sessions ??= await lookup.listSessionIds();
          return sessions!.contains(row.sessionId);
        } catch (error) {
          AppLogger.instance.w(
            '启动会话存在性查询失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}，按存在处理',
            tag: LogTag.engine,
          );
          // 查不到 ≠ 不存在：宁可判「存在」也不要误判成可重投。
          return true;
        }
      },
      // 「事件流里有没有该 requestId 的痕迹」：见文件末的 [requestTraceFound]
      // 说明。恒 false 的后果是**安全方向**（needs-repair，不自动重投）。
      requestTraceFound: (String requestId) async => false,
      execution: execution,
    );

    // ---- 2. 报告回收（事件流里的 tool/call 落库）----
    //
    // 必须在第 1 步之后：对账会收场「上次崩溃留下的在途行」，而报告可能
    // 属于同一行（见文件头「为什么两件事必须一起做」）。
    //
    // 启动这一轮是**一次性全量**（不按人格过滤、不受每拍预算约束的必要性低）：
    // 它只在启动时跑一次，且必须把积压一次收干，否则启动后第一批报告会延迟。
    // 但仍然受字节预算保护——一次启动不该把几个月的历史全下载下来。
    final LegacyWorkLinkage? legacyWorkLinkage = workIdentity == null
        ? null
        : LegacyWorkLinkage.forLayer(
            layer,
            identity: workIdentity,
            clock: clock,
          );
    final List<IngestResult> ingested = await ReportIngest(
      store: store,
      lookup: lookup,
      hostIdOf: hostIdOf,
      clock: clock,
      personaKey: personaKey,
      label: 'startup',
      unmanagedIdleCutoff: const Duration(hours: 1),
      unmanagedInitialMaxPages: 1,
      legacyWorkLinkage: legacyWorkLinkage,
      onAutoCompleteLinkedTask: legacyWorkLinkage == null
          ? null
          : (taskId, assignmentId) => completeLegacyUnboundLinkedTask(
              layer.taskDatabase,
              taskId,
              sourceId: assignmentId,
              at: (clock ?? DateTime.now)(),
            ),
    ).drain();

    // ---- 1b. 本机行收尾（判据独立：进程内登记 + 副作用标记）----
    //
    // 必须在崩溃对账之后：本机行在宿主上没有会话，崩溃对账那条路问不到它。
    // 也不在启动期投注意力（裁定只要求「伙伴收到一条」）：注意力由装配层
    // 在收尾结果上投，本函数只管收场与如实落账。
    final List<WorkerAssignmentRow> localClosed = await reconcileLocalRows(
      db: layer.partnerDatabase,
      hasExecutor: hasLocalExecutor ?? (String _) => false,
      now: (clock ?? DateTime.now)(),
    );

    final StartupReconcileReport report = StartupReconcileReport(
      reconcile: decisions,
      ingest: ingested,
      localClosed: localClosed,
    );
    AppLogger.instance.i('启动接线 $report', tag: LogTag.worker);
    return report;
  } catch (error) {
    final String kind = error.runtimeType.toString();
    AppLogger.instance.w('启动接线失败 kind=$kind', tag: LogTag.worker);
    return StartupReconcileReport(error: kind);
  }
}

/// 事件流里是否有一条 `user/message` 的 `source.rpcId == requestId`。
///
/// ## 能力边界（**如实登记，不是遗漏**）
///
/// 当前实现**恒返回 false**，理由是一条查不到证据的链路不该假装查过：
///
/// | 端点 | 为什么不满足 |
/// |---|---|
/// | `session/search` | 查正文关键词，不是 `source.rpcId` |
/// | `session/page` | 需要 sessionId + 游标，而 `worker_deliveries` 只有 requestId |
/// | `session/list` 遍历 | 需要 N 次全量读，且仍然要逐会话翻页 |
///
/// 要真正实现，需要给 `worker_deliveries` 补一列 `session_id`（表定义变更，
/// 属 High-risk，不在本轮范围）。
///
/// ## 恒 false 的后果是**安全的**
///
/// §2.14.3 的 3a（唯一证据）因此永不成立，于是「`side_effect_started_at`
/// 非空 + 找不到痕迹」一律落 3c `needs-repair`——**冻结等人，不自动重投**。
/// 这是错误方向的反面：误判成可重投会重放副作用，误判成 needs-repair 只是
/// 让人多看一眼。
///
/// **所以本文件不导出这个函数**：它恒 false，导出去只会诱使别人调用它并
/// 以为自己查过。`runStartupReconcile` 里直接写字面量 `false`，理由在此。
