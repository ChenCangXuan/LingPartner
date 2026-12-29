import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../data/db/databases.dart';
import '../data/db/record_tables_v2.dart';
import '../writechain/payload_hash.dart' show CanonicalJson;
import 'write_ledger_ids.dart';

/// 记录域的单步提交（契约 `06:56`、`06:97`、`06:120`；W2a）。
///
/// ## 为什么记录域要单独一个提交器
///
/// 契约 `06:120` 的边界：
/// > 我们有三套承载业务事实与账本的独立 SQLite 文件（`dshpartner_partner` /
/// > `dshpartner_task` / `dshpartner_records`）。**"域账本与业务行同事务"
/// > 只在同一文件内成立**：task 步骤的账本行在 `dshpartner_task` 里，
/// > records 步骤的账本行在 `dshpartner_records` 里。
///
/// 所以记录域不能用 `TaskBatchCommitter`——后者持有 `TaskDatabase`，
/// 拿不到 `dshpartner_records.db` 的账本表。
///
/// ## 与 `TaskBatchCommitter` 的关系
///
/// 两者是**同构**的域提交器：同一个 `commit(planId, steps)` 形状、
/// 同一个 `operationId = plan:<planId>:<stepIndex>` 格式、
/// 同一个「整批事务 + 每步写账本」纪律。
///
/// 差异只在业务表与账本表的物理位置。这正是契约要求的形态——
/// 域间不共享事务，但共享**格式**。
///
/// ## 本文件不做什么
///
/// - 不做读守卫（那是 `RecordRepository` 的事，它在调用本类之前已经校验过）
/// - 不做类型门禁（那是 `RecordTypeGate` 的事，同上）
/// - 不跨域（只碰 `dshpartner_records` 里的表）
class RecordBatchCommitter {
  RecordBatchCommitter({
    required this.database,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final RecordsDatabase database;
  final DateTime Function() _clock;

  /// 提交一批记录步骤（**整批成功或整批失败**）。
  ///
  /// 任一步失败 → 整个事务回滚 → 返回 `ok=false` + 稳定码 + 失败步骤下标。
  /// **绝不**「跳过失败步继续写其余步」：半截写入比没有写入难清理。
  Future<RecordBatchResult> commit({
    required String planId,
    required List<RecordCommitStep> steps,
  }) async {
    final List<String> committed = <String>[];
    final List<String> attempted = <String>[];
    int? failedStep;

    try {
      await database.transaction(() async {
        for (final RecordCommitStep step in steps) {
          failedStep = step.stepIndex;

          // ---- 写前查账本（W3-1 §4.5：幂等防重）----
          //
          // 同一 `(planId, stepIndex)` 已经提交过就**跳过写入**，只把真实 ID
          // 从账本还原出来计入回执。判据是账本行的 `status == 'committed'`：
          // 只有成功过的步才可跳过，失败/待定的步必须重跑。
          //
          // **只还原 ID，不还原业务字段**：账本只有六列，没有 payload。
          // 想「顺手把标题也从账本读回来」是拿旁路当主路，迟早写出一个
          // 与业务行不一致的幽灵记录。
          final WriteLedgerRecordsRow? seen =
              await (database.select(database.writeLedgerRecords)..where(
                    ($WriteLedgerRecordsTable t) => t.operationId.equals(
                      'plan:$planId:${step.stepIndex}',
                    ),
                  ))
                  .getSingleOrNull();
          if (seen != null && seen.status == 'committed') {
            committed.addAll(parseRecordIdsJson(seen.recordIdsJson));
            continue;
          }

          final String id;
          if (step.operation == 'create') {
            id = await _createStep(step);
            committed.add(id);
            attempted.add(id);
          } else if (step.operation == 'update') {
            id = await _updateStep(step);
            committed.add(id);
          } else if (step.operation == 'delete') {
            id = await _deleteStep(step);
            committed.add(id);
          } else {
            throw _RecordAbort('unknown_operation', step.stepIndex);
          }

          // 账本行与业务行**同事务**（契约 `06:120`）。
          //
          // `read_back_hash` 由本提交器**在自己的事务里读回业务行**算出
          // （`_readBackHash`）；调用方传了值就尊重调用方（显式覆盖面），
          // 没传就自己算——**绝不写一个凭空生成的 hash**（§06:107 的
          // 「读回快照」要求的是读回来的东西的 hash）。
          //
          // **同一次读回既校验 `contentSha256` 又算账本 hash**：两件事要的
          // 是同一份字节。读两次会让「校验过的」与「记进账本的」可能是不同
          // 快照（并发窗口），而多读一次也没有任何收益。
          final RecordV2Row readBack = await _readBackVerified(step, id);
          await database.into(database.writeLedgerRecords).insertOnConflictUpdate(
            WriteLedgerRecordsCompanion.insert(
              operationId: 'plan:$planId:${step.stepIndex}',
              status: 'committed',
              recordIdsJson: '["$id"]',
              at: _clock().toIso8601String(),
              readBackHash: Value<String?>(
                step.readBackHash ?? _hashRecordRow(readBack),
              ),
              placeholderMapJson: Value<String?>(step.placeholderMapJson),
            ),
          );
        }
      });
    } on _RecordAbort catch (abort) {
      return RecordBatchResult(
        ok: false,
        code: abort.code,
        failedStepIndex: abort.stepIndex,
        attemptedIds: attempted,
      );
    } on Object catch (error) {
      return RecordBatchResult(
        ok: false,
        code: 'unexpected',
        failedStepIndex: failedStep,
        attemptedIds: attempted,
        // 只记类型名（异常文本常带用户正文与路径）。
        errorKind: error.runtimeType.toString(),
      );
    }

    return RecordBatchResult(ok: true, committedIds: committed);
  }

  Future<String> _createStep(RecordCommitStep step) async {
    final DateTime now = _clock();
    final String id =
        step.payload['id'] as String? ?? 'rec-${now.microsecondsSinceEpoch}';
    final String content = step.payload['content'] as String? ?? '';
    await database.into(database.recordsV2).insert(
      RecordsV2Companion.insert(
        id: id,
        typeKey: step.payload['typeKey'] as String? ?? 'note',
        title: step.payload['title'] as String? ?? '',
        content: Value<String>(content),
        kind: Value<String?>(step.payload['kind'] as String?),
        folderPath: Value<String?>(step.payload['folderPath'] as String?),
        // **`contentSha256` 必须在这里算**：列在表上有默认空串，不赋值就是
        // 「有列无写入点」——库里恒空，去重永不命中、往返校验无法比对
        // （P8 §6.1 缺陷 1）。口径与导出器的 `_sha256(record.content)` 逐字
        // 相同（UTF-8、无 BOM、只对正文），否则包里的值与库里的值会分叉。
        contentSha256: Value<String>(RecordContentHash.of(content)),
        // **`fieldsJson` 与 `source` 必须带**：它们是 `RecordsV2Companion.insert`
        // 的必填/有默认值字段，但语义上「这条记录是用户写的还是 AI 写的」
        // （`source`）与「schema 外字段」（`fieldsJson`）都是事实，
        // 不能因为走写链就把它们丢成默认值。
        fieldsJson: Value<String>(
          step.payload['fieldsJson'] as String? ?? '{}',
        ),
        source: Value<String>(step.payload['source'] as String? ?? 'user'),
        occurredAt: Value<DateTime?>(now),
        createdAt: now,
        updatedAt: now,
      ),
    );
    return id;
  }

  Future<String> _updateStep(RecordCommitStep step) async {
    final String? id = step.payload['id'] as String?;
    if (id == null) {
      throw _RecordAbort('missing_id', step.stepIndex);
    }
    final DateTime now = _clock();
    final int? baseVersion = step.baseVersion;
    // **先读版本号再写**：版本号要「在当前值上 +1」，而 drift 的 Companion
    // 只接受具体值。带 baseVersion 时顺便在这里做一次前置 CAS 判断——
    // 对不上直接抛 `version-conflict`，省掉一次注定 0 行的 update。
    final RecordV2Row? existing = await (database.select(database.recordsV2)
          ..where((RecordsV2 t) => t.id.equals(id) & t.deletedAt.isNull()))
        .getSingleOrNull();
    if (existing == null) {
      throw _RecordAbort(
        baseVersion == null ? 'row_vanished' : 'version-conflict',
        step.stepIndex,
      );
    }
    if (baseVersion != null && existing.version != baseVersion) {
      throw _RecordAbort('version-conflict', step.stepIndex);
    }
    final int changed =
        await (database.update(database.recordsV2)
              ..where(
                (RecordsV2 t) =>
                    t.id.equals(id) &
                    t.deletedAt.isNull() &
                    // **where 里也要带版本**：读与写之间仍可能有人插进来，
                    // 只有 where 带版本才是真正的 CAS（前置读只是快路径）。
                    t.version.equals(baseVersion ?? existing.version),
              ))
            .write(
              RecordsV2Companion(
                title: step.payload.containsKey('title')
                    ? Value<String>(step.payload['title'] as String? ?? '')
                    : const Value.absent(),
                content: step.payload.containsKey('content')
                    ? Value<String>(step.payload['content'] as String? ?? '')
                    : const Value.absent(),
                // **正文变了，hash 必须跟着变**：不同步就是「库里两列互相
                // 矛盾」，去重会按旧 hash 命中、往返校验会按旧 hash 比对。
                // 正文没变时这里不写，交给提交后的读回校验自愈（见
                // `_readBackVerified`）。
                contentSha256: step.payload.containsKey('content')
                    ? Value<String>(
                        RecordContentHash.of(
                          step.payload['content'] as String? ?? '',
                        ),
                      )
                    : const Value.absent(),
                kind: step.payload.containsKey('kind')
                    ? Value<String?>(step.payload['kind'] as String?)
                    : const Value.absent(),
                folderPath: step.payload.containsKey('folderPath')
                    ? Value<String?>(step.payload['folderPath'] as String?)
                    : const Value.absent(),
                updatedAt: Value<DateTime>(now),
                // **版本号必须自增**（契约 `06:107` 的版本/冲突检查）：
                // 每一次成功的写入都推进一次版本，下一次带 baseVersion 的
                // 写入才有东西可比。漏掉这一行会让乐观锁永远匹配旧值。
                version: Value<int>(existing.version + 1),
              ),
            );
    if (changed == 0) {
      throw _RecordAbort(
        // 带 baseVersion 时 `changed == 0` 有两种可能：行被删了，或版本
        // 已被别人推进。前者与后者的用户动作完全不同（重建 vs 刷新重试），
        // 所以带 baseVersion 的路径统一报 `version-conflict`——那正是调用方
        // 传 baseVersion 想要的信号。
        baseVersion == null ? 'row_vanished' : 'version-conflict',
        step.stepIndex,
      );
    }
    return id;
  }

  /// 读回记录行并算内容 hash（契约 `06:107` 的「读回快照」）。
  ///
  /// ## 口径
  ///
  /// 与任务域同构：`CanonicalJson`（键排序、无空白）+ sha256，
  /// 只对**业务事实列**求值，不含随机量。因此同一个行状态必然得到同一个
  /// hash，账本行才能当往返校验的锚。
  ///
  /// ## 故障语义
  ///
  /// 读不回来（行被并发物理删掉——记录域没有物理删，但外部工具可能）时
  /// 返回 null，而不是编一个值。`null` 在账本里读作「没有读回快照」，
  /// 这是**如实**的；编一个值会让「读回失败」在审计里看起来像成功。
  ///
  /// **本波起账本 hash 与 `content_sha256` 校验共用同一次读回**
  /// （[`_readBackVerified`]）：两件事要的是同一份字节，读两次会让
  /// 「校验过的」与「记进账本的」可能是不同快照。

  /// 读回一行（账本 hash 与 `content_sha256` 校验**共用这一份**）。
  Future<RecordV2Row?> _readBack(String id) => (database.select(
    database.recordsV2,
  )..where((RecordsV2 t) => t.id.equals(id))).getSingleOrNull();

  /// 读回并**校验** `content_sha256`（P8 §6.1 缺陷 1 的「读回再校验」）。
  ///
  /// ## 为什么是「自愈 + 复核」而不是「不符即拒」
  ///
  /// `content_sha256` 是**派生列**：它必须恒等于 `sha256(content)`，`content`
  /// 才是权威事实。而生产里还有一条**不经过本提交器**的记录写入路径——
  /// `RecordRepository.updateRecord` / `deleteRecord`（`NotesEditorPage`
  /// 直接调它）。用户改完正文后，那一列必然陈旧；若这里「不符即拒」，
  /// 用户的下一次改标题/删除会被判 `content_sha256_mismatch` 挡住——
  /// 那是把「派生列陈旧」升级成「用户不能编辑自己的记录」，比缺陷本身更坏。
  ///
  /// 所以口径是：**读回 → 按读回正文重算 → 不等就补写 → 再读复核**。
  /// 复核仍不等才判 `content_sha256_mismatch`（那时说明写入本身没落地，
  /// 是真正的故障）。
  ///
  /// 返回校验通过的读回行：账本 hash 用它算，**不重读第二遍**
  /// （两件事要的是同一份字节；读两次会让「校验过的」与「记进账本的」
  /// 可能是不同快照）。
  Future<RecordV2Row> _readBackVerified(
    RecordCommitStep step,
    String id,
  ) async {
    RecordV2Row? row = await _readBack(id);
    if (row == null) {
      throw _RecordAbort('read_back_missing', step.stepIndex);
    }
    final String expected = RecordContentHash.of(row.content);
    if (row.contentSha256 != expected) {
      // 空串（本波之前写入的老行）与陈旧值（绕过本提交器的编辑）同一条路：
      // 按读回正文重算并补写。
      await (database.update(database.recordsV2)
            ..where((RecordsV2 t) => t.id.equals(id)))
          .write(RecordsV2Companion(contentSha256: Value<String>(expected)));
      row = await _readBack(id);
      if (row == null) {
        throw _RecordAbort('read_back_missing', step.stepIndex);
      }
    }
    if (row.contentSha256.isEmpty ||
        row.contentSha256 != RecordContentHash.of(row.content)) {
      // 补写后仍不对 = 写入没落地。这条是真正的故障，整事务回滚。
      throw _RecordAbort('content_sha256_mismatch', step.stepIndex);
    }
    return row;
  }

  /// **按正文判重**（契约 `10` §10.5.1 第 4 条的库里落点）。
  ///
  /// 返回与 [content] 正文 hash 相同、未软删的记录（按创建时间升序）。
  /// 空结果 = 没有重复。**用 `contentSha256` 列而不是逐行算**：这正是
  /// 那一列存在的理由；逐行算会在记录变多后把判重变成全表扫描。
  Future<List<RecordV2Row>> findByContent(String content) {
    final String hash = RecordContentHash.of(content);
    return (database.select(database.recordsV2)
          ..where(
            (RecordsV2 t) => t.contentSha256.equals(hash) & t.deletedAt.isNull(),
          )
          ..orderBy(<OrderingTerm Function($RecordsV2Table)>[
            (RecordsV2 t) => OrderingTerm.asc(t.createdAt),
          ]))
        .get();
  }

  /// 判重入口：命中返回最早那条，否则 null。
  Future<RecordV2Row?> findDuplicate(String content) async {
    final List<RecordV2Row> rows = await findByContent(content);
    return rows.isEmpty ? null : rows.first;
  }

  static String _hashRecordRow(RecordV2Row row) => sha256
      .convert(
        utf8.encode(
          CanonicalJson.encode(<String, Object?>{
            'id': row.id,
            'typeKey': row.typeKey,
            'title': row.title,
            'content': row.content,
            'kind': row.kind,
            'folderPath': row.folderPath,
            'fieldsJson': row.fieldsJson,
            'source': row.source,
            'version': row.version,
            'occurredAt': row.occurredAt?.toUtc().toIso8601String(),
            'createdAt': row.createdAt.toUtc().toIso8601String(),
            'updatedAt': row.updatedAt.toUtc().toIso8601String(),
            'deletedAt': row.deletedAt?.toUtc().toIso8601String(),
          }),
        ),
      )
      .toString();

  Future<String> _deleteStep(RecordCommitStep step) async {
    final String? id = step.payload['id'] as String?;
    if (id == null) {
      throw _RecordAbort('missing_id', step.stepIndex);
    }
    final DateTime now = _clock();
    final int? baseVersion = step.baseVersion;
    // 与 `_updateStep` 同型：先读当前版本（顺手做一次前置 CAS 判断），
    // 再在 where 上带版本号写——两处都带版本才是真正的 CAS。
    final RecordV2Row? existing = await (database.select(database.recordsV2)
          ..where((RecordsV2 t) => t.id.equals(id) & t.deletedAt.isNull()))
        .getSingleOrNull();
    if (existing == null) {
      throw _RecordAbort(
        baseVersion == null ? 'row_vanished' : 'version-conflict',
        step.stepIndex,
      );
    }
    if (baseVersion != null && existing.version != baseVersion) {
      throw _RecordAbort('version-conflict', step.stepIndex);
    }
    final int changed =
        await (database.update(database.recordsV2)
              ..where(
                (RecordsV2 t) =>
                    t.id.equals(id) &
                    t.deletedAt.isNull() &
                    t.version.equals(baseVersion ?? existing.version),
              ))
            .write(
              RecordsV2Companion(
                deletedAt: Value<DateTime?>(now),
                updatedAt: Value<DateTime>(now),
                // 软删也推进版本（与 `_updateStep` 对齐）：删掉的行不该再被
                // 一个陈旧的 baseVersion 命中，否则「删了又被改回来」会成为
                // 一条谁也解释不清的写路径。
                version: Value<int>(existing.version + 1),
              ),
            );
    if (changed == 0) {
      throw _RecordAbort(
        baseVersion == null ? 'row_vanished' : 'version-conflict',
        step.stepIndex,
      );
    }
    return id;
  }
}

/// 记录正文的 sha256（`records_v2.content_sha256` 的**唯一**计算口径）。
///
/// ## 为什么单独一个函数而不是各处 `sha256.convert(utf8.encode(...))`
///
/// 这一列有 **四个** 使用方：写入点（建/改）、读回校验、去重查询、导出器
/// （`BundleExporter` 的 `_sha256(record.content)`）。四处各写一遍
/// sha256 表达式，任何一处加了 BOM 处理或换了编码就会让「包里的值」与
/// 「库里的值」分叉——那正是 P8 缺陷 1 的另一半（值对不上，判重失败）。
///
/// 口径（与导出器逐字一致）：UTF-8 编码的**正文原文**，无 BOM、不 trim、
/// 不做换行归一（`files/staging.dart` 的 LF 归一发生在入库之前）。
abstract final class RecordContentHash {
  static String of(String content) =>
      sha256.convert(utf8.encode(content)).toString();

  /// 空正文的 hash（诊断与测试用的常量，**不是**「没有 hash」）。
  static String get ofEmpty => of('');
}

/// 记录域的一步。
class RecordCommitStep {
  const RecordCommitStep({
    required this.stepIndex,
    required this.operation,
    required this.payload,
    this.readBackHash,
    this.placeholderMapJson,
    this.baseVersion,
  });

  final int stepIndex;

  /// `create` / `update` / `delete`（闭集三值）。
  final String operation;

  final Map<String, Object?> payload;

  /// 乐观并发控制的基准版本（**可选**）。
  ///
  /// 有值时 `update` / `delete` 的 `WHERE` 追加 `version = baseVersion`，
  /// 一行都没改到就报 `version-conflict`（而不是 `row_vanished`）——
  /// 两者对用户是不同的事：前者「这条记录刚被别处改过，刷新再试」，
  /// 后者「这条记录已经不在了」。
  ///
  /// 无值时保持旧语义（只要行还在就改）。这与任务域的 `TaskCommitStep.baseVersion`
  /// 同名同义，写链投影时必须一起透传，否则上层传了也白传。
  final int? baseVersion;

  /// 读回快照的 sha256（**可选**，契约 `06:107` 的「读回快照」）。
  ///
  /// 与任务域同口径：当前没有调用方算它，账本列恒 NULL；
  /// 有值时原样写入。**加字段不改语义**。
  final String? readBackHash;

  /// 占位映射（批内引用 → 真实 id）的 JSON（**可选**）。
  ///
  /// 当前记录域不产占位映射（没有「先写占位再回填」的两阶段），恒 NULL。
  final String? placeholderMapJson;

  static const List<String> allOperations = <String>[
    'create',
    'update',
    'delete',
  ];
}

/// 一次提交的结果（**如实回报**）。
class RecordBatchResult {
  const RecordBatchResult({
    required this.ok,
    this.committedIds = const <String>[],
    this.code,
    this.failedStepIndex,
    this.attemptedIds = const <String>[],
    this.errorKind,
  });

  final bool ok;

  /// 提交成功的记录 id（与步骤一一对应，顺序稳定）。
  final List<String> committedIds;

  /// 失败时的稳定码（`unknown_operation` / `missing_id` / `row_vanished` /
  /// `unexpected`）。
  final String? code;

  final int? failedStepIndex;

  /// 失败前已尝试写入的行（**已回滚，但如实报告尝试过什么**）。
  final List<String> attemptedIds;

  /// 异常类型名（不含异常文本）。
  final String? errorKind;
}

/// 内部中止信号（把「哪一步、什么码」带出事务）。
class _RecordAbort implements Exception {
  const _RecordAbort(this.code, this.stepIndex);

  final String code;
  final int stepIndex;
}
