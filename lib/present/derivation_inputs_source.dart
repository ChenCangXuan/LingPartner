/// 推导输入的**生产事实源**（契约 `07` §7.5.6；W2a）。
///
/// 本类把「已有的持久事实」读成 [DerivationInputs]。事实源是 Worker 三表
/// （`worker_assignments` / `worker_asks`），它们本来就是「有没有活在跑 /
/// 有没有事等人处置 / 是不是卡住了」的落库形态（`02` §2.6.5、§2.12.5）。
///
/// ## 三条纪律（违反即返工）
///
/// 1. **不伪造输入**：每个字段要么接真实事实源，要么如实留默认值并在注释里
///    写明「无事实源：<原因>」。让 `working` 恒亮比不可达更坏。
/// 2. **不推 `unavailable`**：那个值在 `UnavailableReason.collapsesOverlay`
///    里对引擎类两档返回 true，**会让浮窗收起**。所以「引擎没连」「库读不到」
///    一律**不**映射成 `unavailable`——那是把「暂时读不到」错报成「伙伴消失」。
/// 3. **不缓存**：本类是「每轮 refresh 调一次」的读取器。缓存会让
///    「Worker 刚结束、状态还显示在做」成为常态。所以每次 [read] 都新开一个
///    只读连接、读完即关——SQLite 连接本身不做跨语句快照，但**连接级缓存
///    之外的任何缓存都是错的**，这里干脆一个都不留。
///
/// ## 为什么是同步读取
///
/// `PresenceCoordinator._inputs` 的类型是 `DerivationInputs Function()`
/// （同步）。drift 的查询全是 `Future`，所以这里用 `package:sqlite3` 的
/// **同步 API** 直读同一个库文件。`ensureSqliteLibraryBinding()` 负责
/// Windows 上的库源（与 `databases.dart` 同一处实现，不重复造）。
library;

import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/db_names.dart';
import '../data/db/worker_assignment_store.dart' show kAskKindApproval, kAskKindQuestion;
import 'derivation.dart';

/// 从伙伴域库读 [DerivationInputs]。
class DerivationInputsSource {
  DerivationInputsSource({
    this.dbFile,
    Set<String>? personaKeys,
    DateTime Function()? clock,
    this.userTurnBusy,
    this.userTurnStreaming,
  }) : _personaKeys = personaKeys ?? const <String>{},
       _clock = clock ?? DateTime.now;

  /// 按 `filesDir` 定位伙伴域库（`filesDir/db/dshpartner_partner.db`）。
  ///
  /// [filesDir] 为 null 表示数据层没起来（启动自检失败）。那时**不抛**：
  /// 伙伴壳仍要能显示，读不到事实就按「无活动」推 `idle`，
  /// 而不是推 `unavailable` 把浮窗收掉（纪律 2）。
  factory DerivationInputsSource.forFilesDir(
    String? filesDir, {
    Set<String> personaKeys = const <String>{},
    DateTime Function()? clock,
    bool Function()? userTurnBusy,
    bool Function()? userTurnStreaming,
  }) => DerivationInputsSource(
    dbFile: filesDir == null ? null : dbFileFor(filesDir, PartnerDb.partner),
    personaKeys: personaKeys,
    clock: clock,
    userTurnBusy: userTurnBusy,
    userTurnStreaming: userTurnStreaming,
  );

  /// 伙伴域库文件。null = 数据层没起来。
  final File? dbFile;
  /// 「用户主动轮正在跑」的只读探测（W3-4；可缺省）。
  ///
  /// 判忙口径**只有一处**：`lib/router/conversation_runner.dart::PartnerTurnBusySnapshot`
  /// 的 `isUserTurnBusy`（会话运行器只读快照，且只对用户主动发起的轮次为真，
  /// 系统唤醒轮恒不算忙）。装配层把它读成 `() => runner.busySnapshot.isUserTurnBusy`
  /// 传进来即可；本类不自己计时、不拿上次发言时间推测，也不在 present 层
  /// 另造第二份判忙口径——两份口径必然分叉，席位状态就会比事实慢半拍。
  ///
  /// null = 没接探测（壳层早于运行器起来、或单测只关心 Worker 事实）：
  /// 此时 `routerThinking` 如实留 false，**不猜「大概在忙」**。
  final bool Function()? userTurnBusy;

  /// 「用户主动轮已开始吐出可见流式正文」的只读探测（WO-Q1；驱动 `ArtSlot.speaking`）。
  final bool Function()? userTurnStreaming;

  /// persona 过滤（伙伴域库按 persona 隔离，`05` §5.1.4）。
  ///
  /// 空集 = 不过滤。生产传数据层的 `personaKeys`（当前只有 `dafeiyu`）；
  /// 不过滤会把**别的 persona 的遗留行**算成「当前有活在跑」。
  final Set<String> _personaKeys;

  final DateTime Function() _clock;

  /// 最近一次读取失败的签名（**只用于日志去重，不参与推导**）。
  String? _lastFailure;

  /// 诊断：最近一次读取失败的签名（`sqlite:SqliteException` 这类）。
  ///
  /// 供设备日志与诊断读；**不是推导输入**，`read()` 不会读它。
  String? get lastFailure => _lastFailure;

  /// 读一轮推导输入。**每轮 refresh 调一次**，不缓存。
  DerivationInputs read() {
    final DateTime now = _clock();
    final _WorkerFacts facts = _readWorkerFacts();
    return DerivationInputs(
      now: now,
      // W3-4：真实思考态只认会话运行器的只读快照
      // （`lib/router/conversation_runner.dart::PartnerTurnBusySnapshot` 的
      // `isUserTurnBusy`，且只对用户主动轮为真）；没接探测时如实留 false。
      routerThinking: userTurnBusy?.call() ?? false,
      // WO-Q1：接入真实的流式吐字探测，驱动 ArtSlot.speaking 联动。
      streaming: userTurnStreaming?.call() ?? false,
      workerWorking: facts.workerWorking,
      // `worker_asks` 有 `kind` 列（`lib/data/db/tables.dart` 的
      // `WorkerAsks.kind`，带 `CHECK (kind IN ('approval','question'))`），
      // 所以两类分开数。合并不是「更保守」，而是让 `pendingQuestionCount`
      // 永远为 0——「等你回答」这种情形就再也推不出来。
      pendingApprovalCount: facts.openApprovalCount,
      pendingQuestionCount: facts.openQuestionCount,
      workerBlocked: facts.workerBlocked,
      // 未接到语音采集事件时保持默认值。文字输入不提供在场状态。
      // 无事实源（**且不得伪造**）：`RemoteSessionPort` 只暴露
      // `client`（连接缓存）与 `isConnected`，没有「重建失败 / 存储损坏」
      // 这类宿主侧原因。它们在生产路径上**没有可读事实**，所以恒 'ready'。
      //
      // **关键陷阱**：`client == null` 绝**不**等于 'unavailable'——
      // 宿主没连时伙伴仍在场（本地能力正常，`06` §6.11.1），而
      // `UnavailableReason.collapsesOverlay` 对引擎类两档返回 true，
      // 一旦映射成 'unavailable' 浮窗就会收起，用户看到的是「伙伴消失」。
      engineAvailability: 'ready',
      unavailableReason: null,
      // 无事实源：没有网络/模型通道的探针。恒 true——不可达时如实留
      // 「健康」，好过凭一个不存在的探针推 network_unreachable。
      connectionHealthy: true,
      // 无事实源：`RemoteSessionPort` 没有「重连中」标志（它只有
      // `client` / `isConnected`，建连是一次性 await，过程中没有可观测
      // 状态）。恒 false。
      reconnectPending: false,
      // 无事实源：最后一张快照的时间戳在
      // `PresenceCoordinator._publisher`（私有，无 getter），
      // 本类读不到。恒 null——**不拿 `now` 冒充**（那会恒等于「刚推过」，
      // 让陈旧判定永远不成立）。
      lastSnapshotAge: null,
    );
  }

  /// 读 Worker 三表的两条事实。
  _WorkerFacts _readWorkerFacts() {
    final File? file = dbFile;
    // 库文件不在 = 数据层没起来。不是错误，按「无活动」处理（纪律 2）。
    if (file == null || !file.existsSync()) return const _WorkerFacts.none();

    // Windows 上把 sqlite3 的库源固定成 `winsqlite3.dll`（与
    // `databases.dart` 同一处实现；override 幂等，先绑后绑都安全）。
    ensureSqliteLibraryBinding();

    Database? db;
    try {
      // **只读打开**：本类不该有能力改事实。readOnly 还让「误写」在
      // SQLite 层就被拒，不依赖调用方自觉。
      db = sqlite3.open(file.path, mode: OpenMode.readOnly);
      // 与 drift 的写连接并存：读到一半撞上写事务时等一会儿，而不是立刻
      // 抛 SQLITE_BUSY。2s 远大于一次 drift 事务的时长。
      db.execute('PRAGMA busy_timeout = 2000');

      final _WorkerFacts facts = _WorkerFacts(
        workerWorking: _count(
              db,
              'SELECT COUNT(*) AS c FROM worker_assignments '
              'WHERE activity <> \'idle\' AND archived_at IS NULL '
              'AND stop_state = \'running\''
              '$_personaAndWhere',
              _personaArgs,
            ) >
            0,
        workerBlocked: _count(
              db,
              'SELECT COUNT(*) AS c FROM worker_assignments '
              'WHERE activity = \'error\' AND archived_at IS NULL '
              'AND stop_state = \'running\''
              '$_personaAndWhere',
              _personaArgs,
            ) >
            0,
        openApprovalCount: _countOpenAsks(db, kAskKindApproval),
        openQuestionCount: _countOpenAsks(db, kAskKindQuestion),
      );
      _clearFailure();
      return facts;
    } on SqliteException catch (error) {
      // **不推 unavailable**：读不到事实 ≠ 伙伴不可用。按「无活动」处理，
      // 并把失败签名留给诊断（只记异常类型，不记路径/正文，`09` 证据纪律）。
      _noteFailure('sqlite:${error.runtimeType}');
      return const _WorkerFacts.none();
    } on FileSystemException catch (error) {
      _noteFailure('fs:${error.runtimeType}');
      return const _WorkerFacts.none();
    } finally {
      db?.dispose();
    }
  }

  /// ` AND persona_key IN (?,?)`；空集时为空串（不过滤）。
  String get _personaAndWhere => _personaKeys.isEmpty
      ? ''
      : ' AND persona_key IN (${_placeholders(_personaKeys.length)})';

  /// 同上，但列在 join 别名 `w` 上（`worker_asks` 自己没有 persona_key）。
  String get _personaAndWhereOnWorker => _personaKeys.isEmpty
      ? ''
      : ' AND w.persona_key IN (${_placeholders(_personaKeys.length)})';

  List<Object?> get _personaArgs =>
      _personaKeys.isEmpty ? const <Object?>[] : _personaKeys.toList();

  static String _placeholders(int n) =>
      List<String>.filled(n, '?').join(',');

  /// `resolved_at IS NULL` 且 `kind` 为 [kind] 的 ask 行数。
  ///
  /// `kind` 用参数绑定而不是拼字符串：它是常量，但绑参数让这条 SQL 与
  /// 上面两条走同一条编译路径，也避免以后有人把外部值塞进来。
  int _countOpenAsks(Database db, String kind) => _count(
    db,
    'SELECT COUNT(*) AS c FROM worker_asks a '
    'JOIN worker_assignments w ON w.id = a.assignment_id '
    'WHERE a.resolved_at IS NULL AND a.kind = ? '
    'AND w.archived_at IS NULL AND w.stop_state = \'running\' '
    'AND w.activity <> \'error\'$_personaAndWhereOnWorker',
    <Object?>[kind, ..._personaArgs],
  );

  static int _count(Database db, String sql, List<Object?> args) {
    final ResultSet rows = args.isEmpty ? db.select(sql) : db.select(sql, args);
    if (rows.isEmpty) return 0;
    final Object? value = rows.first['c'];
    return value is int ? value : (value is num ? value.toInt() : 0);
  }

  void _noteFailure(String reason) {
    if (_lastFailure == reason) return;
    _lastFailure = reason;
    AppLogger.instance.w(
      '推导输入读取失败 reason=$reason（按「无活动」处理，不推 unavailable）',
      tag: LogTag.db,
    );
  }

  void _clearFailure() {
    if (_lastFailure == null) return;
    _lastFailure = null;
    AppLogger.instance.i('推导输入恢复读取', tag: LogTag.db);
  }
}

/// 一轮读取的原始事实（**只有真实事实源**，没有推导）。
class _WorkerFacts {
  const _WorkerFacts({
    required this.workerWorking,
    required this.workerBlocked,
    required this.openApprovalCount,
    required this.openQuestionCount,
  });

  /// 读不到任何事实时的取值：全部「无活动」。
  const _WorkerFacts.none()
    : workerWorking = false,
      workerBlocked = false,
      openApprovalCount = 0,
      openQuestionCount = 0;

  /// `activity <> 'idle' AND archived_at IS NULL AND stop_state = 'running'`
  /// 的行存在。
  ///
  /// `error` 行也满足这条，但它同时让 [workerBlocked] 为真，
  /// 而推导链里 `blocked`（优先级 40）压过 `working`（20），
  /// 所以「有行出错」不会被错报成「在跑」。
  ///
  /// **两条都卡 `stop_state = 'running'`**：被停掉的行活动字段还留着原样
  /// （`working` 或 `error`），不看 stop_state 就会把停掉的活继续算进在场
  /// 与阻塞。两条互为镜像，同一行不会两边都算。
  final bool workerWorking;

  /// `activity = 'error' AND archived_at IS NULL AND stop_state = 'running'`
  /// 的行存在（`02` §2.12.5）。
  final bool workerBlocked;

  /// `resolved_at IS NULL AND kind = 'approval'` 的行数（`02` §2.6.5：
  /// ask 必须是表里一行；`09` 审批三层分离：审批与提问分开数）。
  final int openApprovalCount;

  /// `resolved_at IS NULL AND kind = 'question'` 的行数。
  final int openQuestionCount;
}
