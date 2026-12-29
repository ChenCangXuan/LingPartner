/// 记录域仓储（契约 `12` §12.6；验收 T14）。
///
/// ## 它是记录域的唯一读写通道
///
/// 与 `TaskRepository` 同一纪律：
/// 1. **写走门禁**：每次写入前过 `RecordTypeGate`（未注册 type / 未知字段
///    一律拒绝，fail-closed）；
/// 2. **folderPath 过校验**：写入前过 `FolderPathRules.normalize`，
///    非法路径整条拒绝（不静默修正）；
/// 3. **读过才许改**（§12.15）：`readRecord` 才把 id 记进 `ReadGuard`。
///
/// ## 为什么「派生文本」没有写入口
///
/// T14 的核心判据是「`extractedText` / `summary` 不产生 records 行」。
/// 这条在结构上的执行形式是：**本类没有「写资料库条目」的方法**。
/// 想写派生文本必须去 `FileLibraryRepository`（另一个类），
/// 而那个类拿不到 records 的写句柄。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import '../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../../data/db/record_tables_v2.dart';
import '../router/tools/read_guard.dart';
import '../writechain/payload_hash.dart';
import '../writechain/write_chain.dart';
import 'folder_path.dart';
import 'record_committer.dart';
import 'record_domain_executor.dart';
import 'record_gate.dart';
import 'notes/note_read_gate.dart';
import 'notes/note_version_merge.dart';

/// 一次记录写入的结果（稳定码，**不把异常抛给用户**）。
class RecordWriteResult {
  const RecordWriteResult({
    required this.ok,
    required this.code,
    this.recordId,
    this.gate,
    this.folderError,
    this.noteMerge,
  });

  final bool ok;

  /// 稳定码：`ok` / `must-read-first` / `not-found` / `gate-blocked` /
  /// `folder-invalid` / `version-conflict` / `record_fields_invalid` /
  /// `record_schema_invalid`。
  final String code;

  final String? recordId;

  /// 门禁违规明细（`gate-blocked` 时非空，**带字段名**）。
  final RecordGateResult? gate;

  /// folderPath 校验错误（`folder-invalid` 时非空）。
  final FolderPathError? folderError;

  /// 版本合并结果（笔记版本保存时携带；冲突时两稿都在 [content]）。
  final NoteMergeResult? noteMerge;

  /// 给用户看的一句话（**不含正文**）。
  String get message => switch (code) {
    'ok' => '已保存',
    'must-read-first' => '请先读取该记录后再修改',
    'not-found' => '这条记录已经不在了',
    'gate-blocked' => _gateMessage(),
    'folder-invalid' => '文件夹路径不合法',
    'version-conflict' => '这条记录刚被别处改过，请刷新后再试',
    'record_fields_invalid' => _invalidFieldsMessage(),
    'record_schema_invalid' => '该类型的字段定义读不懂，请联系维护者',
    _ => '保存失败',
  };

  String _invalidFieldsMessage() {
    final RecordGateResult? g = gate;
    if (g == null || g.fields.isEmpty) return '这些字段不符合类型定义';
    return '这些字段不符合类型定义：${g.fields.join('、')}';
  }

  String _gateMessage() {
    final RecordGateResult? g = gate;
    if (g == null) return '保存失败';
    final List<String> fields = g.fields;
    if (fields.isEmpty) return '保存失败';
    return '这些字段有问题：${fields.join('、')}';
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'code': code,
    if (recordId != null) 'recordId': recordId,
    if (gate != null) 'gate': gate!.toJson(),
    if (folderError != null) 'folderError': folderError!.wire,
  };
}

/// 记录域仓储。
class RecordRepository {
  RecordRepository({
    required this.database,
    ReadGuard? readGuard,
    DateTime Function()? clock,
    Map<String, RegisteredRecordType>? registry,
    WriteChain? writeChain,
    RecordDomainExecutor? executor,
    NoteReadGate? readGate,
  }) : readGuard = readGuard ?? ReadGuard(),
       _clock = clock ?? DateTime.now,
       _registry = registry ?? RecordTypeGate.defaultRegistry(),
       _writeChain = writeChain,
       readGate = readGate ?? NoteReadGate(database: database, clock: clock),
       _executor =
           executor ??
           RecordDomainExecutor(
             database: database,
             clock: clock ?? DateTime.now,
           );

  final RecordsDatabase database;

  /// 写链执行器（契约 `06:56` 的唯一业务写入入口；裁定 D-1）。
  ///
  /// 为 null 时本仓储直接经 [RecordDomainExecutor] 提交——**执行体相同**
  /// （同一个 `RecordBatchCommitter`、同一个事务、同一套账本），
  /// 差别只有「有没有经过 `WriteChain.executeDirect` 这一层编排」。
  /// 保留这条退化路径的理由与 `TaskRepository` 同：装配点之外的构造点
  /// （页面、测试）不可能一次性全改。**装配点必须注入**。
  final WriteChain? _writeChain;

  /// 域提交器（本仓储**唯一**的写入执行体；装配点注入同一实例）。
  final RecordDomainExecutor _executor;

  /// 读守卫（§12.15「读过才许改」）。
  final ReadGuard readGuard;

  final DateTime Function() _clock;

  /// 已注册类型（门禁的真源）。
  final Map<String, RegisteredRecordType> _registry;

  /// 笔记读取门禁（撤权/墓碑/范围/缩略图/模型上下文共用）。
  final NoteReadGate readGate;

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  /// 列出记录（按类型过滤；`null` = 全部）。
  ///
  /// **不折叠 null kind 成 memo**（§12.6.1 原文）：读出来的 kind 就是库里的值。
  Future<List<RecordV2Row>> listRecords({
    String? typeKey,
    String? folderPath,
    bool includeDeleted = false,
    int limit = 0,
    int offset = 0,
  }) async {
    // 文件夹按子树前缀匹配；先归一化路径。
    final FolderPathResult folder = FolderPathRules.normalize(folderPath);
    final String? folderPrefix = folder.path;

    final SimpleSelectStatement<$RecordsV2Table, RecordV2Row> stmt = database
        .select(database.recordsV2);
    if (!includeDeleted) {
      stmt.where((RecordsV2 t) => t.deletedAt.isNull());
    }
    if (typeKey != null) {
      stmt.where((RecordsV2 t) => t.typeKey.equals(typeKey));
    }
    if (folderPrefix != null) {
      stmt.where(
        (RecordsV2 t) =>
            t.folderPath.equals(folderPrefix) |
            t.folderPath.like('$folderPrefix/%'),
      );
    }
    stmt.orderBy(<OrderingTerm Function(RecordsV2)>[
      (RecordsV2 t) => OrderingTerm.desc(t.updatedAt),
    ]);
    // `limit == 0` 表示不限（与 SQLite 的 `LIMIT -1` 语义对齐，
    // 但这里显式不写 LIMIT，读起来更直白）。
    if (limit > 0) stmt.limit(limit, offset: offset);

    // 先走 typed query；坏行导致 FormatException 时退回逐条容错路径，
    // 两条路径的 where/order/limit/offset 保持一致。
    final List<RecordV2Row> rows = <RecordV2Row>[];
    int skipped = 0;
    try {
      rows.addAll(await stmt.get());
      return await readGate.filterVisible(rows, includeDeleted: includeDeleted);
    } on FormatException {
      // 落到下面的兜底：只取 id（customSelect 不做类型转换），再逐条读。
    }

    final List<dynamic> idRows = await database
        .customSelect(
          'SELECT id FROM records_v2 '
          'WHERE (?1 = 1 OR deleted_at IS NULL) '
          'AND (?2 IS NULL OR type_key = ?2) '
          'AND (?3 IS NULL OR folder_path = ?3 '
          'OR folder_path LIKE ?3 || \'/%\') '
          'ORDER BY updated_at DESC '
          'LIMIT ?4 OFFSET ?5',
          variables: <Variable<Object>>[
            Variable<int>(includeDeleted ? 1 : 0),
            Variable<String>(typeKey),
            Variable<String>(folderPrefix),
            Variable<int>(limit > 0 ? limit : -1),
            Variable<int>(offset),
          ],
        )
        .get();
    final List<String> ids = <String>[
      for (final dynamic r in idRows) r.data['id']! as String,
    ];

    for (final String id in ids) {
      try {
        final RecordV2Row? row = await (database.select(
          database.recordsV2,
        )..where((RecordsV2 t) => t.id.equals(id))).getSingleOrNull();
        if (row != null) rows.add(row);
      } catch (error) {
        skipped += 1;
        AppLogger.instance.w(
          '记录读取失败 id=$id type=${error.runtimeType}',
          tag: LogTag.db,
        );
      }
    }
    if (skipped > 0) {
      AppLogger.instance.w('记录列表跳过 $skipped 条损坏记录（其余正常显示）', tag: LogTag.db);
    }
    return readGate.filterVisible(rows, includeDeleted: includeDeleted);
  }

  /// 读一条记录全文（**「读过」的唯一入口**）。
  Future<RecordV2Row?> readRecord(String id) async {
    final RecordV2Row? row =
        await (database.select(database.recordsV2)
              ..where((RecordsV2 t) => t.id.equals(id) & t.deletedAt.isNull()))
            .getSingleOrNull();
    if (row == null) return null;
    if (!await readGate.canRead(id, row: row)) return null;
    readGuard.recordFullRead(id);
    return row;
  }

  /// 列出全部文件夹（**从记录里聚合，不建 folders 表**）。
  ///
  /// 契约 §12.6.1：「文件夹是纯命名路径，不建 folders 表；没有空文件夹」。
  /// 所以文件夹列表 = 记录里出现过的 folderPath 的**前缀集合**。
  Future<List<String>> listFolders({String? typeKey}) async {
    final List<RecordV2Row> rows = await listRecords(typeKey: typeKey);
    final Set<String> out = <String>{};
    for (final RecordV2Row r in rows) {
      final String? path = r.folderPath;
      if (path == null || path.isEmpty) continue;
      final List<String> segs = path.split('/');
      for (int i = 1; i <= segs.length; i++) {
        out.add(segs.take(i).join('/'));
      }
    }
    final List<String> sorted = out.toList()..sort();
    return sorted;
  }

  // ---------------------------------------------------------------------------
  // 写（**必须过门禁 + folderPath 校验**）
  // ---------------------------------------------------------------------------

  /// 新建一条记录。
  ///
  /// 顺序（**不可换**）：
  /// 1. folderPath 规范化（非法即拒，不修）；
  /// 2. 门禁（未注册 type / 未知字段 / 类型不符，一律拒）；
  /// 3. 落库（写入门禁通过后才发生）。
  ///
  /// **门禁在写库之前**：先写再校验会让「库里有一条非法记录」成为可能，
  /// 而那条记录会被工作台读出来、被导出带走。
  Future<RecordWriteResult> createRecord({
    required String typeKey,
    required String title,
    String content = '',
    String? kind,
    String? folderPath,
    Map<String, Object?> fields = const <String, Object?>{},
    String source = 'user',
    DateTime? occurredAt,
    String? id,
    NoteVersionRegistration? noteRegistration,
  }) async {
    // ---- 1. folderPath ----
    final FolderPathResult folder = FolderPathRules.normalize(folderPath);
    if (!folder.ok) {
      return RecordWriteResult(
        ok: false,
        code: 'folder-invalid',
        folderError: folder.error,
      );
    }

    // 库内 schema 是真源：写入前按 `record_types.schema_json` 再验一次。
    final _StoredSchemaCheck stored = await _storedSchemaOf(
      typeKey,
      // 与门禁同一份字段视图（含独立列 title）。
      <String, Object?>{'title': title, ...fields},
    );
    if (stored.rejection != null) return stored.rejection!;

    // 有库内行时以库内 schema 为真源；否则退回内存注册表。
    if (stored.registered == null) {
      final RecordGateResult gate = RecordTypeGate.check(
        typeKey: typeKey,
        registry: _registry,
        kind: kind,
        fields: <String, Object?>{'title': title, ...fields},
      );
      if (gate.blocked) {
        return RecordWriteResult(ok: false, code: 'gate-blocked', gate: gate);
      }
    } else if (kind != null && !stored.acceptsKind(kind)) {
      return RecordWriteResult(
        ok: false,
        code: 'gate-blocked',
        gate: RecordGateResult(
          violations: <RecordGateViolation>[
            RecordGateViolation(
              code: RecordGateCode.kindUnknown,
              field: 'kind',
              detail: '不在 ${stored.kinds.join('/')} 内',
            ),
          ],
        ),
      );
    }

    // ---- 3. 落库（**经域账本**，契约 `06:56`、`06:97`）----
    final DateTime now = _clock();
    final String recordId = id ?? 'rec-${now.microsecondsSinceEpoch}';
    final RecordBatchOutcome result = await _commitSteps(
      planId: _localPlanId(),
      steps: <RecordCommitStep>[
        RecordCommitStep(
          stepIndex: 0,
          operation: 'create',
          payload: <String, Object?>{
            'id': recordId,
            'typeKey': typeKey,
            'title': title,
            'content': content,
            'kind': kind,
            'folderPath': folder.path,
            'fieldsJson': jsonEncode(fields),
            'source': source,
          },
        ),
      ],
    );
    if (!result.ok) {
      return RecordWriteResult(ok: false, code: result.code ?? 'commit-failed');
    }
    if (typeKey == 'note') {
      await readGate.registerVersion(
        recordId,
        noteRegistration ??
            NoteVersionRegistration(deviceId: source, version: 1),
        version: 1,
      );
    }
    // 新建后立刻算读过（作者当然读过自己刚写的东西）。
    readGuard.recordFullRead(recordId);
    return RecordWriteResult(ok: true, code: 'ok', recordId: recordId);
  }

  /// 读库内 `record_types` 行并按 `schema_json` 校验 `fields`（fail-closed）。
  Future<_StoredSchemaCheck> _storedSchemaOf(
    String typeKey,
    Map<String, Object?> fields,
  ) async {
    final RecordTypeV2Row? row = await (database.select(
      database.recordTypesV2,
    )..where((RecordTypesV2 t) => t.typeKey.equals(typeKey))).getSingleOrNull();
    if (row == null) return const _StoredSchemaCheck(); // 交给门禁。
    final _StoredSchema? schema = _StoredSchema.parse(row.schemaJson);
    if (schema == null) {
      // 库内 schema 损坏：**不放行**（fail-closed）。放行会让一条 schema
      // 读不懂的记录写进库，而它之后既过不了导出侧校验、也过不了下一次写入。
      return const _StoredSchemaCheck(
        rejection: RecordWriteResult(
          ok: false,
          code: 'record_schema_invalid',
          gate: RecordGateResult(
            violations: <RecordGateViolation>[
              RecordGateViolation(
                code: RecordGateCode.schemaCorrupt,
                field: 'type',
                detail: '库内 schema_json 不是合法 JSON Schema',
              ),
            ],
          ),
        ),
      );
    }
    final List<RecordGateViolation> violations = schema.violationsOf(fields);
    if (violations.isNotEmpty) {
      return _StoredSchemaCheck(
        rejection: RecordWriteResult(
          ok: false,
          code: 'record_fields_invalid',
          gate: RecordGateResult(violations: violations),
        ),
      );
    }
    // 校验通过：把库内 schema 交给门禁口径，让「kind 闭集」等判据仍按库内声明走。
    return _StoredSchemaCheck(
      registered: RegisteredRecordType(
        typeKey: typeKey,
        schemaJson: row.schemaJson,
        isActive: row.isActive,
      ),
      kinds: schema.kinds,
    );
  }

  Future<RecordWriteResult> updateRecord(
    String id, {
    String? title,
    String? content,
    String? kind,
    String? folderPath,
    int? baseVersion,
    NoteVersionRegistration? noteRegistration,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle(id);
    if (!verdict.allowed) {
      return const RecordWriteResult(ok: false, code: 'must-read-first');
    }
    final RecordV2Row? existing =
        await (database.select(database.recordsV2)
              ..where((RecordsV2 t) => t.id.equals(id) & t.deletedAt.isNull()))
            .getSingleOrNull();
    if (existing == null) {
      return const RecordWriteResult(ok: false, code: 'not-found');
    }

    final FolderPathResult folder = FolderPathRules.normalize(folderPath);
    if (!folder.ok) {
      return RecordWriteResult(
        ok: false,
        code: 'folder-invalid',
        folderError: folder.error,
      );
    }

    // 写口走写链与域账本；baseVersion 透传给提交器做 CAS。
    final RecordBatchOutcome outcome = await _commitSteps(
      planId: _localPlanId(),
      steps: <RecordCommitStep>[
        RecordCommitStep(
          stepIndex: 0,
          operation: 'update',
          baseVersion: baseVersion,
          payload: <String, Object?>{
            'id': id,
            // null-aware：值为 null 时整键不出现（与显式写 null 区分）。
            'title': ?title,
            'content': ?content,
            'kind': ?kind,
            // **归一化后的路径**才是要落库的值（`工作/` → `工作`）。
            'folderPath': ?folder.path,
          },
        ),
      ],
    );
    if (!outcome.ok) {
      return RecordWriteResult(
        ok: false,
        code: outcome.code ?? 'write-failed',
        recordId: id,
      );
    }
    if (noteRegistration != null) {
      final RecordV2Row? latest = await (database.select(
        database.recordsV2,
      )..where((RecordsV2 t) => t.id.equals(id))).getSingleOrNull();
      final int version = latest?.version ?? noteRegistration.version;
      await readGate.registerVersion(
        id,
        noteRegistration.copyWith(version: version),
        version: version,
      );
    }
    // 写过即读过。
    readGuard.recordFullRead(id);
    return RecordWriteResult(ok: true, code: 'ok', recordId: id);
  }

  /// 软删除。
  Future<RecordWriteResult> deleteRecord(String id, {int? baseVersion}) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle(id);
    if (!verdict.allowed) {
      return const RecordWriteResult(ok: false, code: 'must-read-first');
    }
    final RecordV2Row? existing =
        await (database.select(database.recordsV2)
              ..where((RecordsV2 t) => t.id.equals(id) & t.deletedAt.isNull()))
            .getSingleOrNull();
    if (existing == null) {
      return const RecordWriteResult(ok: false, code: 'not-found');
    }
    // 同 `updateRecord`：软删也走写链，账本行与业务行同事务。
    final RecordBatchOutcome outcome = await _commitSteps(
      planId: _localPlanId(),
      steps: <RecordCommitStep>[
        RecordCommitStep(
          stepIndex: 0,
          operation: 'delete',
          baseVersion: baseVersion,
          payload: <String, Object?>{'id': id},
        ),
      ],
    );
    if (!outcome.ok) {
      return RecordWriteResult(
        ok: false,
        code: outcome.code ?? 'write-failed',
        recordId: id,
      );
    }
    return RecordWriteResult(ok: true, code: 'ok', recordId: id);
  }

  Future<RecordWriteResult> saveNoteVersioned({
    required String id,
    required String content,
    required NoteVersionRegistration registration,
    String? title,
    String? baseContent,
    int? baseVersion,
  }) async {
    final RecordV2Row? existing = await readRecord(id);
    if (existing == null) {
      return const RecordWriteResult(ok: false, code: 'not-found');
    }
    final NoteGuardMeta? meta = await readGate.metaOf(id);
    final NoteVersionRegistration currentReg = NoteVersionRegistration(
      deviceId: meta?.deviceId ?? existing.source,
      scope: meta?.scope ?? registration.scope,
      purposes: meta?.purposes ?? registration.purposes,
      version: meta?.version ?? existing.version,
    );
    final NoteMergeResult merge = NoteVersionMerge.merge(
      baseContent: baseContent ?? existing.content,
      left: NoteDraft(content: existing.content, registration: currentReg),
      right: NoteDraft(content: content, registration: registration),
    );
    final bool sameContent =
        merge.content == existing.content &&
        (title == null || title == existing.title);
    if (sameContent) {
      await readGate.registerVersion(
        id,
        merge.registration.copyWith(version: existing.version),
        registrations: merge.registrations,
        version: existing.version,
      );
      return RecordWriteResult(
        ok: true,
        code: 'ok',
        recordId: id,
        noteMerge: merge,
      );
    }
    final NoteVersionRegistration nextReg = merge.registration.copyWith(
      version: existing.version + 1,
    );
    final RecordWriteResult updated = await updateRecord(
      id,
      title: title,
      content: merge.content,
      baseVersion: baseVersion ?? existing.version,
      noteRegistration: nextReg,
    );
    if (!updated.ok) return updated;
    final RecordV2Row? latest = await (database.select(
      database.recordsV2,
    )..where((RecordsV2 t) => t.id.equals(id))).getSingleOrNull();
    final int version = latest?.version ?? nextReg.version;
    await readGate.registerVersion(
      id,
      nextReg.copyWith(version: version),
      registrations: merge.registrations,
      version: version,
    );
    return RecordWriteResult(
      ok: true,
      code: 'ok',
      recordId: id,
      noteMerge: merge,
    );
  }

  /// 撤权一条笔记：门禁立即阻断正文、索引、封面与模型读取。
  Future<void> revokeNote(String id, {String? reason}) =>
      readGate.revoke(id, reason: reason);

  Future<void> restoreNote(String id) => readGate.restore(id);

  /// 会话结束：清空已读集合。
  void endSession() => readGuard.endSession();

  /// 本地提案 id（唯一实现在 `LocalPlanIds`）。
  String _localPlanId() => LocalPlanIds.next(_clock);

  /// 提交一批记录步骤（唯一提交入口）。
  Future<RecordBatchOutcome> _commitSteps({
    required List<RecordCommitStep> steps,
    String? planId,
  }) async {
    if (steps.isEmpty) {
      return const RecordBatchOutcome(ok: true, ids: <String>[]);
    }
    final String localPlanId = planId ?? _localPlanId();
    final List<FrozenStep> frozen = <FrozenStep>[
      for (final RecordCommitStep s in steps)
        FrozenStep(
          stepIndex: s.stepIndex,
          domain: RecordDomainExecutor.domainKey,
          module: 'records',
          operation: s.operation,
          payload: s.payload,
          // 乐观锁的基准版本必须跟着投影走（W3-1 §4.3）：这里丢掉，
          // 提交器就永远收不到 baseVersion，`WHERE version = ?` 形同虚设。
          baseVersion: s.baseVersion,
        ),
    ];

    final WriteChain? chain = _writeChain;
    if (chain != null) {
      final WriteChainResult result = await chain.executeDirect(
        frozen,
        domains: <String, DomainExecutor>{
          RecordDomainExecutor.domainKey: _executor,
        },
        planId: localPlanId,
      );
      return RecordBatchOutcome(
        ok: result.ok,
        code: result.code,
        ids: result.committedIds,
        failedStepIndex: result.failedStepIndex,
      );
    }

    final DomainBatchResult result = await _executor.commitBatch(
      frozen,
      planId: localPlanId,
    );
    return RecordBatchOutcome(
      ok: result.ok,
      code: result.code,
      ids: result.ids,
      failedStepIndex: result.failedStepIndex,
    );
  }
}

/// 一次域批提交的统一回执。
class RecordBatchOutcome {
  const RecordBatchOutcome({
    required this.ok,
    required this.ids,
    this.code,
    this.failedStepIndex,
  });

  final bool ok;

  /// 提交成功的记录 id（按步骤顺序）。
  final List<String> ids;

  /// 失败时的稳定码（成功时 null）。
  final String? code;

  final int? failedStepIndex;

  /// 稳定码（成功时 `ok`）。
  String get wire => ok ? 'ok' : (code ?? 'commit-failed');
}

/// 库内 `record_types.schema_json` 的校验结果（两出口互斥）。
class _StoredSchemaCheck {
  const _StoredSchemaCheck({
    this.rejection,
    this.registered,
    this.kinds = const <String>[],
  });

  final RecordWriteResult? rejection;
  final RegisteredRecordType? registered;

  /// `kind` 闭集（库内 schema 的 `properties.kind.enum`；空 = 不限制）。
  final List<String> kinds;

  bool acceptsKind(String kind) => kinds.isEmpty || kinds.contains(kind);
}

/// 库内 `record_types.schema_json` 的校验视图。
class _StoredSchema {
  const _StoredSchema({
    required this.raw,
    required this.properties,
    required this.required,
    required this.declaresProperties,
    required this.kinds,
  });

  /// schema 原文（交给门禁时用）。
  final String raw;

  /// 字段名 → 期望的 JSON 类型（`string`/`integer`/…）。
  final Map<String, String> properties;
  final List<String> required;

  /// schema 是否真的声明了 `properties`。
  ///
  /// `{"type":"object"}` 是合法写法（「任意对象」），此时**不能**把每个
  /// 字段都判成未知字段——那会让一个宽松注册的类型永远写不进记录。
  final bool declaresProperties;

  /// `kind` 闭集（`properties.kind.enum`；空 = 该类型不限制 kind）。
  final List<String> kinds;

  /// 解析失败返回 null（**不抛**：schema 损坏是一种可回报的结局）。
  static _StoredSchema? parse(String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    // `properties` **缺省** = 该类型不声明任何字段约束（`{"type":"object"}`
    // 是合法的 JSON Schema 写法，表示「任意对象」）。**存在但不是映射**才
    // 判损坏——把「没写约束」与「写了半截」混为一谈会让合法的宽松 schema
    // 永远写不进记录（`notes_workbench` 的种子类型就是 `{"type":"object"}`）。
    final Object? rawProps = decoded['properties'];
    if (rawProps != null && rawProps is! Map) return null;
    final Map<String, String> props = <String, String>{};
    if (rawProps is Map) {
      for (final MapEntry<Object?, Object?> e in rawProps.entries) {
        final Object? key = e.key;
        if (key is! String) return null;
        final Object? value = e.value;
        if (value is! Map) return null;
        final Object? t = value['type'];
        if (t is! String) return null;
        props[key] = t;
      }
    }
    final Object? rawRequired = decoded['required'];
    final List<String> required = <String>[];
    if (rawRequired != null) {
      if (rawRequired is! List) return null;
      for (final Object? r in rawRequired) {
        if (r is! String) return null;
        required.add(r);
      }
    }
    // kind 的 enum 从 properties.kind.enum 取（与 `RecordTypeGate` 同口径）。
    final Object? kindProp = rawProps is Map ? rawProps['kind'] : null;
    final List<String> kinds = <String>[];
    if (kindProp is Map) {
      final Object? rawEnum = kindProp['enum'];
      if (rawEnum is List) {
        for (final Object? v in rawEnum) {
          if (v is String && v.isNotEmpty) kinds.add(v);
        }
      }
    }
    return _StoredSchema(
      raw: raw,
      properties: props,
      required: required,
      declaresProperties: rawProps is Map,
      kinds: kinds,
    );
  }

  List<RecordGateViolation> violationsOf(Map<String, Object?> fields) {
    final List<RecordGateViolation> out = <RecordGateViolation>[];
    if (declaresProperties) {
      for (final String field in fields.keys) {
        if (!properties.containsKey(field)) {
          out.add(
            RecordGateViolation(
              code: RecordGateCode.fieldUnknown,
              field: field,
              detail: '不在库内 schema 声明的字段内',
            ),
          );
        }
      }
    }
    for (final String field in required) {
      if (!fields.containsKey(field) || fields[field] == null) {
        out.add(
          RecordGateViolation(code: RecordGateCode.fieldMissing, field: field),
        );
      }
    }
    for (final MapEntry<String, Object?> e in fields.entries) {
      final String? expected = properties[e.key];
      if (expected == null) continue; // 已在未知字段里报过。
      if (!_accepts(expected, e.value)) {
        out.add(
          RecordGateViolation(
            code: RecordGateCode.fieldInvalid,
            field: e.key,
            detail: '期望 $expected',
          ),
        );
      }
    }
    return out;
  }

  static bool _accepts(String type, Object? value) {
    if (value == null) return true; // 可空由 required 决定。
    switch (type) {
      case 'string':
        return value is String;
      case 'integer':
        return value is int;
      case 'number':
        return value is num;
      case 'boolean':
        return value is bool;
      case 'array':
        return value is List;
      case 'object':
        return value is Map;
      default:
        return true; // 未知 type 不拦（schema 自身的问题，不该怪数据）。
    }
  }
}
