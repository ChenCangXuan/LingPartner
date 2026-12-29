/// 承诺登记的落库实现（批 D3，债 D64；契约 `02` §2.12.4、`09` §9.1.2、§9.6.2）。
///
/// 表在 [SpeakPromises]（伙伴域库 `PartnerDb.partner`，19 版），本类只做四件事：
/// 幂等登记、兑现、按人格查、按容量/保留期删。判定逻辑不在这里——
/// 「同 id 不覆盖、满 200 丢最早登记、已兑现保留 6 小时」全在
/// `lib/router/speak_promise_ledger.dart::SpeakPromiseLedger`，本类只提供原子操作。
///
/// ## 两条与 `routine_store.dart` 一致的不变量
///
/// 1. **时间一律 UTC 的 ISO 串，且截到毫秒**：见 [isoUtc]（直接复用
///    `RoutineStore.isoUtc`，不另写一份）。微秒非零时 `toIso8601String` 会输出
///    6 位小数，串长不等就破坏了「等长串字典序 == 时间序」。
/// 2. **比较留给 SQL、不把列转成时间**：等长串的字典序即时间序，
///    `at_utc <= ?` 能走索引；写 `datetime(at_utc)` 等于放弃索引。
///
/// ## 异常处理
///
/// 每个方法各自 try/catch：库不可用（锁冲突、库文件损坏、迁移没跑到）时
/// 返回「没有 / 0 / false」并记一条 WARN（只记异常类型名与 id，**不记
/// `toString()`**，AGENTS §9 / 契约 `13` §13.5），绝不向上抛——
/// 承诺登记是副产物，不该让它把开口的主流程炸掉。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/contracts/speak_promise_storage.dart';
import '../../core/logging/app_logger.dart';
import 'databases.dart';
import 'routine_store.dart';

/// `speak_promises` 表的仓储。
class SpeakPromiseStore
    implements SpeakPromiseStorage, ScopedSpeakPromiseStorage {
  SpeakPromiseStore({required this.database});

  final PartnerDatabase database;

  static const String _scopedPrefix = '__speak_promise_v1__:';

  /// 时间列的唯一写法：UTC、截到毫秒（复用 `RoutineStore.isoUtc`）。
  static String isoUtc(DateTime at) => RoutineStore.isoUtc(at);

  @override
  Future<bool> upsertIfAbsent(SpeakPromise promise) async {
    try {
      return await database.transaction(() async {
        // 逻辑 id 先占裸行，跨伙伴撞号时才落带伙伴编码的行 id；旧库已有
        // 的裸 id 行因此保持可读、可兑现，同时乙不会再被甲的裸行挡住。
        final String scopedId = _scopedId(promise.personaKey, promise.id);
        final List<SpeakPromiseRow> existing =
            await (database.select(database.speakPromises)
                  ..where(
                    ($SpeakPromisesTable t) =>
                        t.id.equals(promise.id) | t.id.equals(scopedId),
                  ))
                .get();
        if (existing.any((SpeakPromiseRow row) =>
            row.personaKey == promise.personaKey)) {
          return false;
        }
        final bool rawOccupied = existing.any(
          (SpeakPromiseRow row) => row.id == promise.id,
        );
        final String rowId =
            rawOccupied && promise.personaKey.trim().isNotEmpty
            ? scopedId
            : promise.id;
        await database
            .into(database.speakPromises)
            .insert(
              _toInsert(promise, rowId: rowId),
              mode: InsertMode.insertOrIgnore,
            );
        return true;
      });
    } catch (error) {
      _logFailure('upsert', error, id: promise.id);
      return false;
    }
  }

  @override
  Future<bool> markKept(String id, DateTime at) async {
    try {
      final int changed =
          await (database.update(database.speakPromises)
                ..where(
                  ($SpeakPromisesTable t) => t.id.equals(id) & t.keptAtUtc.isNull(),
                ))
              .write(SpeakPromisesCompanion(keptAtUtc: Value<String?>(isoUtc(at))));
      return changed > 0;
    } catch (error) {
      _logFailure('keep', error, id: id);
      return false;
    }
  }

  @override
  Future<bool> markKeptForPersona({
    required String personaKey,
    required String id,
    required DateTime at,
  }) async {
    try {
      final String scopedId = _scopedId(personaKey, id);
      final int changed =
          await (database.update(database.speakPromises)
                ..where(
                  ($SpeakPromisesTable t) =>
                      t.personaKey.equals(personaKey) &
                      (t.id.equals(id) | t.id.equals(scopedId)) &
                      t.keptAtUtc.isNull(),
                ))
              .write(SpeakPromisesCompanion(keptAtUtc: Value<String?>(isoUtc(at))));
      return changed > 0;
    } catch (error) {
      _logFailure('keep', error, id: id);
      return false;
    }
  }

  @override
  Future<List<SpeakPromise>> listDue({
    required String personaKey,
    required DateTime now,
  }) async {
    try {
      final List<SpeakPromiseRow> rows =
          await (database.select(database.speakPromises)..where(
                ($SpeakPromisesTable t) =>
                    t.personaKey.equals(personaKey) &
                    t.keptAtUtc.isNull() &
                    t.atUtc.isSmallerOrEqualValue(isoUtc(now)),
              )
              ..orderBy(<OrderingTerm Function($SpeakPromisesTable)>[
                ($SpeakPromisesTable t) => OrderingTerm.asc(t.atUtc),
                ($SpeakPromisesTable t) => OrderingTerm.asc(t.id),
              ]))
              .get();
      return <SpeakPromise>[for (final SpeakPromiseRow r in rows) _toModel(r)];
    } catch (error) {
      _logFailure('due', error);
      return const <SpeakPromise>[];
    }
  }

  @override
  Future<List<SpeakPromise>> listPending({
    required String personaKey,
    String? worklineId,
  }) async {
    try {
      final List<SpeakPromiseRow> rows =
          await (database.select(database.speakPromises)..where(
                ($SpeakPromisesTable t) =>
                    t.personaKey.equals(personaKey) &
                    t.keptAtUtc.isNull() &
                    (worklineId == null
                        ? t.worklineId.isNull()
                        : t.worklineId.equals(worklineId)),
              )
              ..orderBy(<OrderingTerm Function($SpeakPromisesTable)>[
                ($SpeakPromisesTable t) => OrderingTerm.asc(t.atUtc),
                ($SpeakPromisesTable t) => OrderingTerm.asc(t.id),
              ]))
              .get();
      return <SpeakPromise>[for (final SpeakPromiseRow r in rows) _toModel(r)];
    } catch (error) {
      _logFailure('pending', error);
      return const <SpeakPromise>[];
    }
  }

  @override
  Future<int> pendingCount(String personaKey) =>
      _count(personaKey: personaKey, onlyUnkept: true);

  @override
  Future<int> countAll(String personaKey) =>
      _count(personaKey: personaKey, onlyUnkept: false);

  Future<int> _count({
    required String personaKey,
    required bool onlyUnkept,
  }) async {
    try {
      final Expression<int> counter = database.speakPromises.id.count();
      final Expression<bool> filter =
          database.speakPromises.personaKey.equals(personaKey) &
          (onlyUnkept
              ? database.speakPromises.keptAtUtc.isNull()
              : const Constant<bool>(true));
      final List<TypedResult> rows =
          await (database.selectOnly(database.speakPromises)
                ..addColumns(<Expression<Object>>[counter])
                ..where(filter))
              .get();
      final TypedResult? row = rows.isEmpty ? null : rows.first;
      final int? total = row?.read<int>(counter);
      return total ?? 0;
    } catch (error) {
      _logFailure(onlyUnkept ? 'pendingCount' : 'countAll', error);
      return 0;
    }
  }

  @override
  Future<String?> oldestRegisteredId(String personaKey) async {
    try {
      final SpeakPromiseRow? row =
          await (database.select(database.speakPromises)
                ..where(
                  ($SpeakPromisesTable t) => t.personaKey.equals(personaKey),
                )
                ..orderBy(<OrderingTerm Function($SpeakPromisesTable)>[
                  // 按登记时刻：丢的是最早许下的那句，不是最早到期的提醒。
                  ($SpeakPromisesTable t) => OrderingTerm.asc(t.registeredAtUtc),
                  ($SpeakPromisesTable t) => OrderingTerm.asc(t.id),
                ])
                ..limit(1))
              .getSingleOrNull();
      return row == null ? null : _logicalId(row.id);
    } catch (error) {
      _logFailure('oldest', error);
      return null;
    }
  }

  @override
  Future<void> deleteById(String id) async {
    try {
      await (database.delete(database.speakPromises)
            ..where(($SpeakPromisesTable t) => t.id.equals(id)))
          .go();
    } catch (error) {
      _logFailure('delete', error, id: id);
    }
  }

  @override
  Future<void> deleteForPersona({
    required String personaKey,
    required String id,
  }) async {
    try {
      final String scopedId = _scopedId(personaKey, id);
      await (database.delete(database.speakPromises)
            ..where(
              ($SpeakPromisesTable t) =>
                  t.personaKey.equals(personaKey) &
                  (t.id.equals(id) | t.id.equals(scopedId)),
            ))
          .go();
    } catch (error) {
      _logFailure('delete', error, id: id);
    }
  }

  @override
  Future<int> deleteKeptBefore(DateTime cutoff) async {
    try {
      return await (database.delete(database.speakPromises)..where(
            ($SpeakPromisesTable t) =>
                t.keptAtUtc.isNotNull() &
                t.keptAtUtc.isSmallerThanValue(isoUtc(cutoff)),
          ))
          .go();
    } catch (error) {
      _logFailure('expire', error);
      return 0;
    }
  }

  /// 删整表，**跨人格**：接口无 personaKey 参，故不做人格过滤。
  ///
  /// 生产链没有调用者（`register` / `expire` 走 `deleteById` 与
  /// `deleteKeptBefore`），只为测试隔离存在；真要按人格清，先 `listPending`
  /// 再逐条 `deleteById`，不要指望这里。
  @override
  Future<void> clear() async {
    try {
      await database.delete(database.speakPromises).go();
    } catch (error) {
      _logFailure('clear', error);
    }
  }

  SpeakPromise _toModel(SpeakPromiseRow row) => SpeakPromise(
    id: _logicalId(row.id),
    personaKey: row.personaKey,
    at: DateTime.parse(row.atUtc),
    reason: row.reason,
    registeredAt: DateTime.parse(row.registeredAtUtc),
    worklineId: row.worklineId,
    keptAt: row.keptAtUtc == null ? null : DateTime.parse(row.keptAtUtc!),
  );

  Insertable<SpeakPromiseRow> _toInsert(SpeakPromise p, {required String rowId}) =>
      SpeakPromisesCompanion.insert(
        id: rowId,
        personaKey: p.personaKey,
        atUtc: isoUtc(p.at),
        reason: p.reason,
        registeredAtUtc: isoUtc(p.registeredAt),
        worklineId: Value<String?>(p.worklineId),
        keptAtUtc: Value<String?>(p.keptAt == null ? null : isoUtc(p.keptAt!)),
      );

  static String _scopedId(String personaKey, String id) {
    final String persona = personaKey.trim();
    if (persona.isEmpty) return id;
    return '$_scopedPrefix${base64Url.encode(utf8.encode(persona))}:$id';
  }

  static String _logicalId(String rowId) {
    if (!rowId.startsWith(_scopedPrefix)) return rowId;
    final int separator = rowId.indexOf(':', _scopedPrefix.length);
    if (separator < 0) return rowId;
    try {
      final String encoded = rowId.substring(_scopedPrefix.length, separator);
      final String persona = utf8.decode(base64Url.decode(encoded));
      if (persona.trim().isEmpty) return rowId;
      return rowId.substring(separator + 1);
    } on FormatException {
      return rowId;
    }
  }

  void _logFailure(String op, Object error, {String? id}) {
    AppLogger.instance.w(
      '承诺存取失败 op=$op id=${id ?? '-'} ${AppLogger.summarizeError(error)}',
      tag: LogTag.db,
    );
  }
}
