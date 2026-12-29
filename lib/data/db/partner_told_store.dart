/// 已说过台账的存取实现（契约 `02` §2.12.1、`09` §9.1.2）。
///
/// ## 这张台账只回答一个问题的前一半
///
/// 「这句是不是刚说过了」：本类只给「查命中且未过期」与「落一行」，至于
/// *什么时候该查*——只有系统唤醒带报告 state 与 summary 时才查——属于运行器的
/// 判据（W3-3 裁定），仓储再判一遍就会有两份实现。
///
/// ## 两个窗口是两条不同的命
///
/// [PartnerToldStorage.suppressWindow]（24 小时）管**复读抑制**：窗口内同
/// `(session_id, state, summary_hash)` 命中即不再上屏；
/// [PartnerToldStorage.retention]（14 天）管**行还能活多久**：`expires_at = told_at + 14 天`，
/// 读取一律按 `expires_at` 过滤。
///
/// **物理删除目前没有清理链接管**（本仓现状：没有 delete/purge 入口），过期行
/// 只靠读取过滤挡住；契约写的是「物理删除交给既有清理链，不新增定时任务」，
/// 所以这里不补定时器，也不假装有清理器——接入清理链时补一个删除入口即可。
///
/// ## 时间列一律 TEXT，且只经 [RoutineStore.isoUtc] 落库
///
/// 与 `routines` 同一套不变量：一律 UTC、一律截到毫秒，串等长且形态固定，
/// 才能拿字符串直接比大小（`told_at >=`、`expires_at >`），不必在 TEXT 列上做
/// 时间函数而丢掉索引。绕过 [RoutineStore.isoUtc] 写进来的行会让字典序即时间序
/// 这条不变量失效。
library;

import 'package:drift/drift.dart';

import '../../core/logging/app_logger.dart';
import 'databases.dart';
import 'routine_store.dart';
import 'tables.dart';

/// 台账里的一行（读出去给调用方看的最小形态）。
class PartnerToldRecord {
  const PartnerToldRecord({
    required this.sessionId,
    required this.state,
    required this.summaryHash,
    required this.toldAt,
    required this.expiresAt,
  });

  /// 会话 id。
  final String sessionId;

  /// 说这句话时的状态（闭集 wire 值）。
  final String state;

  /// 摘要哈希（复读比对键）。
  final String summaryHash;

  /// 说过的时刻。
  final DateTime toldAt;

  /// 过期时刻。
  final DateTime expiresAt;

  /// 到 [now] 这一行是否已过期（`expires_at` 到点或已过）。
  bool isExpiredAt(DateTime now) => !now.isBefore(expiresAt);
}

/// 已说过台账的端口。
///
/// 运行器只依赖这个接口，不依赖 drift（单测可以给内存实现）。
abstract interface class PartnerToldStorage {
  /// 复读抑制窗口：窗口内同 `(session_id, state, summary_hash)` 视为说过。
  static const Duration suppressWindow = Duration(hours: 24);

  /// 行的留存期：`expires_at = told_at + 本值`。
  static const Duration retention = Duration(days: 14);

  /// [now] 往前 [suppressWindow] 内，同三元组是否已经说过；
  /// 若提供了 [reportSeq]，同时校验该会话下是否已有 `mission_ack:*` 水位线 `>= reportSeq`。
  Future<bool> alreadyTold({
    required String sessionId,
    required String state,
    required String summaryHash,
    required DateTime now,
    int? reportSeq,
  });

  /// 落一行（同三元组再写覆盖，不报错；覆盖会刷新 `told_at`）。
  Future<void> markTold({
    required String personaKey,
    required String sessionId,
    required String state,
    required String summaryHash,
    required DateTime at,
  });

  /// 读一条会话下所有未过期的行（按 `told_at` 倒序）。
  Future<List<PartnerToldRecord>> listUnexpired({
    required String sessionId,
    required DateTime now,
  });
}

/// `partner_told_ledger` 表的唯一实现。
class PartnerToldLedgerStore implements PartnerToldStorage {
  PartnerToldLedgerStore({required this.database});

  final PartnerDatabase database;

  @override
  Future<bool> alreadyTold({
    required String sessionId,
    required String state,
    required String summaryHash,
    required DateTime now,
    int? reportSeq,
  }) async {
    try {
      final String windowStart = RoutineStore.isoUtc(
        now.subtract(PartnerToldStorage.suppressWindow),
      );
      final List<PartnerToldLedgerRow> rows = await (database.select(
        database.partnerToldLedger,
      )..where(
          (PartnerToldLedger t) =>
              t.sessionId.equals(sessionId) &
              t.state.equals(state) &
              // **严格大于窗口起点**（`now - told_at < 24 小时`，§2.12.1 行 881
              // 的字面口径）：正好满 24 小时即已出窗，可以再说一次。用闭区间
              // 会让抑制窗悄悄多出一刹那，且与契约的「<」不再逐字对应。
              t.summaryHash.equals(summaryHash) &
              t.toldAt.isBiggerThanValue(windowStart),
        ))
          .get();
      if (rows.isNotEmpty) return true;
      if (reportSeq != null && reportSeq >= 0) {
        final String nowUtc = RoutineStore.isoUtc(now);
        final List<PartnerToldLedgerRow> ackRows = await (database.select(
          database.partnerToldLedger,
        )..where(
            (PartnerToldLedger t) =>
                t.sessionId.equals(sessionId) &
                t.state.like('mission_ack:%') &
                t.expiresAt.isBiggerThanValue(nowUtc),
          ))
            .get();
        for (final PartnerToldLedgerRow ackRow in ackRows) {
          final String hash = ackRow.summaryHash;
          if (!hash.startsWith('watermark:')) continue;
          final int? wm = int.tryParse(hash.substring('watermark:'.length));
          if (wm != null && wm >= reportSeq) {
            return true;
          }
        }
      }
      return false;
    } catch (error) {
      // 读失败按「没说过」处理：宁可多上屏一次，也别因为台账把报告吞掉。
      _logFailure('alreadyTold', error, sessionId: sessionId);
      return false;
    }
  }

  @override
  Future<void> markTold({
    required String personaKey,
    required String sessionId,
    required String state,
    required String summaryHash,
    required DateTime at,
  }) async {
    try {
      await database.into(database.partnerToldLedger).insert(
        PartnerToldLedgerCompanion.insert(
          personaKey: personaKey,
          sessionId: sessionId,
          state: state,
          summaryHash: summaryHash,
          toldAt: RoutineStore.isoUtc(at),
          expiresAt: RoutineStore.isoUtc(
            at.add(PartnerToldStorage.retention),
          ),
        ),
        // 唯一索引 `ux_partner_told` 建在 (session_id, state, summary_hash) 上：
        // 同三元组再写就是「又说了一次」，覆盖成新时刻即可，不必先查后写。
        mode: InsertMode.insertOrReplace,
      );
    } catch (error) {
      _logFailure('markTold', error, sessionId: sessionId);
    }
  }

  @override
  Future<List<PartnerToldRecord>> listUnexpired({
    required String sessionId,
    required DateTime now,
  }) async {
    try {
      final String nowUtc = RoutineStore.isoUtc(now);
      final List<PartnerToldLedgerRow> rows = await (database.select(
        database.partnerToldLedger,
      )..where(
          (PartnerToldLedger t) =>
              t.sessionId.equals(sessionId) &
              t.expiresAt.isBiggerThanValue(nowUtc),
        )
          ..orderBy(<OrderClauseGenerator<PartnerToldLedger>>[
            (PartnerToldLedger t) => OrderingTerm.desc(t.toldAt),
            (PartnerToldLedger t) => OrderingTerm.desc(t.id),
          ]))
          .get();
      return <PartnerToldRecord>[
        for (final PartnerToldLedgerRow row in rows)
          PartnerToldRecord(
            sessionId: row.sessionId,
            state: row.state,
            summaryHash: row.summaryHash,
            toldAt: DateTime.parse(row.toldAt),
            expiresAt: DateTime.parse(row.expiresAt),
          ),
      ];
    } catch (error) {
      _logFailure('listUnexpired', error, sessionId: sessionId);
      return const <PartnerToldRecord>[];
    }
  }

  /// 台账读写失败一律降级成 WARN：台账是锦上添花，坏了不许挡住对话。
  void _logFailure(String op, Object error, {required String sessionId}) {
    AppLogger.instance.w(
      '已说过台账失败 op=$op session=$sessionId ${AppLogger.summarizeError(error)}',
      tag: LogTag.db,
    );
  }
}
