/// 例行任务的落库实现（契约 `06` §6.2.4、`02` §2.9；M6）。
///
/// ## 这一层只做存取，不做语义判断
///
/// 「到点没到点」「该不该补跑」「派活被拒要不要推进」全部属于调度与端口的
/// 判据（见施工计划 W3-1 / W4-1）。仓储如果也判一遍，同一判据就有了两份实现，
/// 而两份实现迟早会漂移——历史形态是「内存里判对了、库这边漏改」，表现成
/// 「界面上取消了，调度器还在跑」。
///
/// ## 时间列一律 TEXT，且**只经 [isoUtc] 落库**
///
/// `routines` 的时刻列是 TEXT（见 `tables.dart` 的 `Routines` 注释）。
/// 之所以能拿字符串直接比大小，靠的是两条不变量：
///
/// 1. **一律 UTC**（`toUtc()`），不带本地时区偏移——带偏移的串按字典序排
///    会把 `+08:00` 的 09:00 排到 `Z` 的 08:00 后面，时间序直接错；
/// 2. **一律截到毫秒**。Dart 的 `toIso8601String()` 在微秒非零时输出 6 位
///    小数、为零时输出 3 位，两种长度的串按字典序比会在小数位上错位
///    （`...00.000123Z` 会排到 `...00.000Z` 前面，而它其实更晚）。
///
/// 两条都满足后，所有串等长且形态固定（`yyyy-MM-ddTHH:mm:ss.sssZ`），
/// 字典序即时间序，`dueBefore` 才能在 SQL 里直接拿串比串，不必把列转成
/// 时间再比（TEXT 列上做时间函数等于放弃索引）。
///
/// **新增写入路径必须走 [isoUtc]**，绕过它写进来的行会让上面这条不变量失效。
library;

import 'package:drift/drift.dart';

import '../../core/logging/app_logger.dart';
import 'databases.dart';

/// 例行任务仓储（`routines` 表的唯一写入口）。
class RoutineStore {
  RoutineStore({required this.database});

  final PartnerDatabase database;

  /// 时刻 → 落库串（UTC、毫秒精度）。
  ///
  /// 公开是为了让端口层（W3）返回的 `nextOccurrenceUtc` 与本类的写入用同一
  /// 个规范化函数——两边各写一份格式化，读回来就比不上了。
  static String isoUtc(DateTime at) {
    final DateTime utcMs = DateTime.fromMillisecondsSinceEpoch(
      at.toUtc().millisecondsSinceEpoch,
      isUtc: true,
    );
    return utcMs.toIso8601String();
  }

  // ---------------------------------------------------------------------------
  // 写
  // ---------------------------------------------------------------------------

  /// 落一条新任务。
  ///
  /// **纯 `insert`，不是覆盖**：`id` 是 `rtn_<epochMillis>` 形态的
  /// 一次性身份，同 id 再写一次只可能是调用方把同一个 id 用了两次（生成器
  /// 撞号），那是缺陷，不该被静默覆盖成「成功」。
  Future<void> insert(RoutineRow row) async {
    try {
      await database.transaction(() async {
        await database.into(database.routines).insert(row);
      });
    } catch (error) {
      _logFailure('insert', error, id: row.id);
    }
  }

  /// 取消（`active` 置 0，**行保留**）。
  ///
  /// 保留行是为了回答「这条任务后来为什么不见了」——删掉就只剩现象。
  ///
  /// **`WHERE active = 1` 让重复取消成为空操作**：首次取消的
  /// `cancelledAt` 与 `cancelReason` 因此不会被后来的调用覆盖
  /// （端口层要求「幂等成功且保留首次取消时刻」，幂等落在这里，端口不必先读一遍）。
  Future<void> markCancelled({
    required String id,
    required DateTime atUtc,
    String reason = '',
  }) async {
    try {
      await database.transaction(() async {
        await (database.update(
          database.routines,
        )..where((t) => t.id.equals(id) & t.active.equals(1))).write(
          RoutinesCompanion(
            active: const Value<int>(0),
            cancelledAt: Value<String?>(isoUtc(atUtc)),
            cancelReason: Value<String>(reason),
          ),
        );
      });
    } catch (error) {
      _logFailure('markCancelled', error, id: id);
    }
  }

  /// 记一次真正跑起来：`lastRunAt` 置为 [atUtc]、`runCount` 加一。
  ///
  /// **加一写在 SQL 里**（`run_count = run_count + 1`）而不是「先读再写」：
  /// 两次派活挨得很近时，先读再写会把两次合并成一次，用户看到「跑过 3 次」
  /// 而实际派了 4 次。库层自增没有这个窗口。
  ///
  /// **只有真正派活成功才该调它**（端口层 `queued` 分支）；`rejected` /
  /// `no_port` 不许调——`runCount` 是「跑过几次」的读数，不是「试过几次」。
  Future<void> bumpRun({required String id, required DateTime atUtc}) async {
    try {
      await database.transaction(() async {
        await database.customUpdate(
          'UPDATE routines SET last_run_at = ?, run_count = run_count + 1 '
          'WHERE id = ?',
          variables: <Variable<Object>>[
            Variable<String>(isoUtc(atUtc)),
            Variable<String>(id),
          ],
          updates: <ResultSetImplementation<HasResultSet, dynamic>>{
            database.routines,
          },
        );
      });
    } catch (error) {
      _logFailure('bumpRun', error, id: id);
    }
  }

  /// 推进下次触发时刻（调度 tick 与 cancel 之后的排程落点）。
  ///
  /// **不动 `active`、不动 `enabled`**：推进时刻只改计划，不改这条任务
  /// 的存亡与用户开关。三者合一会让「补跑推进」顺手把取消的行复活。
  Future<void> updateNextOccurrence({
    required String id,
    required DateTime nextUtc,
  }) async {
    try {
      await database.transaction(() async {
        await (database.update(
          database.routines,
        )..where((t) => t.id.equals(id))).write(
          RoutinesCompanion(
            nextOccurrenceUtc: Value<String>(isoUtc(nextUtc)),
          ),
        );
      });
    } catch (error) {
      _logFailure('updateNextOccurrence', error, id: id);
    }
  }

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  /// 按 id 取一行（不存在或读失败都回 `null`）。
  Future<RoutineRow?> findById(String id) async {
    try {
      return await (database.select(
        database.routines,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
    } catch (error) {
      _logFailure('findById', error, id: id);
      return null;
    }
  }

  /// 分页取某伙伴的任务（**按创建时刻倒序，新的在前**）。
  ///
  /// 次序里带 `id` 作第二键：同一毫秒创建的两行若只按 `createdAt` 排，
  /// 两次查询的次序可能不同，而调用方的游标是**偏移量**（`^o:(\d+)$` 形态），
  /// 次序不稳会让翻页重复或漏行。
  Future<List<RoutineRow>> listPage({
    required String personaKey,
    required bool activeOnly,
    required int limit,
    int offset = 0,
  }) async {
    try {
      final SimpleSelectStatement<$RoutinesTable, RoutineRow> query =
          database.select(database.routines)
            ..where((t) => t.personaKey.equals(personaKey))
            ..orderBy(<OrderingTerm Function($RoutinesTable)>[
              (t) => OrderingTerm.desc(t.createdAt),
              (t) => OrderingTerm.asc(t.id),
            ])
            ..limit(limit, offset: offset);
      if (activeOnly) {
        query.where((t) => t.active.equals(1));
      }
      return await query.get();
    } catch (error) {
      _logFailure('listPage', error);
      return const <RoutineRow>[];
    }
  }

  /// 某伙伴**到点**的任务（`active = 1` 且 `next_occurrence_utc <= now`），
  /// 按下次触发时刻升序。
  ///
  /// **`enabled` 不在这里筛**：它是用户开关，属于上层语义（关掉的任务是否
  /// 仍要出现在「到点」里由调度与端口裁定），仓储只回答「库里哪些行到点了」。
  /// 判据与返回类型按施工计划 W2-5 与计划审核第 1 条（必须返行，不是计数）——
  /// 调度 tick 要拿「`nextOccurrenceUtc` 最大」的那条去补跑，计数型返回值
  /// 根本不够用。
  ///
  /// **比较是串与串**（列是 TEXT）：见文件头两条不变量，等长 UTC 毫秒串的
  /// 字典序即时间序，因此这里不把列转成时间再比——那会让
  /// `ix_routines_active_next` 失效。
  Future<List<RoutineRow>> dueBefore({
    required String personaKey,
    required DateTime nowUtc,
  }) async {
    try {
      final String nowIso = isoUtc(nowUtc);
      return await (database.select(database.routines)
            ..where(
              (t) =>
                  t.personaKey.equals(personaKey) &
                  t.active.equals(1) &
                  t.nextOccurrenceUtc.isSmallerOrEqualValue(nowIso),
            )
            ..orderBy(<OrderingTerm Function($RoutinesTable)>[
              (t) => OrderingTerm.asc(t.nextOccurrenceUtc),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();
    } catch (error) {
      _logFailure('dueBefore', error);
      return const <RoutineRow>[];
    }
  }

  /// 只记异常类型名与任务 id，**不记 `toString()`**：异常文本常带用户正文
  /// 与完整路径（`AGENTS` §9；契约 `13` §13.5）。
  void _logFailure(String op, Object error, {String? id}) {
    AppLogger.instance.w(
      'routine 存取失败 op=$op id=${id ?? '-'} ${AppLogger.summarizeError(error)}',
      tag: LogTag.db,
    );
  }
}
