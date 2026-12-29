/// 自建会话登记的薄封装（契约 `02` §2.16；验收 RW-21、RW-22）。
///
/// ## 主体在哪
///
/// | 关注点 | 主体 |
/// |---|---|
/// | 一轮对话怎么跑（串行化、错误翻文案、回复流） | `lib/router/conversation_runner.dart`（`PartnerConversationRunner`，生产唯一入口） |
/// | 自建会话（Worker 派活）行的产生与生命周期 | `lib/data/db/worker_assignment_store.dart` + `lib/worker/assignment_service.dart` |
/// | **本文件**：某个 sessionId 是「主对话」还是「自建会话」的**身份登记** | 只此一处 |
///
/// ## 为什么触达需要这份登记
///
/// RW-21 的判据是「**自建会话不接管全局触达**」：自建会话有未读时，
/// 悬浮层与锁屏仍显示主对话状态；观察触发的主动介入只出现在主对话。
/// 也就是说触达投递必须能回答一句话：
/// **「这个 sessionId 能不能接全局触达？」**
///
/// 没有这一处，答案就得由每个调用方自己判（`if (id.startsWith('worker-'))`）。
/// 那是三个以上调用点各写一遍前缀规则的经典形态——前缀一改，
/// 触达就会开始往 Worker 会话里弹，而 RW-21 的判据在设备上表现为
/// 「宠物在替子任务说话」。登记收在这里之后，**只有一处知道身份怎么判**。
///
/// ## 不做什么
///
/// - 不建会话、不发消息、不碰引擎（那是 `conversation_runner` 与 Worker 侧）；
/// - 不落库：身份真源是 `worker_assignments` 表，本类只做**读取与缓存**，
///   造第二份身份表就是造第二个真源；
/// - 不判该不该触达（那是 `OutreachArbiter`）。
library;

import 'package:drift/drift.dart'
    show
        BooleanExpressionOperators,
        Constant,
        Expression,
        StringExpressionOperators,
        Value;

import '../core/logging/app_logger.dart';
import '../core/partner/persona_keys.dart';
import '../data/db/databases.dart';
import '../data/db/tables.dart';
import '../data/db/worker_assignment_store.dart';

/// The local index only: never a statement about an upstream session.
enum PartnerLocalSessionArchiveResult { archived, alreadyArchived, failed }

typedef PartnerArchivedSessionVersion = ({String createdAt, String archivedAt});

/// 主对话的稳定身份（壳侧唯一对用户说话的会话）。
abstract final class PartnerSessionIds {
  /// 主对话会话 id。
  ///
  /// 用固定字面量而不是随机 id：轻量层、锁屏卡、未读标记都只指向
  /// **「那个用户一直在说话的会话」**，它必须可预测、可跨进程重建。
  static const String mainConversation = 'partner-main';

  /// 按伙伴身份隔离各自独立的私聊主会话 id（`dafeiyu` 兼容旧主会话 ID）。
  static String mainConversationFor(String personaKey) {
    final String resolved = PartnerPersonaKeys.resolve(personaKey);
    return resolved == PartnerPersonaKeys.dafeiyu
        ? mainConversation
        : 'partner-main-$resolved';
  }

  /// 任意已确认伙伴的主对话地址（`partner-main` 或 `partner-main-<key>`）。
  static bool isMainConversation(String? sessionId) {
    final String id = sessionId?.trim() ?? '';
    if (id.isEmpty) return false;
    return id == mainConversation || id.startsWith('$mainConversation-');
  }

  /// 从主对话地址反推伙伴键；不是主对话地址返回 null，不猜默认伙伴。
  static String? personaKeyOfMainConversation(String? sessionId) {
    final String id = sessionId?.trim() ?? '';
    if (id == mainConversation) return PartnerPersonaKeys.dafeiyu;
    const String prefix = '$mainConversation-';
    if (!id.startsWith(prefix) || id.length == prefix.length) return null;
    return PartnerPersonaKeys.resolve(id.substring(prefix.length));
  }

  /// 未提供可核实归属时保留原范围，不默认塞给第一位伙伴。
  static String ownerSessionFor({
    String? personaKey,
    String? recordedOrigin,
    String? fallbackScope,
  }) {
    final String origin = recordedOrigin?.trim() ?? '';
    final String key = personaKey?.trim() ?? '';
    if (origin.isNotEmpty) {
      if (isMainConversation(origin)) {
        if (key.isNotEmpty) return mainConversationFor(key);
        return fallbackScope?.trim() ?? '';
      }
      if (origin.startsWith('ses-') && key.isNotEmpty) {
        return mainConversationFor(key);
      }
      return origin;
    }
    if (key.isNotEmpty) return mainConversationFor(key);
    return fallbackScope?.trim() ?? '';
  }
}

/// 会话身份。
enum SessionOwnership {
  /// 主对话：可接全局触达（悬浮层、锁屏、未读标记）。
  main,

  /// 自建会话（Worker 派活）：**不接**全局触达（RW-21）。
  selfBuilt,

  /// 未登记：按主对话处理还是拒发，由调用方的默认策略决定。
  unknown,
}

/// 归属查询的稳定原因码（**闭集**，RW-24）。
///
/// 查不到就写日志还不够——日志是文本，聚合要靠人。原因码是稳定的，
/// 诊断面板与后续埋点可以直接按值分组。
abstract final class DispatcherLookup {
  /// 查到了派活方，且该会话身份可判（主对话或已登记自建）。
  static const String ok = 'ok';

  /// `_dispatcherOf` 里没有这条 Worker 的登记。
  ///
  /// **这是「报告归属丢失」在观测面上的唯一稳定信号**：
  /// 出现它意味着这次派活没经过 [registerDispatcher]，或进程重启后
  /// 内存表丢了（`_dispatcherOf` 不落库，见其文档）。
  static const String sessionUnknown = 'session-unknown';
}

/// 自建会话登记表（**只读真源 + 内存缓存**）。
class PartnerSessionRegistry {
  PartnerSessionRegistry({
    this.personaKey = PartnerPersonaKeys.dafeiyu,
    PartnerDatabase? db,
    Future<List<String>> Function(String personaKey)? selfBuiltReader,
  }) : _db = db,
       _reader =
           selfBuiltReader ??
           (db == null ? _emptyReader : _storeReader(db, personaKey));

  /// 进程级默认实例（**派活方登记的唯一落点**）。
  ///
  /// ## 为什么需要它，而原来那套「各装配点各 new 一个」不够
  ///
  /// RW-24 的根因是 `registerSelfBuilt` 全仓零生产调用。这句话的反面不只是
  /// 「少了调用」，而是**没有任何一个实例是「正在派活的那个」**：
  /// `outreach_dispatcher` 在触达时 new 一个带库的实例，`AssignmentService`
  /// 派活时根本没有 registry 可写——于是「刚派出去的自建会话」在触达判定里
  /// 永远是 `unknown`，直到下一次 `refresh()` 从库里读回来。
  ///
  /// 派活与触达是同一进程里的两个动作，其间不该有「重启才一致」的窗口。
  /// 这个静态实例就是那个共享点：派活写它，触达读它（触达仍以库为真源，
  /// 见 [refresh]）。
  ///
  /// **它不是第二份真源**：内容全部来自「本进程真实派过哪些会话」这个事实，
  /// 库仍是权威；进程重启后 [refresh] 从 `worker_assignments` 重建。
  static final PartnerSessionRegistry shared = PartnerSessionRegistry();

  final String personaKey;
  final PartnerDatabase? _db;

  /// 本实例已确认伙伴的唯一主聊地址。
  String get mainSessionId => PartnerSessionIds.mainConversationFor(personaKey);

  // Keep the recorded owner. A blank or foreign key is not evidence that the
  // row belongs to the currently active partner.
  static Expression<bool> localHistoryOwner(
    PartnerSessions table,
    String ownerPersonaKey,
  ) {
    final key = ownerPersonaKey.trim();
    if (key.isEmpty) return const Constant<bool>(false);
    final stored = table.personaKey.trim();
    return stored.equals(key);
  }

  final Future<List<String>> Function(String personaKey) _reader;

  /// 已登记为自建的会话 id（缓存：一次触达轮次里可能问很多次）。
  final Set<String> _selfBuilt = <String>{};

  /// Worker 的 DSH 会话 id → **派活方会话 id**（RW-24 的归属键）。
  ///
  /// ## 为什么这张表必须存在，以及它的缺口（如实记）
  ///
  /// 契约 `02` §2.15A.3 的 U3a 要求「自建会话派出的 Worker，报告回到该自建
  /// 会话」。而落库侧 `worker_assignments.session_id` 的语义是
  /// **Worker 自己的 DSH 会话**（`PartnerWorkspaces` 的注释与
  /// `02` §2.14.3 的 `session/create` 都这么说）——表里**没有**「派活方会话」
  /// 这一列（`05` §5.1.5 的列清单逐列可查）。
  ///
  /// 所以归属信息在现有 schema 下无处存放。本表是**在缺列期间**的表达方式：
  /// 派活时由 `AssignmentService.create` 写入，进程内存活；
  /// **进程重启即丢**（证据债，已在施工报告登记）。
  /// 补列需要改 `lib/data/db/**` 与契约 `05`，都不在本波白名单——
  /// 那是「待裁定」，不是「已实现」。
  final Map<String, String> _dispatcherOf = <String, String>{};

  /// 显式登记一条自建会话（Worker 建完行后调用，避免每问一次读一次库）。
  void registerSelfBuilt(String sessionId) {
    if (sessionId.isEmpty) return;
    _selfBuilt.add(sessionId);
  }

  /// 把「这个会话存在」这件事落到 `partner_sessions` 表（RW-24 的另一半）。
  ///
  /// ## 为什么必须有这一步
  ///
  /// `registerSelfBuilt` 只写进程内存，**重启即丢**；而 `partner_sessions`
  /// 表此前**只有 bundle 导入会写**（`bundle_importer.dart` 的
  /// `insertOrIgnore`），首装用户那张表永远是空的。于是：
  ///
  /// - 「这条会话是谁派的」重启后查不到；
  /// - 包导出时 `engineSessions` 与伙伴会话的对应关系缺一半；
  /// - RW-24 的「自建会话实体」那半只有内存证据。
  ///
  /// 写库是幂等的（`insertOnConflictUpdate` 按主键 `id`），重复登记只更新
  /// `updatedAt`——那是正确语义：**「这个会话还活着」本身是会变的事实**。
  ///
  /// **不吞异常**：写不进去要能被上层看见。但也不抛到调用方——
  /// 登记失败不该让一次派活失败。折中是记一行稳定码。
  Future<void> persistSession({
    required PartnerDatabase db,
    required String sessionId,
    String title = '',
    String? engineSessionId,
    DateTime Function()? clock,
  }) async {
    if (sessionId.isEmpty) return;
    final DateTime now = (clock ?? DateTime.now)();
    final String stamp = now.toUtc().toIso8601String();
    try {
      await db
          .into(db.partnerSessions)
          .insertOnConflictUpdate(
            PartnerSessionsCompanion.insert(
              id: sessionId,
              personaKey: personaKey,
              title: Value<String>(title),
              engineSessionId: Value<String?>(engineSessionId),
              createdAt: stamp,
              updatedAt: stamp,
            ),
          );
    } catch (error) {
      // 只记类型与稳定码：不记会话正文，也不记路径（日志纪律）。
      AppLogger.instance.w(
        '会话落库失败 session=$sessionId type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
  }

  /// 把「这条会话被归档了」落到 `partner_sessions.archived_at`（契约 `02` §2.8.4）。
  ///
  /// ## 为什么由壳侧写，而不是用宿主回执
  ///
  /// `session/archive` 的回执**只有集合、没有时间**；工具面看到的那串
  /// `archivedAt` 是 [SessionToolPort] 拿本机时钟现编的，与宿主何时真的归档
  /// 无关。而报告来源标注只认这一列（见 `lib/present/report_source_label.dart`），
  /// 所以时间只能由壳侧在归档成功之后自己记一笔。
  ///
  /// ## 三条语义
  ///
  /// - **只更新、不插入**：行是 [persistSession] 与 bundle 导入建的。这里凭空
  ///   插一行会造出 personaKey 填什么、标题是什么都不知道的「幽灵会话」。行不
  ///   存在就返回、只记一行 info。
  /// - **幂等，且不改写第一次的时间**：重复归档不该把 `archived_at` 往后推——
  ///   那是「第一次归档」的时刻，推后会让来源标注与真实时间线错位。已有值只动
  ///   `updatedAt`。
  /// - **写不进去不抛**：与 [persistSession] 同口径。归档本身已经成功，记账失败
  ///   不该让调用方看见失败。
  Future<void> markArchived({
    required PartnerDatabase db,
    required String sessionId,
    DateTime Function()? clock,
  }) async {
    if (sessionId.isEmpty) return;
    final String stamp = (clock ?? DateTime.now)().toUtc().toIso8601String();
    try {
      final PartnerSessionRow? row =
          await (db.select(db.partnerSessions)
                ..where((PartnerSessions t) => t.id.equals(sessionId)))
              .getSingleOrNull();
      if (row == null) {
        AppLogger.instance.i(
          '会话不在索引里，归档时间未记 session=$sessionId',
          tag: LogTag.db,
        );
        return;
      }
      final bool firstTime = (row.archivedAt ?? '').isEmpty;
      await (db.update(
        db.partnerSessions,
      )..where((PartnerSessions t) => t.id.equals(sessionId))).write(
        PartnerSessionsCompanion(
          archivedAt: firstTime
              ? Value<String>(stamp)
              : const Value<String>.absent(),
          updatedAt: Value<String>(stamp),
        ),
      );
    } catch (error) {
      // 只记会话 id 与类型：不记标题，也不记异常正文（日志纪律）。
      AppLogger.instance.w(
        '会话归档记账失败 session=$sessionId type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
  }

  /// 重命名一条已登记的自建会话（契约 `08` §8.4.1d）。
  ///
  /// - **只更新、不插入**（与 [markArchived] 同口径）：行不存在返回 `false`
  ///   并记一行 info（不记标题）；成功返回 `true`。
  /// - 通用重命名同时写 `updatedAt`（UTC ISO-8601 串，与 [persistSession]
  ///   同形），不写 `createdAt`。空串标题照写（列表侧会回退成「未命名会话」）。
  /// - [onlyActive] 是历史界面改标题的专用口：**只改标题，不动 `updatedAt`**。
  ///   列表排序与显示时间都依赖它，改标题不该把会话顶到最前面。
  Future<bool> renameSession({
    required PartnerDatabase db,
    required String sessionId,
    required String title,
    bool onlyActive = false,
    String? ownerPersonaKey,
    DateTime Function()? clock,
  }) async {
    if (sessionId.isEmpty || (onlyActive && ownerPersonaKey == null)) {
      return false;
    }
    Expression<bool> target(PartnerSessions table) {
      final id = table.id.equals(sessionId);
      return ownerPersonaKey == null
          ? id
          : id & localHistoryOwner(table, ownerPersonaKey);
    }

    final String stamp = (clock ?? DateTime.now)().toUtc().toIso8601String();
    try {
      final PartnerSessionRow? row = await (db.select(
        db.partnerSessions,
      )..where(target)).getSingleOrNull();
      if (row == null) {
        AppLogger.instance.i('会话不在索引里，标题未改 session=$sessionId', tag: LogTag.db);
        return false;
      }
      if (onlyActive && (row.archivedAt ?? '').trim().isNotEmpty) {
        return false;
      }
      final int changed =
          await (db.update(db.partnerSessions)..where(
                (PartnerSessions t) => onlyActive
                    ? target(t) & _sameArchiveStamp(t, row.archivedAt)
                    : target(t),
              ))
              .write(
                PartnerSessionsCompanion(
                  title: Value<String>(title),
                  // 历史界面只改标题：动 updatedAt 会改变列表排序与显示时间。
                  updatedAt: onlyActive
                      ? const Value<String>.absent()
                      : Value<String>(stamp),
                ),
              );
      return changed == 1;
    } catch (error) {
      // 只记会话 id 与类型：不记标题，也不记异常正文（日志纪律）。
      AppLogger.instance.w(
        '会话重命名失败 session=$sessionId type=${error.runtimeType}',
        tag: LogTag.db,
      );
      return false;
    }
  }

  /// Local UI needs proof of its own state change, not T10's best-effort receipt.
  Future<PartnerLocalSessionArchiveResult> archiveSessionLocally({
    required PartnerDatabase db,
    required String sessionId,
    required String ownerPersonaKey,
    DateTime Function()? clock,
  }) async {
    if (sessionId.isEmpty) return PartnerLocalSessionArchiveResult.failed;
    Expression<bool> target(PartnerSessions table) =>
        table.id.equals(sessionId) & localHistoryOwner(table, ownerPersonaKey);
    try {
      Future<PartnerSessionRow?> read() =>
          (db.select(db.partnerSessions)..where(target)).getSingleOrNull();
      final PartnerSessionRow? before = await read();
      if (before == null) return PartnerLocalSessionArchiveResult.failed;
      if ((before.archivedAt ?? '').trim().isNotEmpty) {
        return PartnerLocalSessionArchiveResult.alreadyArchived;
      }
      final String stamp = (clock ?? DateTime.now)().toUtc().toIso8601String();
      final int changed =
          await (db.update(db.partnerSessions)..where(
                (PartnerSessions t) =>
                    target(t) & _sameArchiveStamp(t, before.archivedAt),
              ))
              .write(
                PartnerSessionsCompanion(
                  archivedAt: Value<String>(stamp),
                  updatedAt: Value<String>(stamp),
                ),
              );
      if (changed == 1) return PartnerLocalSessionArchiveResult.archived;
      final PartnerSessionRow? after = await read();
      return (after?.archivedAt ?? '').trim().isNotEmpty
          ? PartnerLocalSessionArchiveResult.alreadyArchived
          : PartnerLocalSessionArchiveResult.failed;
    } on Object catch (error) {
      AppLogger.instance.w(
        '本地会话归档未写入 session=$sessionId type=${error.runtimeType}',
        tag: LogTag.db,
      );
      return PartnerLocalSessionArchiveResult.failed;
    }
  }

  // Compare the stored value, including legacy whitespace, before changing it.
  Expression<bool> _sameArchiveStamp(PartnerSessions table, String? stamp) =>
      stamp == null
      ? table.archivedAt.isNull()
      : table.archivedAt.equals(stamp);

  /// 在本地删除一条会话及其全部对话历史（契约 `08` §8.4.1d）。
  ///
  /// - **同一事务**删两处：`partner_sessions` 中该 id 的行、以及 `session_history`
  ///   中 `sessionId` 等于该 id 的全部行（`origin` 不限）。
  /// - 删完清内存登记：从 `_selfBuilt` 移除它，并清除 `_dispatcherOf` 中
  ///   值等于它的条目，避免已删会话继续作为 Worker 报告归属。
  /// - 仅删除当前伙伴的已归档行；不发任何宿主请求。
  Future<bool> deleteSessionLocally({
    required PartnerDatabase db,
    required String sessionId,
    required String ownerPersonaKey,
    required PartnerArchivedSessionVersion expected,
  }) async {
    if (!sessionId.startsWith('ses-') || expected.archivedAt.trim().isEmpty) {
      return false;
    }
    try {
      final bool deleted = await db.transaction<bool>(() async {
        final int removedSessions =
            await (db.delete(db.partnerSessions)..where(
                  (t) =>
                      t.id.equals(sessionId) &
                      localHistoryOwner(t, ownerPersonaKey) &
                      t.createdAt.equals(expected.createdAt) &
                      t.archivedAt.equals(expected.archivedAt),
                ))
                .go();
        if (removedSessions != 1) return false;
        await (db.delete(
          db.sessionHistory,
        )..where((SessionHistory t) => t.sessionId.equals(sessionId))).go();
        return true;
      });
      if (!deleted) return false;
      _clearLocalRegistration(sessionId);
      return true;
    } catch (error) {
      // 只记会话 id 与类型：不记正文，也不记异常原文（日志纪律）。
      AppLogger.instance.w(
        '会话本地删除失败 session=$sessionId type=${error.runtimeType}',
        tag: LogTag.db,
      );
      return false;
    }
  }

  void _clearLocalRegistration(String sessionId) {
    _selfBuilt.remove(sessionId);
    _dispatcherOf.removeWhere(
      (String _, String dispatcher) => dispatcher == sessionId,
    );
  }

  /// 登记「谁派的这条活」（RW-24 的归属键）。
  ///
  /// **生产调用点**：`lib/worker/assignment_service.dart` 的 `create`，
  /// 写完 Worker 行之后、返回之前。那正是「派活意向成立」的那一刻
  /// （`02` §2.14.3 步 1），归属从此刻起就是确定的。
  ///
  /// [dispatcherSessionId] 为主对话时**不登记自建**：主对话永远优先
  /// （见 [ownershipOf]），把它写进自建集合只会制造一个矛盾状态。
  void registerDispatcher({
    required String workerSessionId,
    required String? dispatcherSessionId,
  }) {
    if (workerSessionId.isEmpty) return;
    final String? dispatcher = dispatcherSessionId;
    if (dispatcher == null || dispatcher.isEmpty) return;
    _dispatcherOf[workerSessionId] = dispatcher;
    if (!PartnerSessionIds.isMainConversation(dispatcher)) {
      _selfBuilt.add(dispatcher);
    }
  }

  /// 换壳交接（`continuation_handoff`）后把派活归属同步重绑到继任会话 [newSessionId]。
  void rebindHandoff({
    required String oldSessionId,
    required String newSessionId,
    String? fallbackDispatcher,
  }) {
    final String oldId = oldSessionId.trim();
    final String newId = newSessionId.trim();
    if (oldId.isEmpty || newId.isEmpty || oldId == newId) return;
    registerSelfBuilt(newId);
    final String? dispatcher = _dispatcherOf[oldId] ?? fallbackDispatcher;
    if (dispatcher != null && dispatcher.trim().isNotEmpty) {
      registerDispatcher(
        workerSessionId: newId,
        dispatcherSessionId: dispatcher.trim(),
      );
    }
  }

  /// 某条 Worker 的派活方会话（未登记时返回 null，**不回落到 Worker 会话**）。
  ///
  /// **不回落是刻意的**：把「不知道归属」当成「归属 Worker 自己」会让报告
  /// 出现在一个用户打不开的会话里——那比「查不到」更难查。调用方拿到 null
  /// 时按 [SessionOwnership.unknown] 处理（[deliverableSessionId] 收敛到主对话），
  /// 并可在诊断里看到归属未登记这件事。
  ///
  /// **RW-24 的可观测性（2026-11-07）**：修复前这里是一句
  /// `_dispatcherOf[workerSessionId]`，键不存在就静默给 null——报告归属
  /// 丢了，日志里一个字都没有，只能靠人肉读代码猜。现在每次查不到都记一个
  /// 稳定原因码 [DispatcherLookup.sessionUnknown]（见 [dispatcherLookupOf]、
  /// [lastDispatcherLookupReason]），返回值语义不变（仍是 null），
  /// 因为调用方的 null 分支本来就是正确的收敛方向。
  String? dispatcherOf(String workerSessionId) =>
      dispatcherLookupOf(workerSessionId).dispatcherSessionId;

  /// 归属查询的完整结果：派活方 + 稳定原因码。
  ///
  /// 想在诊断里区分「没登记」和「登记了但对不上」时用这个；
  /// 只要派活方 id 的调用点继续用 [dispatcherOf]。
  ({String? dispatcherSessionId, String reason}) dispatcherLookupOf(
    String workerSessionId,
  ) {
    final String? dispatcher = _dispatcherOf[workerSessionId];
    if (dispatcher == null || dispatcher.isEmpty) {
      _unknownDispatcherLookups += 1;
      _lastDispatcherLookupReason = DispatcherLookup.sessionUnknown;
      _lastUnknownWorkerSessionId = workerSessionId;
      return (
        dispatcherSessionId: null,
        reason: DispatcherLookup.sessionUnknown,
      );
    }
    _lastDispatcherLookupReason = DispatcherLookup.ok;
    return (dispatcherSessionId: dispatcher, reason: DispatcherLookup.ok);
  }

  /// 最近一次归属查询的原因码（诊断读；初值 null 表示还没查过）。
  String? get lastDispatcherLookupReason => _lastDispatcherLookupReason;

  /// 本实例累计「查不到派活方」的次数（RW-24 的计数口径）。
  ///
  /// 非零不一定是 bug（未派过活的 Worker 也会命中），但**主对话派活后
  /// 仍然增长**就是归属确实丢了。
  int get unknownDispatcherLookups => _unknownDispatcherLookups;

  /// 最近一次查不到派活方的 Worker 会话 id（稳定 ID，不含用户正文）。
  String? get lastUnknownWorkerSessionId => _lastUnknownWorkerSessionId;

  String? _lastDispatcherLookupReason;
  String? _lastUnknownWorkerSessionId;
  int _unknownDispatcherLookups = 0;

  /// **正在跑的那一轮对话**所属的会话（由 `PartnerConversationRunner` 在
  /// 轮次内设置，轮次结束清空）。
  ///
  /// 它解决的是「派活时不知道该记谁的账」：`create_assignment` 是 Router 的
  /// 工具，工具本身拿不到「我在哪个会话里被调用」——这段上下文只在跑那一轮
  /// 的 runner 手里。`AssignmentService` 在缺少显式 `dispatcherSessionId` 时
  /// 读这里，比默认写死主对话准确。
  ///
  /// **它是「当前」而不是「归属」**：只在轮次内非空，不参与
  /// [ownershipOf] 的判定（那由 `_selfBuilt` 与库共同回答）。
  String? get currentDispatcherSession => _currentDispatcher;

  String? _currentDispatcher;

  /// 进入一轮对话：登记本轮所属会话。
  ///
  /// [sessionId] 为 null 或空时清空——「不知道」比「猜成主对话」更诚实，
  /// 调用方仍可回落到主对话（那是 [currentDispatcherSession] 的消费侧决定）。
  void beginTurn(String? sessionId) {
    _currentDispatcher = (sessionId == null || sessionId.isEmpty)
        ? null
        : sessionId;
  }

  /// 退出一轮对话。
  void endTurn() => _currentDispatcher = null;

  /// 从真源刷新（`worker_assignments` 里所有非归档行的 sessionId）。
  Future<void> refresh() async {
    _selfBuilt.addAll(await _reader(personaKey));
  }

  /// 某会话的身份。
  ///
  /// **主对话 id 永远优先**：万一有人把 `partner-main` 也写进了派活表
  /// （装配错误），仍按主对话处理——因为把主对话判成自建等于
  /// 全局触达彻底没有落点，那比掩盖一个装配错误更糟。
  SessionOwnership ownershipOf(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) {
      return SessionOwnership.main;
    }
    if (PartnerSessionIds.isMainConversation(sessionId)) {
      return SessionOwnership.main;
    }
    return _selfBuilt.contains(sessionId)
        ? SessionOwnership.selfBuilt
        : SessionOwnership.unknown;
  }

  bool isSelfBuilt(String sessionId) =>
      ownershipOf(sessionId) == SessionOwnership.selfBuilt;

  /// 触达可投递的会话（RW-21 的可执行形式）。
  ///
  /// 自建会话与未登记会话都**不**返回它自己：未登记的按「不许接全局触达」
  /// 处理，因为漏登记（而不是漏投递）才是历史故障形态——
  /// 少弹一条是可恢复的，弹错地方是用户能直接看见的事故。
  String deliverableSessionId(String? sessionId) {
    final String id = sessionId?.trim() ?? '';
    if (id.isEmpty) return mainSessionId;
    if (PartnerSessionIds.isMainConversation(id)) return id;
    if (_selfBuilt.contains(id)) return mainSessionId;
    // 未登记不猜归属：保留原范围交给调用方按已核实伙伴处理。
    return id;
  }

  /// 只从库里的既有归属证明返回唯一伙伴键；缺失或互相矛盾都返回 null。
  Future<String?> verifiedPersonaOf(String sessionId) async {
    final String id = sessionId.trim();
    if (id.isEmpty) return null;
    final String? fromAddress = PartnerSessionIds.personaKeyOfMainConversation(
      id,
    );
    if (fromAddress != null) return fromAddress;
    final PartnerDatabase? db = _db;
    if (db != null) {
      final Set<String> personas = <String>{};
      try {
        final List<PartnerSessionRow> sessions = await (db.select(
          db.partnerSessions,
        )..where((PartnerSessions table) => table.id.equals(id))).get();
        for (final PartnerSessionRow row in sessions) {
          final String key = row.personaKey.trim();
          if (key.isNotEmpty) personas.add(key);
        }
        final List<WorkerAssignmentRow> rows = await (db.select(
          db.workerAssignments,
        )..where((table) => table.sessionId.equals(id))).get();
        for (final WorkerAssignmentRow row in rows) {
          final String key = row.personaKey.trim();
          if (key.isNotEmpty) personas.add(key);
        }
      } on Object {
        return null;
      }
      if (personas.isEmpty) return null;
      return personas.length == 1 ? personas.single : null;
    }
    if (!_selfBuilt.contains(id)) return null;
    final String key = personaKey.trim();
    return key.isEmpty ? null : PartnerPersonaKeys.resolve(key);
  }

  static Future<List<String>> _emptyReader(String _) async => <String>[];
  static Future<List<String>> Function(String) _storeReader(
    PartnerDatabase db,
    String personaKey,
  ) {
    final WorkerAssignmentStore store = WorkerAssignmentStore(db: db);
    return (String key) async {
      final List<WorkerAssignmentRow> rows = await store.listForPersona(key);
      return <String>[for (final WorkerAssignmentRow r in rows) r.sessionId];
    };
  }
}
