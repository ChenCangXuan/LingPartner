/// bundle 导入器（契约 `10` §10.2.3、§10.5.1–§10.5.6；P6、P10、P11、P12、
/// P16–P20）。
///
/// ## 两阶段，中间不能省
///
/// ```
/// inspect(包)  ──只读──▶  ImportPlan{新增/相同/冲突, 拒绝原因}
///                             │  （这就是总确认卡摘要，§10.5.1 第 2 条）
///                       用户确认
///                             ▼
/// apply(plan)  ──写链──▶  ImportApplyReport{各域写入计数}
/// ```
///
/// **为什么必须两阶段**：§10.5.1 第 1 条「inspect 是只读阶段……不完整或损坏的包
/// fail-closed，**不写任何域**」。一个「边读边写」的实现，在读到第 37 个文件
/// 发现 hash 不符时，前 36 个已经落库——那正是「坏包零写入」判据要防的东西。
///
/// ## 写链：合法包的写入必须经 `WriteChain`
///
/// 硬约束 6：「合法包导入必须经写链，不得直写业务表」。
/// 本文件对任务与记录**只产 `FrozenStep` 列表**，交给注入的
/// `Map<String, DomainExecutor>`（生产是 `TaskDomainExecutor` /
/// `RecordDomainExecutor`）去提交。导入器自己不持有任务库/记录库的写句柄。
///
/// 伙伴域心智**不经写链**：它不是「业务事实的提案」（§10.5.1 末段的追加条
/// 说得很清楚——「心智对象的导入写入必须过 `04:166-188` 的**校验器**，与巩固、
/// 人工编辑、系统修复走同一入口。四条路一个校验器」）。所以它走
/// `MemoryStore.write`，那是**唯一**的心智写入口，内部就调校验器。
/// 把心智硬塞进写链会造出第二条校验路径，正好违反 §10.5.1。
///
/// ## 哪些东西**不写**
///
/// | 对象 | 处理 | 依据 |
/// |---|---|---|
/// | 包内 journal（events + revisions） | 不并入本地流水；本地只加一条 `import` 事件 | §10.5.4 |
/// | `MEMORY.md` 快照 | 不原样采用；hash 记审计 | §10.5.4 |
/// | `SOUL.md` | 只读审计 | §10.5.5 |
/// | `persona.md` / `binding.yaml` | 只读审计；本地资产与 pack 绑定不变 | §10.5.5 |
/// | `self_state.md`（L2） | 只作审计，不参与重算 | §10.5.3 |
/// | `activity_segments` / `plan_alignments` | 只作审计，不成为活跃输入 | §10.5.3 |
/// | 计划与步骤 | 只写只读审计（本导入器**不写** `plans` 表：导入的历史计划 | §10.5.3 |
/// |  | 若写进 `plans` 就会被启动对账捡起来自动续办） |  |
/// | `engine_actions` | 只读审计，不重建账本、不触发重放 | §10.5.3 |
/// | 引擎会话 ZIP | 不自动回注 | §10.2.3 |
/// | 巩固水位 | **不推进**；导入对象登记为 imported，不进水位的起点 | §10.5.2 |
library;

import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value, InsertMode;
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/db_names.dart';
import '../data/db/record_tables_v2.dart';
import '../data/db/writechain_tables.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart';
import '../data/memory/memory_write_validator.dart';
import '../data/memory/portrait_types.dart';
import '../data/partner_data_layer.dart';
import '../data/repositories/attachment_refs_repository.dart';
import '../data/repositories/file_library_repository.dart';
import '../router/watermark.dart';
import '../services/export/field_definitions.dart';
import '../writechain/payload_hash.dart';
import '../writechain/engine_ledger.dart';
import '../writechain/proposal_store.dart';
import '../services/file_library/file_storage_service.dart';
import '../writechain/write_chain.dart';
import 'bundle_manifest.dart';
import 'bundle_paths.dart';
import 'bundle_task_format.dart';
import 'import_ledger.dart';
import 'portable_tables.dart';
import 'record_link_rewriter.dart';

export 'bundle_task_format.dart'
    show ParsedReminderOverride, ParsedTaskPreambleEntry, TaskTreeIndex;

part 'bundle_file_index.dart';

/// 导入域（与写链的 `FrozenStep.domain` 同字面值）。
enum ImportTarget {
  task,
  records,
  partner,

  /// 文件资产与附件（W3-2）。
  ///
  /// **为什么它必须有独立的域**：文件不走写链的 `DomainExecutor`——
  /// 它不是「业务对象」，而是「二进制 + 索引行」。此前 `ImportTarget`
  /// 只有三域，于是导出侧写进包的 `文件/` 段在导入侧**没有任何通道**，
  /// 确认卡只能如实写「本期不写入（待裁定）」。契约 `10` §10.2.3 的 P3
  /// 要求「`storagePath` 与 `inline_md` 重写后链接有效；不把笔记复制成
  /// 文件资产」——不写入就不可能链接有效。
  files,
}

/// inspect 阶段对**单个对象**的判定结果。
class ImportItemVerdict {
  const ImportItemVerdict({
    required this.domain,
    required this.kind,
    required this.sourceId,
    required this.verdict,
    this.title = '',
    this.reason,
    this.contentSha256 = '',
    this.auditOnly = false,
    this.skipReason,
  });

  final ImportTarget domain;

  /// `task` / `record` / `memory` / `session` / `audit`。
  final String kind;
  final String sourceId;
  final ImportVerdict verdict;

  /// 展示用标题（确认卡）。
  final String title;

  /// `conflict` / `rejected` 的稳定原因。
  final String? reason;

  /// 包内正文的 sha256（账本行的 `contentSha256` 列；**不要**从 `reason`
  /// 里取——那是给人看的说明，不是 hash）。
  final String contentSha256;

  /// **审计件标记**（2026-11-06 视觉验收 A4-④）。
  ///
  /// `伙伴/audit/` 下的七件 yaml 是**只读参考**：它们不写进任何业务库，
  /// 也不参与判重（没有业务身份）。此前它们被判 `added`，于是确认卡说
  /// 「新增 7 项」、导入完成写「0 项」、重导还是「新增 7」——三个数字互相
  /// 矛盾，用户以为要写 7 条数据，结果一条都没写。
  ///
  /// 现在这类项 [auditOnly] 为真：[ImportGroupResult] 的三类计数**都不含它**，
  /// 确认卡把它们单列成一行并注明「只读参考，不写入」。
  final bool auditOnly;

  /// 非写入项的稳定跳因（当前只有 `skipped-audit-only`）。
  final String? skipReason;

  Map<String, Object?> toJson() => <String, Object?>{
    'domain': domain.name,
    'kind': kind,
    'sourceId': sourceId,
    'title': title,
    'verdict': auditOnly ? ImportSkipReasons.skippedAuditOnly : verdict.name,
    if (reason != null) 'reason': reason,
    if (skipReason != null) 'skipReason': skipReason,
  };
}

/// 非写入项的稳定判定名（与 Dart/UI/报告逐字一致）。
///
/// **为什么不加进 `ImportVerdict`**：那个枚举在 `import_ledger.dart`，语义是
/// 「账本判重结论」（新增 / 相同 / 冲突）。审计件根本不是账本对象——给它加一个
/// 枚举值会让所有 `switch` 都得处理一个永远不会进账本的分支。
abstract final class ImportSkipReasons {
  /// 审计件：只读参考，不写入、不判重。
  static const String skippedAuditOnly = 'skipped-audit-only';
}

/// 一个组在 inspect 里的结果（每组对应一条包内路径模式）。
class ImportGroupResult {
  ImportGroupResult({
    required this.pathPatternId,
    required this.path,
    required this.domain,
  });

  final String pathPatternId;
  final String path;
  final ImportTarget domain;
  final List<ImportItemVerdict> items = <ImportItemVerdict>[];
  final List<String> rejected = <String>[];

  /// 非对象的**计数事实**（确认卡摘要用）。
  ///
  /// 与 [items] 分开的理由：items 每一项都会落一行导入账本映射
  /// （`(sourceNamespace, sourceId)` → `localId`）。「还原了 2 条清单」
  /// 不是对象，把它塞进 items 会让账本里出现没有 localId 的行——自造脏数据。
  final Map<String, int> counters = <String, int>{};

  /// 只读参考项（审计件）。**不参与任何写入计数**。
  Iterable<ImportItemVerdict> get auditOnlyItems =>
      items.where((ImportItemVerdict i) => i.auditOnly);

  int get added => items
      .where(
        (ImportItemVerdict i) =>
            !i.auditOnly && i.verdict == ImportVerdict.added,
      )
      .length;
  int get duplicates => items
      .where(
        (ImportItemVerdict i) =>
            !i.auditOnly && i.verdict == ImportVerdict.duplicate,
      )
      .length;
  int get conflicts => items
      .where(
        (ImportItemVerdict i) =>
            !i.auditOnly && i.verdict == ImportVerdict.conflict,
      )
      .length;

  /// 审计件条数（确认卡单列一行用）。
  int get auditOnlyCount => auditOnlyItems.length;
}

/// inspect 的产出：**这就是总确认卡摘要**（§10.5.1 第 2 条）。
///
/// 用户确认后把它原样交给 [BundleImporter.apply]——同一次确认冻结导入提案，
/// 不二次弹卡。因此它必须**可序列化**且**自足**（不能要求重读包）。
class ImportPlan {
  ImportPlan({
    required this.bundleId,
    required this.bundleDir,
    required this.manifest,
    required this.groups,
    required this.inspectedAt,
    this.fatalReasons = const <String>[],
    this.memoryObjects = const <PendingMemoryObject>[],
    this.taskSteps = const <FrozenStep>[],
    this.recordSteps = const <FrozenStep>[],
    this.sessionRows = const <PendingSession>[],
    this.auditFiles = const <String, String>{},
    this.journalEventsSnapshot = '',
    this.revisionsSnapshot = const <String, String>{},
    this.indexSnapshot = '',
    this.personaAssets = const <String, String>{},
    this.fileAssets = const <PendingFileAsset>[],
    this.pendingAttachmentRefs = const <PendingAttachmentRef>[],
    this.portraits = const <PortablePortraitFile>[],
    this.portableTables = const <String, List<Map<String, Object?>>>{},
  });

  final String bundleId;
  final Directory bundleDir;
  final BundleManifest manifest;
  final List<ImportGroupResult> groups;
  final DateTime inspectedAt;

  /// 致命原因（非空 = **整包拒绝**，`apply` 什么都不做）。
  ///
  /// §10.2.3：「三域任一段损坏整包拒绝」；§10.2.3 另一条：
  /// 「引擎段损坏时三域导入照常」——后者不进这里，见 [engineDegraded]。
  final List<String> fatalReasons;

  /// 引擎段降级原因（**不阻塞**三域导入，只写进审计）。
  final List<String> engineDegraded = <String>[];

  // ---- 冻结的写入材料（apply 直接用，不重读包）----
  final List<PendingMemoryObject> memoryObjects;
  final List<FrozenStep> taskSteps;
  final List<FrozenStep> recordSteps;
  final List<PendingSession> sessionRows;

  /// 审计七件的原文（逐 persona 分目录的已经拍平为「相对路径 → 文本」）。
  final Map<String, String> auditFiles;

  /// 包内 journal 的原文快照（**只用于写审计摘要，不并入本地**）。
  final String journalEventsSnapshot;
  final Map<String, String> revisionsSnapshot;

  /// `MEMORY.md` 快照（**不替换本地索引**，只记 hash）。
  final String indexSnapshot;

  /// `persona.md` / `binding.yaml` 快照（只读审计）。
  final Map<String, String> personaAssets;

  /// 待回填的附件引用（契约 `09` §9.6.3）。
  ///
  /// **只收「这一步会真新增」的对象**：重复与冲突不进清单——给一条已存在的
  /// 任务补挂附件属于「改用户现有的东西」，导入的语义是「把这包里的东西
  /// 加进来」，不是「按包里的附件表覆盖本地」。所以重复的任务宁可如实计入
  /// `attachmentRefsSkipped`，也不按标题或时间兜底猜一个本地任务去挂。
  final List<PendingAttachmentRef> pendingAttachmentRefs;

  /// 待写入的用户共享区画像（只含判定为 `added` 的条目）。
  ///
  /// 同内容判 `duplicate`、不同内容判 `conflict` 的条目只进 [groups]
  /// 的回执，不进这里——导入语义是「把包里缺的加进来」，不覆盖本地。
  final List<PortablePortraitFile> portraits;

  /// 待还原的可携表行（表名 → 行，行已过列集校验）。
  ///
  /// **冻结在 plan 里**：apply 不重读包（两阶段之间包在用户可写目录里）。
  final Map<String, List<Map<String, Object?>>> portableTables;

  /// 待导入的文件资产与附件（W3-2）。
  ///
  /// 与 `memoryObjects` 并列而不是塞进 `taskSteps`：文件不走写链
  /// `DomainExecutor`，它的落盘与索引写入是另一条路径。
  final List<PendingFileAsset> fileAssets;

  /// 心智写入时交给校验器的**已知集合上下文**。
  ///
  /// 只影响校验器第 5 项「`sources` 可否解析」的取值来源，不影响九项结构校验
  /// 本身（§10.5.1 末段「四条路一个校验器」）。
  MemoryValidationContextExtra memoryValidationContext =
      const MemoryValidationContextExtra();

  bool get ok => fatalReasons.isEmpty;

  int get added => groups.fold(0, (int a, ImportGroupResult g) => a + g.added);
  int get duplicates =>
      groups.fold(0, (int a, ImportGroupResult g) => a + g.duplicates);
  int get conflicts =>
      groups.fold(0, (int a, ImportGroupResult g) => a + g.conflicts);
  int get rejected =>
      groups.fold(0, (int a, ImportGroupResult g) => a + g.rejected.length);

  /// 只读参考件（审计 yaml）的条数。**不计入 [added]**。
  ///
  /// 确认卡把它单列一行并注明「只读参考，不写入」（A4-④）。
  int get auditOnlyCount =>
      groups.fold(0, (int a, ImportGroupResult g) => a + g.auditOnlyCount);

  /// 确认卡摘要（§10.5.1 第 1 条要求返回的四类数字）。
  Map<String, Object?> summary() => <String, Object?>{
    'bundleId': bundleId,
    'added': added,
    'duplicate': duplicates,
    'conflict': conflicts,
    'rejected': rejected,
    'fatal': fatalReasons.length,
    'engineDegraded': engineDegraded.length,
    'byGroup': <String, Object?>{
      for (final ImportGroupResult g in groups)
        g.pathPatternId: <String, Object?>{
          'added': g.added,
          'duplicate': g.duplicates,
          'conflict': g.conflicts,
          'rejected': g.rejected.length,
          if (g.counters.isNotEmpty) 'counters': g.counters,
        },
    },
  };
}

/// 本机文件根路径的**占位符**。
///
/// 为什么需要它：inspect 阶段还不知道 `filesDir` 的绝对路径（那由 apply 时
/// 构造的 `FileStorageService` 决定），但记录正文的链接重写发生在 inspect。
/// 所以先用占位符生成「相对形态」的链接，apply 时再把占位符替换成真实根。
///
/// **不猜绝对路径**：`/data/user/0/<pkg>/files/...` 这种串在测试与真机上
/// 不同（测试用临时目录），写死会让判据只能在一个环境里过。
const String kFileRootPlaceholder = '__FILE_ROOT__';

/// 预读 `文件/index.yaml`，把「包内路径 → 本机落盘路径」填进上下文。
///
/// 只做映射，不做校验、不写库——校验与账本判重仍由 [_inspectFiles] 负责。
/// 这样记录段可以先用映射改写正文链接，而不必等文件段跑完。
Future<void> _primeFileLinkMappings(
  Directory bundleDir,
  _InspectContext ctx,
) async {
  final File index = File(p.join(bundleDir.path, '文件', 'index.yaml'));
  if (!await index.exists()) return;
  final List<_FileIndexEntry> entries = _parseFileIndex(
    await index.readAsString(),
  );
  for (final _FileIndexEntry e in entries) {
    final String? rel = e.path;
    if (rel == null || rel.isEmpty || !e.present) continue;
    if (e.sha256.isEmpty) continue;
    // 与 `storeHotFile` 同口径：`<root>/<sha><ext>`，ext 取自原文件名。
    final String ext = _extensionOfName(e.originalFileName);
    ctx.fileLinkMappings.add(
      LinkRewrite(from: rel, to: '$kFileRootPlaceholder/${e.sha256}$ext'),
    );
  }
}

/// 取扩展名（含点）。空文件名或无扩展名返回空串。
String _extensionOfName(String name) {
  final int dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return '';
  return name.substring(dot);
}

/// 文件段检查结果（组 + 待导入清单）。
class _FileInspection {
  const _FileInspection({required this.group, required this.assets});
  final ImportGroupResult group;
  final List<PendingFileAsset> assets;
}

/// 检查 `文件/index.yaml` 与包内实物（W3-2）。
///
/// ## 三条判据
///
/// 1. **`present: true` 的条目，包内必须有那个文件且 sha256 一致**。
///    不一致 → 该条 `rejected`（不写半截文件）。
/// 2. **`present: false` 的条目只迁元数据**：索引行照建、`storagePath` 留空。
///    这是导出侧「原件不可读」的如实延续，不是缺陷。
/// 3. **不把笔记复制成文件资产**（契约 `10` §10.2.3 P3 末句）：
///    只处理 `files:` 与 `attachments:` 两段，不扫 `记录/` 下的正文。
Future<_FileInspection> _inspectFiles(
  Directory bundleDir,
  Set<String> actual,
  _InspectContext ctx,
  RecordsDatabase recordsDatabase,
) async {
  final List<ImportItemVerdict> items = <ImportItemVerdict>[];
  final List<PendingFileAsset> assets = <PendingFileAsset>[];

  final File index = File(p.join(bundleDir.path, '文件', 'index.yaml'));
  if (!await index.exists()) {
    return _FileInspection(
      group: ImportGroupResult(
        pathPatternId: 'files',
        path: BundlePaths.fileIndex.pattern,
        domain: ImportTarget.files,
      ),
      assets: assets,
    );
  }

  final String text = await index.readAsString();
  // 极简 YAML 读取：只认导出器写出的那几种行（缩进 + `key: value`）。
  // **不引第三方 YAML**：`pubspec.yaml` 里没有 yaml 包，而本段结构固定。
  final List<_FileIndexEntry> entries = _parseFileIndex(text);

  for (final _FileIndexEntry e in entries) {
    // 只有 `files:` 段（附件段同样处理，kind 区分）。
    final bool isAttachment = e.section == 'attachments';
    final String kind = isAttachment ? 'attachment' : 'file_asset';
    final String sourceId = '${isAttachment ? 'att' : 'file'}-${e.id}';

    if (!e.present) {
      // 原件不在包里：只迁元数据。**不算 added**（没有内容可写），
      // 但也**不是 rejected**——导出侧如实标了 present:false。
      items.add(
        ImportItemVerdict(
          domain: ImportTarget.files,
          kind: kind,
          sourceId: sourceId,
          title: e.title,
          // 原件不在包里 → 不算 added（没有内容可写），也不算冲突。
          // 用 `auditOnly` 标记让确认卡把它列在「只读参考」里。
          verdict: ImportVerdict.duplicate,
          auditOnly: true,
          reason: 'metadata-only:原件不在包内（导出时不可读）',
          contentSha256: e.sha256,
        ),
      );
      continue;
    }

    final String? rel = e.path;
    if (rel == null || !actual.contains(rel)) {
      items.add(
        ImportItemVerdict(
          domain: ImportTarget.files,
          kind: kind,
          sourceId: sourceId,
          title: e.title,
          verdict: ImportVerdict.conflict,
          reason: 'file_missing_in_bundle:$rel',
        ),
      );
      continue;
    }

    // sha256 校验：声明值与实物必须一致（P3）。
    final File blob = File(
      p.join(bundleDir.path, rel.replaceAll('/', p.separator)),
    );
    String? actualSha;
    int actualBytes = 0;
    try {
      final List<int> data = await blob.readAsBytes();
      actualBytes = data.length;
      actualSha = sha256.convert(data).toString();
    } catch (_) {
      actualSha = null;
    }
    if (actualSha == null || actualSha != e.sha256) {
      items.add(
        ImportItemVerdict(
          domain: ImportTarget.files,
          kind: kind,
          sourceId: sourceId,
          title: e.title,
          verdict: ImportVerdict.conflict,
          reason: 'file_sha256_mismatch:${e.sha256}',
        ),
      );
      continue;
    }

    // **必须查账本判重**：否则「同一包导入两次」会把文件恒判 `added`，
    // 重导的「新增」永远不为 0——那正是审计件当初犯过的同一类错
    // （`A4-④`：七个审计件恒判 added）。
    //
    // 文件资产落在 `records` 库（`file_library_entries_v2`），
    // 所以用 `ImportLedger.forRecords`，与记录域共用一张账本表。
    final LedgerClassification cls =
        await ImportLedger.forRecords(recordsDatabase).classify(
          sourceNamespace: 'dshpartner.file',
          sourceId: sourceId,
          contentSha256: actualSha,
        );

    items.add(
      ImportItemVerdict(
        domain: ImportTarget.files,
        kind: kind,
        sourceId: sourceId,
        title: e.title,
        verdict: cls.verdict,
        contentSha256: actualSha,
        reason: cls.verdict == ImportVerdict.duplicate
            ? 'already-imported'
            : null,
      ),
    );
    if (cls.verdict != ImportVerdict.added) continue;
    assets.add(
      PendingFileAsset(
        sourceId: sourceId,
        sourceRowId: e.id,
        title: e.title,
        fileType: e.fileType,
        originalFileName: e.originalFileName,
        bundleRelativePath: rel,
        sha256: actualSha,
        bytes: actualBytes,
        verdict: ImportVerdict.added,
        present: true,
        source: e.source,
      ),
    );
  }

  final ImportGroupResult group = ImportGroupResult(
    pathPatternId: 'files',
    path: BundlePaths.fileIndex.pattern,
    domain: ImportTarget.files,
  )..items.addAll(items);
  // 被拒项进 `rejected`（确认卡要能看见「哪个文件没通过」）。
  for (final ImportItemVerdict i in items) {
    if (i.reason != null && i.reason!.startsWith('file_')) {
      group.rejected.add('${i.sourceId}:${i.reason}');
    }
  }
  return _FileInspection(group: group, assets: assets);
}

/// 一条待导入的文件资产（W3-2）。
///
/// 与业务对象不同，它**不进写链**：文件是「二进制 + 索引行」，
/// 没有域提交器。落盘走 `FileStorageService`（与用户手动导入同一路径），
/// 索引行走 `FileLibraryEntries` 表。
class PendingFileAsset {
  const PendingFileAsset({
    required this.sourceId,
    required this.sourceRowId,
    required this.title,
    required this.fileType,
    required this.originalFileName,
    required this.bundleRelativePath,
    required this.sha256,
    required this.bytes,
    required this.verdict,
    required this.present,
    required this.source,
    this.reason,
  });

  /// 账本用的源标识（`file-<源行 id>`）。
  final String sourceId;

  /// 源设备上的**行 id 本身**（`fl-...`）。本地索引行直接沿用它——
  /// 这样「导出→导入→再导出」的文件名稳定，往返判据不会因为换 id 而红。
  final String sourceRowId;
  final String title;
  final String fileType;
  final String originalFileName;

  /// 包内相对路径（`文件/files/...`）。`present=false` 时为空串。
  final String bundleRelativePath;

  final String sha256;
  final int bytes;
  final ImportVerdict verdict;

  /// 原件是否真的在包里。**false 时只迁元数据，不伪造内容**。
  final bool present;

  /// 包内记录的原始来源；旧包缺少该字段时由文件段类别给出保守默认。
  final String source;

  final String? reason;
}

class PendingMemoryObject {
  const PendingMemoryObject({
    required this.personaKey,
    required this.relativePath,
    required this.frontMatter,
    required this.body,
    required this.contentSha256,
    required this.sourceId,
    required this.verdict,
    this.conflictLocalPath,
  });

  final String personaKey;
  final String relativePath;
  final Map<String, Object?> frontMatter;
  final String body;
  final String contentSha256;
  final String sourceId;
  final ImportVerdict verdict;

  /// 冲突时本地既有对象的路径（展示差异用）。
  final String? conflictLocalPath;
}

/// 一条待写入的用户共享区画像（`用户/portrait/<YYYY-MM-DD>.md`）。
///
/// **与 [PendingMemoryObject] 分开**：画像的落点不是 persona 根，而是共享
/// 用户区（生产环境恒有），写入入口是
/// `MemoryStore.writeSharedPortrait` 而不是 `write`。混在一个清单里会让
/// apply 阶段要么漏分流、要么按 persona 根写错位置。
class PortablePortraitFile {
  const PortablePortraitFile({
    required this.personaKey,
    required this.relativePath,
    required this.frontMatter,
    required this.body,
    required this.existingRevision,
    required this.sourceId,
    required this.contentSha256,
  });

  /// 画像归属的 persona（来自 front-matter 的 `source_persona_key`）。
  final String personaKey;

  /// persona 视角下的相对路径（`portrait/<YYYY-MM-DD>.md`）。
  final String relativePath;

  final Map<String, Object?> frontMatter;
  final String body;

  /// 本地同名对象的当前 revision（无本地对象时为 0）。
  final int existingRevision;

  /// 画像对象 id（`pt-<persona>-<日期>`），用于回执与 fatal 定位。
  final String sourceId;

  final String contentSha256;
}

/// 一条待写的历史会话。
class PendingSession {
  const PendingSession({
    required this.personaKey,
    required this.sessionId,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.engineSessionId,
    required this.archivedAt,
    required this.verdict,
    this.contentSha256 = '',
  });

  final String personaKey;
  final String sessionId;
  final String title;
  final String createdAt;
  final String updatedAt;
  final String? engineSessionId;
  final String? archivedAt;
  final ImportVerdict verdict;

  /// 包内正文的 sha256（账本行的 `contentSha256` 列）。
  ///
  /// **必须有**：会话的判重也走伙伴域账本（`dshpartner.partner.session`），
  /// 没有 hash 就没法区分「相同」与「冲突」，重导会永远判新增。
  final String contentSha256;
}

/// 一条待回填的附件引用（契约 `09` §9.6.3）。
///
/// ## 为什么任务侧要记 stepIndex、记录侧不用
///
/// 记录的 id 是**稳定字符串**（§12.6.1），导入后沿用，所以 apply 拿着源 id
/// 就能直接写引用行。任务的 id 是**本机自增整数**，写链不接受外部指定 id，
/// 导入前的 id 在本机没有意义——只能等写链提交后，按
/// `plan:<planId>:<stepIndex>` 从任务库账本（`writeLedgerTask`）读回真实 id。
/// 所以任务侧必须带着它在写链里的 stepIndex，记录侧必须带着它的源 id。
///
/// 两者合成一个类型而不是两个：它们在 apply 里走同一段回填逻辑（同一个
/// 仓储、同一份 skipped 理由表），分开只会让「挂没挂上」有两个计数源。
class PendingAttachmentRef {
  const PendingAttachmentRef({
    required this.sourceId,
    required this.attachmentIds,
    this.taskStepIndex,
    this.recordId,
    this.skippedReason,
  });

  /// 包内源 id（任务源 id 或记录 id），只用于回执里的人话理由。
  final String sourceId;

  /// 任务侧：该任务在写链里的 stepIndex（`plan:<planId>:<stepIndex>`）。
  final int? taskStepIndex;

  /// 记录侧：记录 id 本身（导入后沿用，不需要读账本）。
  final String? recordId;

  /// 要挂上去的资料库文件 id（包内源 id；文件 id 导入后不 remap）。
  final List<String> attachmentIds;

  /// 非空 = 这条引用**注定回填不了**（重复任务、被拒任务、冲突记录），
  /// apply 只把它计入 [ImportApplyReport.attachmentRefsSkipped]，不写行。
  ///
  /// 为什么要进清单而不是在 inspect 里直接丢掉：回执要能回答「包里明明带了
  /// 附件，为什么没挂上」。丢了就只剩一句「导入成功」。
  final String? skippedReason;
}

/// 一次 apply 的结果。
class ImportApplyReport {
  const ImportApplyReport({
    required this.ok,
    required this.bundleId,
    required this.tasksWritten,
    required this.recordsWritten,
    required this.memoryWritten,
    required this.sessionsWritten,
    required this.auditWritten,
    required this.ledgerRows,
    required this.committedSteps,
    this.failures = const <String>[],
    this.watermarkAdvanced = 0,
    this.importedEventWritten = false,
    this.attachmentRefsWritten = 0,
    this.attachmentRefsSkipped = const <String>[],
    this.portableTablesWritten = const <String, int>{},
  });

  final bool ok;
  final String bundleId;
  final int tasksWritten;
  final int recordsWritten;
  final int memoryWritten;
  final int sessionsWritten;
  final int auditWritten;

  /// 三库导入账本各写了几行（三张表，不是一个）。
  final Map<String, int> ledgerRows;

  /// 写链实际提交的步数（**一步未执行时为 0**）。
  ///
  /// 页面按它分两句说失败：「什么都没有写进去」与「已经写进去 N 步，
  /// 剩下的没有做」。写链跨域不合并事务，前面已提交的步骤是真的提交了，
  /// 说成「已回滚」等于让用户以为不用管（裁定 §三）。
  final int committedSteps;

  final List<String> failures;

  /// 巩固水位推进的条数。**导入必须为 0**（§10.5.2）。
  final int watermarkAdvanced;

  /// 本地 journal 是否写了那一条 `import` 事件（§10.5.4）。
  final bool importedEventWritten;

  /// 回填成功的附件引用**行数**（契约 `09` §9.6.3）。
  ///
  /// 一个任务挂三个文件就是 3，不是 1——回执要能让用户对上「我挂过几个」。
  final int attachmentRefsWritten;

  /// 没回填的条目与原因（人话，带源 id）。
  ///
  /// 不许静默丢：用户看到「导入成功」但附件没挂上，会在几天后才发现，
  /// 那时已经无法判断是包的问题还是本机的问题。
  final List<String> attachmentRefsSkipped;

  /// 可携表逐表实际写入的行数（表名 → 行数）。
  ///
  /// 空表也记 0 而不是省略：回执要能回答「这张表是空的还是没导」，
  /// 缺键与 0 行在用户眼里是两件事。
  final Map<String, int> portableTablesWritten;
}

/// 导入器。
class BundleImporter {
  BundleImporter({
    required this.dataLayer,
    required this.domains,
    this.watermarkStore,
    this.clock,
    this.directMaxSteps = kDirectMaxSteps,
  });

  final PartnerDataLayer dataLayer;

  /// 写链的域提交器（生产：`TaskDomainExecutor` / `RecordDomainExecutor`）。
  ///
  /// **必填**：没有它就等于导入器自己要写业务表，那是第二条写入路径
  /// （契约 `06:56`）。
  final Map<String, DomainExecutor> domains;

  /// 巩固水位（可选：不注入时水位相关检查如实报「未配置」）。
  final WatermarkStore? watermarkStore;

  final DateTime Function()? clock;

  /// 单次导入允许的写链步数上限（默认 [kDirectMaxSteps]）。
  ///
  /// 超限在 [inspect] 阶段就进 `fatalReasons`（`steps_over_limit`），
  /// 让 [apply] 的 `!plan.ok` 提前挡住，做到零写入——而不是等用户点了
  /// 「导入」才在写链开头整批拒掉。参数化是为了让测试用小上限造超限现场。
  final int directMaxSteps;

  DateTime get _now => (clock ?? DateTime.now)();

  /// ---- 阶段 1：inspect（**只读**）----
  ///
  /// 三件事，顺序不可换：
  /// 1. 布局与 manifest 校验（含 hash、引用）；
  /// 2. 逐对象分类（新增 / 相同 / 冲突）；
  /// 3. 冻结写入材料。
  ///
  /// 任一步发现三域损坏 → [ImportPlan.fatalReasons] 非空，`apply` 拒绝执行。
  Future<ImportPlan> inspect(Directory bundleDir) async {
    final List<String> fatal = <String>[];
    final List<ImportGroupResult> groups = <ImportGroupResult>[];

    // ---- 1. manifest ----
    final File manifestFile = File(
      p.join(bundleDir.path, BundlePaths.manifest.pattern),
    );
    if (!await manifestFile.exists()) {
      return ImportPlan(
        bundleId: '',
        bundleDir: bundleDir,
        manifest: _emptyManifest(),
        groups: groups,
        inspectedAt: _now,
        fatalReasons: const <String>['manifest_missing'],
      );
    }
    BundleManifest manifest;
    try {
      manifest = BundleManifest.fromYaml(await manifestFile.readAsString());
    } on FormatException catch (error) {
      return ImportPlan(
        bundleId: '',
        bundleDir: bundleDir,
        manifest: _emptyManifest(),
        groups: groups,
        inspectedAt: _now,
        fatalReasons: <String>['manifest_invalid:${error.message}'],
      );
    }
    fatal.addAll(manifest.validateAgainstLocal());

    // ---- 2. 布局：包内每个文件都必须匹配某条已知模式（§10.2.5 / §10.5.1）----
    final Set<String> actual = await _listFiles(bundleDir);
    for (final String rel in actual) {
      if (!BundlePaths.containsPath(rel)) {
        // 未知路径 = 可能是「不进包」项被塞进来，也可能是别的应用的目录。
        // 两种都必须拒绝（§10.1.2 末句 + zip-slip 同一条纪律）。
        fatal.add('unknown_layout_path:$rel');
      }
    }
    // manifest 声称的路径必须真实存在（引用完整性）。
    for (final String rel in manifest.pathManifest) {
      if (!actual.contains(rel)) fatal.add('manifest_path_missing:$rel');
    }

    // ---- 3. 逐域解析 ----
    final _InspectContext ctx = _InspectContext(
      dataLayer: dataLayer,
      now: _now,
      fatal: fatal,
    );

    // 任务
    final ImportGroupResult taskGroup = await _inspectTasks(
      bundleDir,
      actual,
      ctx,
    );
    groups.add(taskGroup);
    ctx.knownTaskIds.addAll(
      taskGroup.items.map((ImportItemVerdict i) => i.sourceId),
    );
    // **文件索引预读必须在记录段之前**（只读 `文件/index.yaml`，不落盘）：
    // 记录正文里的链接要在记录段改写，而文件段本身排在记录段之后。
    // 落点由 `storeHotFile` 决定（`<root>/<sha><ext>`），sha 与 ext 在包里
    // 已知，所以不需要等文件真的落盘就能算出这个映射。
    await _primeFileLinkMappings(bundleDir, ctx);
    // 记录
    final ImportGroupResult recordGroup = await _inspectRecords(
      bundleDir,
      actual,
      ctx,
    );
    groups.add(recordGroup);
    ctx.knownRecordIds.addAll(
      recordGroup.items.map((ImportItemVerdict i) => i.sourceId),
    );
    // 会话（**必须早于心智**：心智对象的 `sources` 常指向 `session:<id>`，
    // 而校验器第 5 项要求来源可解析。顺序反了会让真实包里的
    // 「从会话派生的 episode」全部判 `unknownCommit`。）
    final ImportGroupResult sessionGroup = await _inspectSessions(
      bundleDir,
      actual,
      ctx,
    );
    groups.add(sessionGroup);
    ctx.knownSessionIds.addAll(
      sessionGroup.items.map((ImportItemVerdict i) => i.sourceId),
    );
    // 心智
    groups.addAll(await _inspectMemory(bundleDir, actual, ctx));
    // 审计
    groups.add(await _inspectAudit(bundleDir, actual, ctx));
    // 文件资产与附件（W3-2）
    final _FileInspection fileInspection = await _inspectFiles(
      bundleDir,
      actual,
      ctx,
      dataLayer.recordsDatabase,
    );
    groups.add(fileInspection.group);
    // 用户共享区画像（W3-2）：落点是 `用户/portrait/<日期>.md`，与 persona 根
    // 下的旧画像（v2 包）并存，两处都收、互不覆盖。
    final ({ImportGroupResult group, List<PortablePortraitFile> files})
    portraitInspection = await _inspectPortraits(bundleDir, actual, ctx);
    groups.add(portraitInspection.group);
    // 可携表（W3-2）：`伙伴/portable/<tableName>.jsonl`，逐表按注册表校验。
    final ({
      ImportGroupResult group,
      Map<String, List<Map<String, Object?>>> rows,
    })
    portableInspection = await _inspectPortableTables(
      bundleDir,
      actual,
      ctx,
      manifest,
    );
    groups.add(portableInspection.group);

    // ---- 4. 引擎段：损坏只降级，不整包拒绝（§10.2.3 / P10）----
    final List<String> engineDegraded = <String>[];
    for (final EngineSessionEntry entry in manifest.engineSessions) {
      final String rel = '引擎/sessions/${entry.sessionId}.zip';
      if (!actual.contains(rel)) {
        engineDegraded.add('engine_zip_missing:${entry.sessionId}');
        continue;
      }
      final String hash = _sha256Bytes(
        await File(p.join(bundleDir.path, rel)).readAsBytes(),
      );
      if (entry.zipSha256 != null && entry.zipSha256 != hash) {
        engineDegraded.add('engine_zip_hash:${entry.sessionId}');
      }
    }

    // ---- 5. manifest 与实物计数交叉核对（§10.2.4）----
    final int actualMemory = ctx.memoryObjects.length;
    final int declaredMemory = manifest.memoryCoverage.fold(
      0,
      (int a, MemoryCoverage c) => a + c.objectFiles,
    );
    if (actualMemory != declaredMemory) {
      fatal.add(
        'memory_coverage_mismatch:declared=$declaredMemory/'
        'actual=$actualMemory',
      );
    }

    // 已知集合：包内声明过的对象 + 本机已有的。
    final Set<String> knownObjectIds = <String>{
      for (final PendingMemoryObject o in ctx.memoryObjects) o.sourceId,
      for (final PendingSession s in ctx.sessions) s.sessionId,
      for (final String id in await _localMemoryIds()) id,
    };
    final Map<String, String> sessionRefs = <String, String>{
      for (final PendingSession s in ctx.sessions) s.sessionId: s.sessionId,
      for (final PartnerSessionRow row
          in await dataLayer.partnerDatabase
              .select(dataLayer.partnerDatabase.partnerSessions)
              .get())
        row.id: row.id,
    };
    // 任务与记录的来源 ID 也从分组里取（step 的 payload 不带来源 ID：
    // 任务的 id 是自增整数，跨设备重号，写链不接受外部指定）。
    final Set<String> knownTaskIds = <String>{
      for (final ImportGroupResult g in groups)
        if (g.domain == ImportTarget.task)
          for (final ImportItemVerdict i in g.items) i.sourceId,
    };
    final Set<String> knownRecordIds = <String>{
      for (final ImportGroupResult g in groups)
        if (g.domain == ImportTarget.records)
          for (final ImportItemVerdict i in g.items) i.sourceId,
    };

    // ---- 6. 写链步数预检（裁定 §二 裁定一）----
    //
    // 批量导入的步数由包内对象数量决定（60 个任务的包就是 68 步），与
    // 「防一个畸形计划无限跑」无关。**在 inspect 阶段就挡住**：让 [apply]
    // 的 `!plan.ok` 提前返回，用户看到的是「这个包装不下」而不是点了
    // 「导入」之后在写链开头被整批拒掉、库里半截数据。
    //
    // 用 `>` 不用 `>=`：步数正好等于上限必须照常执行（边界通过）。
    if (ctx.taskSteps.length + ctx.recordSteps.length > directMaxSteps) {
      fatal.add('steps_over_limit');
    }

    final ImportPlan plan = ImportPlan(
      bundleId: manifest.bundleId,
      bundleDir: bundleDir,
      manifest: manifest,
      groups: groups,
      inspectedAt: _now,
      fatalReasons: fatal,
      memoryObjects: ctx.memoryObjects,
      taskSteps: ctx.taskSteps,
      recordSteps: ctx.recordSteps,
      sessionRows: ctx.sessions,
      auditFiles: ctx.auditFiles,
      journalEventsSnapshot: ctx.journalSnapshot,
      revisionsSnapshot: ctx.revisionsSnapshot,
      indexSnapshot: ctx.indexSnapshotText,
      personaAssets: ctx.personaAssets,
      fileAssets: fileInspection.assets,
      pendingAttachmentRefs: ctx.pendingAttachmentRefs,
      portraits: portraitInspection.files,
      portableTables: portableInspection.rows,
    );
    plan.memoryValidationContext = MemoryValidationContextExtra(
      knownObjectIds: knownObjectIds,
      knownSessionIds: sessionRefs.keys.toSet(),
      knownTaskIds: knownTaskIds,
      knownRecordIds: knownRecordIds,
      knownCauseIds: <String>{},
      knownFilePaths: <String>{},
    );
    plan.engineDegraded.addAll(engineDegraded);
    return plan;
  }

  /// ---- 阶段 2：apply（写链）----
  ///
  /// **前置**：`plan.ok` 必须为真。为假时本方法**不做任何写入**，直接返回
  /// 失败报告——这是「坏包零写入」的执行点（§10.5.1 第 1 条）。
  Future<ImportApplyReport> apply(ImportPlan plan) async {
    if (!plan.ok) {
      return ImportApplyReport(
        ok: false,
        bundleId: plan.bundleId,
        tasksWritten: 0,
        recordsWritten: 0,
        memoryWritten: 0,
        sessionsWritten: 0,
        auditWritten: 0,
        ledgerRows: const <String, int>{},
        failures: <String>['plan_not_ok', ...plan.fatalReasons.take(3)],
        committedSteps: 0,
      );
    }

    final List<String> failures = <String>[];
    int tasks = 0;
    int records = 0;
    // 写链实际提交的步数（没有写链段时保持 0）。失败文案按它分两句：
    // 0 说「什么都没有写进去」，大于 0 说「已经写进去 N 步」。
    int committedSteps = 0;
    int memory = 0;
    int sessions = 0;
    int audit = 0;
    final Map<String, int> ledgerRows = <String, int>{
      'import_ledger_task': 0,
      'import_ledger_records': 0,
      'import_ledger_partner': 0,
    };

    // ---- 1. 任务与记录：**经写链**（唯一的业务写入路径）----
    //
    // **记录正文里的链接占位符在这里落地**：inspect 阶段不知道 `filesDir`
    // 的绝对路径，所以链接先写成 `__FILE_ROOT__/<sha><ext>`；现在
    // `FileStorageService` 的根已知，替换成真实路径。
    //
    // 只替换 `record` 域的步骤，且只替换 `content` 一个字段——任务步骤
    // 没有文件链接，动它们是越界。
    final String fileRoot = p.join(dataLayer.filesDir, 'file_library');
    final List<FrozenStep> resolvedRecordSteps = <FrozenStep>[
      for (final FrozenStep step in plan.recordSteps)
        step.operation == 'create' &&
                (step.payload['content'] as String?)?.contains(
                      kFileRootPlaceholder,
                    ) ==
                    true
            ? FrozenStep(
                stepIndex: step.stepIndex,
                domain: step.domain,
                module: step.module,
                operation: step.operation,
                payload: <String, Object?>{
                  ...step.payload,
                  'content': (step.payload['content']! as String).replaceAll(
                    kFileRootPlaceholder,
                    fileRoot,
                  ),
                },
                baseVersion: step.baseVersion,
                refs: step.refs,
                skippedReason: step.skippedReason,
              )
            : step,
    ];
    final List<FrozenStep> allSteps = <FrozenStep>[
      ...plan.taskSteps,
      ...resolvedRecordSteps,
    ];
    // **planId 必须自己铸并显式传**（契约 `09` §9.6.3）：附件回填要在提交后
    // 按 `plan:<planId>:<stepIndex>` 从任务库账本读回本机任务 id。不传的话
    // 写链内部自己铸一个，导入器拿不到——那就只能按标题或时间猜本机任务，
    // 而猜错会把附件挂到别人身上。铸在 `if` 外面是因为回填段在它后面。
    final String planId = LocalPlanIds.next(() => _now);
    if (allSteps.isNotEmpty) {
      // `executeDirect` 不读 `plans`（用户直编语义），但仍要求一个 store
      // 实例——用本域的伙伴库构造，**不新增任何写入**：该路径只走
      // `_commitBatch` + 各域 executor。
      final WriteChain chain = WriteChain(
        store: ProposalStore(db: dataLayer.partnerDatabase),
        // 同 `home_shell` 的说明（A7-06）：账本不传则 engine 步恒 `failed`。
        engineLedger: EngineActionLedger(db: dataLayer.partnerDatabase),
      );
      final WriteChainResult result = await chain.executeDirect(
        allSteps,
        domains: domains,
        planId: planId,
      );
      committedSteps = result.committedSteps;
      // `tasksWritten` 的口径是**任务行**数，不是步骤数：P4 起任务域的一批里
      // 还含 `create-list` / `create-group` / `set-reminder` 三类步骤
      // （清单、分组、提醒覆盖）。把它们算进「写了几条任务」会让回执撒谎。
      final int taskCreateSteps = plan.taskSteps
          .where((FrozenStep s) => s.operation == 'create')
          .length;
      tasks = result.committedSteps >= plan.taskSteps.length
          ? taskCreateSteps
          : result.committedSteps.clamp(0, taskCreateSteps);
      records = plan.recordSteps.isEmpty
          ? 0
          : (result.committedSteps - plan.taskSteps.length).clamp(
              0,
              plan.recordSteps.length,
            );
      if (!result.ok) {
        // **写链拒绝即止**（`docs/decisions/2026-11-17-四条导入缺陷裁定.md`
        // §四 裁定三）：后面四段一律不执行——导入账本、心智对象、文件资产、
        // 历史会话；同时不写审计摘要（`_writeAuditDigest`）、不推进水位、
        // 不写 journal 的 `import` 事件——这三件都是「导入成功」的记录，
        // 写进去会让下一次导入与巡检读到不存在的成功。
        //
        // **不掩盖已写部分**：写链中途失败时前面已提交的步骤是真的提交了
        // （跨域不合并事务，§5.7.2），如实回报已提交数。
        failures.add('write_chain:${result.code ?? 'unknown'}');
        return ImportApplyReport(
          ok: false,
          bundleId: plan.bundleId,
          tasksWritten: tasks,
          recordsWritten: records,
          memoryWritten: 0,
          sessionsWritten: 0,
          auditWritten: 0,
          ledgerRows: const <String, int>{},
          failures: failures,
          committedSteps: result.committedSteps,
          watermarkAdvanced: 0,
          importedEventWritten: false,
        );
      }
    }

    // ---- 2. 导入账本：逐域、逐库、**与该域业务行同一次事务** ----
    //
    // 任务/记录的账本行只能在写链的域提交器事务里写（那里才是「与业务行
    // 同事务」的唯一位置）。本导入器拿不到那个事务，所以这里写的是
    // **提交后的映射登记**——它仍然是必需的（后续重复导入要靠它判重），
    // 但严格性弱于「同事务」。
    //
    // **这一条必须在报告里如实写清**（见 `SubAgent_W7-1_施工报告.md` 的
    // 偏离节）：契约要求同事务，而写链的 `DomainExecutor` 接口不暴露事务
    // 句柄，导入侧无法加入。见 [attachLedgerToDomain] 说明。
    ledgerRows['import_ledger_task'] = await _recordLedger(
      ImportLedger.forTask(dataLayer.taskDatabase),
      plan,
      ImportTarget.task,
    );
    ledgerRows['import_ledger_records'] = await _recordLedger(
      ImportLedger.forRecords(dataLayer.recordsDatabase),
      plan,
      ImportTarget.records,
    );

    // ---- 3. 心智对象：走 `MemoryStore.write`（唯一心智写入口）----
    for (final PendingMemoryObject object in plan.memoryObjects) {
      if (object.verdict != ImportVerdict.added) continue;
      try {
        await dataLayer.memoryStore.write(
          personaKey: object.personaKey,
          relativePath: object.relativePath,
          frontMatter: object.frontMatter,
          body: object.body,
          // 导入写入时本地 revision 从 0 起（新建对象）；
          // 校验器的「等于当前 + 1」由 store 按磁盘实况核对。
          existingRevision: _diskRevision(
            object.personaKey,
            object.relativePath,
          ),
          actorKind: 'import',
          note: 'bundle=${plan.bundleId}',
          // **同一个校验器，不同的上下文**（§10.5.1 末段「四条路一个校验器」）。
          //
          // 校验器的第 5 项要求 `sources` 的每个元素都能在**已知集合**里解析。
          // 导入时这些引用指向**源设备**的对象（`session:sess-1`、
          // 另一台的 `task:12`），本机根本没有它们；不做这一步的话，
          // 每一个跨设备导出的心智对象都会被判 `unknownCommit` 而全部拒绝——
          // 那等于「导入功能对真实包永远不可用」。
          //
          // 处置：把**包内声明过的**来源 ID 与本机已有 ID 一起作为已知集合。
          // 这不是放宽校验：front-matter 的九项结构校验一项没少，
          // 变的只是「已知集合」这个上下文的取值来源（这正是注入上下文的用意）。
          extra: plan.memoryValidationContext,
        );
        memory += 1;
        ledgerRows['import_ledger_partner'] =
            (ledgerRows['import_ledger_partner'] ?? 0) +
            await _recordMemoryLedger(plan, object);
      } on MemoryWriteException catch (error) {
        // **不静默**：单条心智写失败不影响其他条（心智是文件，逐条独立），
        // 但必须计入 failures 与拒绝计数。
        failures.add('memory:${error.code.name}:${object.sourceId}');
      }
    }

    // ---- 3a. 用户共享区画像（W3-2）----
    //
    // **这是本单最关键的分流**：生产环境 `hasSharedUserRoot` 恒为真，画像的
    // 真实落点是 `user/portrait/<日期>.md`。现状导入一律写 persona 根，
    // 于是换了设备之后 `PortraitStore.read`（先读共享根再回落 persona 根）
    // 读得到对象、但下一次巩固会再写一份到共享根——同一对象两个落点。
    // 这里与 `PortraitStore.write` 同口径分流，不另造第三条路径。
    for (final PortablePortraitFile portrait in plan.portraits) {
      try {
        if (dataLayer.memoryStore.hasSharedUserRoot) {
          await dataLayer.memoryStore.writeSharedPortrait(
            sourcePersonaKey: portrait.personaKey,
            relativePath: portrait.relativePath,
            frontMatter: portrait.frontMatter,
            body: portrait.body,
            existingRevision: portrait.existingRevision,
            extra: plan.memoryValidationContext,
          );
        } else {
          await dataLayer.memoryStore.write(
            personaKey: portrait.personaKey,
            relativePath: portrait.relativePath,
            frontMatter: portrait.frontMatter,
            body: portrait.body,
            existingRevision: portrait.existingRevision,
            actorKind: 'import',
            note: 'bundle=${plan.bundleId}',
            extra: plan.memoryValidationContext,
          );
        }
      } on MemoryWriteException catch (error) {
        failures.add('portrait:${error.code.name}:${portrait.sourceId}');
      }
    }

    // ---- 3b. 可携表（W3-2）----
    //
    // 逐表一个事务：表与表之间没有外键（都是独立状态表），一张表坏掉不该
    // 让前面已还原的表回滚——与写链「跨域不合并事务」同一口径。表内则必须
    // 一次事务写完，否则半张表会留下「换机后只认得一半的人」。
    final Map<String, int> portableTablesWritten = <String, int>{};
    // 表名 → 包内整表正文 hash。inspect 阶段已经算过；apply 必须记**同一个串**，
    // 否则下次 classify 会把「刚导过的表」判成 conflict 而不是 duplicate。
    final Map<String, String> portableTableHashes = <String, String>{
      for (final ImportGroupResult group in plan.groups)
        for (final ImportItemVerdict item in group.items)
          if (item.kind == 'portable_table' &&
              item.verdict == ImportVerdict.added)
            item.sourceId: item.contentSha256,
    };
    for (final PortableTableSpec spec in kPortableTables) {
      // **空表也要记账**：导出侧每张表都写文件（空表写空文件），inspect 已把
      // 它判成 added；若 apply 因「0 行」提前跳过，账本就没有这一行，
      // 重导时五张空表又全部判新增。这不是写入，是登记「这张表已同步」。
      if (!plan.portableTables.containsKey(spec.tableName)) {
        portableTablesWritten[spec.tableName] = 0;
        continue;
      }
      final List<Map<String, Object?>> rows =
          plan.portableTables[spec.tableName] ?? const <Map<String, Object?>>[];
      try {
        final String hash = portableTableHashes[spec.tableName] ?? '';
        await dataLayer.partnerDatabase.transaction(() async {
          await spec.restore(dataLayer.partnerDatabase, rows);
          // **业务行与账本行同事务**：表复原了、账本没记，下次重导会再写
          // 一遍；账本记了、表回滚，重导会误判 duplicate 而跳过真实写入。
          if (hash.isNotEmpty) {
            await ImportLedger.forPartner(dataLayer.partnerDatabase)
                .recordInTransaction(
                  ImportLedgerEntry(
                    domain: ImportDomain.partner,
                    sourceNamespace: 'dshpartner.partner.portable',
                    sourceId: spec.tableName,
                    localId: spec.tableName,
                    contentSha256: hash,
                    importedAt: _now,
                    // 可携表是跨人格的全局实体：清空某人格不该删掉它们的
                    // 导入记录（理由同文件资产账本）。
                    personaKey: '',
                  ),
                );
          }
        });
        portableTablesWritten[spec.tableName] = rows.length;
      } catch (error) {
        failures.add('portable_table:${spec.tableName}:${error.runtimeType}');
      }
    }

    // ---- 3c. 文件资产与附件（W3-2）----
    //
    // **不写半截文件**：sha256 已在 inspect 阶段校验过，这里再算一次是
    // 为了防「inspect 与 apply 之间包被改」——两阶段之间包在用户可写目录里。
    // 不一致就整条跳过并留痕，不写坏文件。
    //
    // 落盘走 `FileStorageService.storeHotFile`（CAS 去重）：同一个文件被
    // 导入两次只占一份磁盘，且 `originalFileUri` 指向的是内容寻址路径，
    // 这正是契约 `10` §10.2.3 P3「`storagePath` 重写后链接有效」的实现形态。
    final FileStorageService fileStorage = FileStorageService(
      backend: RealFileStorageBackend(),
      rootPath: p.join(dataLayer.filesDir, 'file_library'),
    );
    final DateTime fileNow = _now;
    int filesWritten = 0;
    for (final PendingFileAsset asset in plan.fileAssets) {
      if (asset.verdict != ImportVerdict.added) continue;
      final File blob = File(
        p.join(
          plan.bundleDir.path,
          asset.bundleRelativePath.replaceAll('/', p.separator),
        ),
      );
      Uint8List bytes;
      try {
        bytes = await blob.readAsBytes();
      } catch (error) {
        AppLogger.instance.w(
          'bundle 文件段读取失败 sourceId=${asset.sourceId} '
          'type=${error.runtimeType}',
          tag: LogTag.db,
        );
        continue;
      }
      final String actualSha = FileStorageService.computeSha256(bytes);
      if (actualSha != asset.sha256) {
        AppLogger.instance.w(
          'bundle 文件段 sha 不符 sourceId=${asset.sourceId}',
          tag: LogTag.db,
        );
        continue;
      }

      final HotFileStorageResult stored = await fileStorage.storeHotFile(
        bytes,
        asset.originalFileName.isEmpty ? asset.title : asset.originalFileName,
      );

      // 索引行：**沿用源 id**（`file-<源id>`）。
      //
      // 为什么不用「本机时间戳 + 序号」：那会让同一个包导入两次得到两个不同
      // 的 id，于是「导出→导入→再导出」的文件名每次都变——往返判据里
      // 表现为「源包有、目标包没有」+「目标包多出」，两处都红。
      //
      // 文件 id 是 TEXT 主键，加 `file-` 前缀后跨设备重号也不会撞
      // （账本按 `(sourceNamespace, sourceId)` 判重，`localId` 只是本地引用）。
      final String localId = asset.sourceRowId;
      await dataLayer.recordsDatabase
          .into(dataLayer.recordsDatabase.fileLibraryEntriesV2)
          .insertOnConflictUpdate(
            FileLibraryEntriesV2Companion.insert(
              id: localId,
              title: asset.title,
              fileType: Value<String>(
                asset.fileType.isEmpty ? 'other' : asset.fileType,
              ),
              contentSha256: stored.sha256,
              originalFileName: Value<String>(
                asset.originalFileName.isEmpty
                    ? asset.title
                    : asset.originalFileName,
              ),
              originalFileUri: Value<String>(stored.uri),
              originalFileSize: Value<int>(stored.size),
              // 保留包内真实来源；笔记附件等非资料库条目导入后仍不进入资料库。
              source: Value<String>(asset.source),
              createdAt: fileNow,
              updatedAt: fileNow,
            ),
          );
      // **写账本**：不写的话下次 inspect 的 `classify` 查不到，
      // 同一包重导会再把文件判成 `added`（新增永不为 0）。
      await ImportLedger.forRecords(dataLayer.recordsDatabase).record(
        ImportLedgerEntry(
          domain: ImportDomain.records,
          sourceNamespace: 'dshpartner.file',
          sourceId: asset.sourceId,
          localId: localId,
          contentSha256: stored.sha256,
          importedAt: fileNow,
          // **文件资产没有所属人格**（`PendingFileAsset` 无该字段）：文件库是
          // 全局实体（C2），一份文件不属于哪个伙伴。账本行的人格留空串，
          // 清空某个人格时不连带删掉全局文件的导入记录——删了会让下次导入
          // 把同一份文件再写一遍。
          personaKey: '',
        ),
      );
      filesWritten += 1;
    }
    if (filesWritten > 0) {
      AppLogger.instance.i('bundle 文件段写入 files=$filesWritten', tag: LogTag.db);
    }

    // ---- 3c. 附件引用回填（契约 `09` §9.6.3）----
    //
    // ## 为什么必须等文件段之后
    //
    // 引用行的 `attachment_id` 指向资料库行。文件段没跑完就回填，引用会指向
    // 一个还不存在的 id——界面上那行点不开，导出包里是个空 `attachments`。
    // 所以回填前逐条**查资料库本机行**（不是只查本批新写的那些）：同一个包
    // 导入第二次时文件段全部判 duplicate、一条也不写，但资料库里那行还在，
    // 引用照样要能挂上。只认本批新写的 id 会让第二次导入把全部引用算成
    // skipped，那是错的。
    //
    // ## 为什么任务侧要读账本
    //
    // 任务 id 是本机自增整数，写链不接受外部指定 id。包里的 `id=42` 在目标
    // 设备上没有任何意义，**只能**按 `plan:<planId>:<stepIndex>` 去任务库的
    // `writeLedgerTask` 读回真实 id。三个库各有一张同名结构的账本表
    // （`WriteLedgerTask` / `WriteLedgerRecords` / `WriteLedgerPartner`），
    // 任务步骤只在任务库那张里有——查错库会恒读到空。
    //
    // 记录的 id 是稳定字符串（§12.6.1），导入后沿用，所以记录侧不读账本。
    int attachmentRefsWritten = 0;
    final List<String> attachmentRefsSkipped = <String>[];
    if (plan.pendingAttachmentRefs.isNotEmpty) {
      final AttachmentRefsRepository refsRepo = AttachmentRefsRepository(
        dataLayer.recordsDatabase,
      );
      for (final PendingAttachmentRef pending in plan.pendingAttachmentRefs) {
        final String? why = pending.skippedReason;
        if (why != null && why.isNotEmpty) {
          attachmentRefsSkipped.add(why);
          continue;
        }
        // 锚：任务侧要换算成本机 id，记录侧直接用。
        String? anchor;
        final String? recordId = pending.recordId;
        if (recordId != null && recordId.isNotEmpty) {
          anchor = recordId;
        } else {
          final int? stepIndex = pending.taskStepIndex;
          if (stepIndex == null) {
            attachmentRefsSkipped.add('包里这条引用没写清挂给谁，引用没回填:${pending.sourceId}');
            continue;
          }
          final WriteLedgerTaskRow? ledger =
              await (dataLayer.taskDatabase.select(
                    dataLayer.taskDatabase.writeLedgerTask,
                  )..where(
                    (WriteLedgerTask t) =>
                        t.operationId.equals('plan:$planId:$stepIndex'),
                  ))
                  .getSingleOrNull();
          final int? localTaskId = _firstIntInIdsJson(ledger?.recordIdsJson);
          if (localTaskId == null) {
            attachmentRefsSkipped.add('写链账本读不到本机 id:${pending.sourceId}');
            continue;
          }
          anchor = 'task:$localTaskId';
        }
        for (final String attachmentId in pending.attachmentIds) {
          // `attach` 自己核资料库行：不在就返回 false 且**不写行**，
          // 这里如实计入 skipped，不静默、不写孤儿引用。
          final bool linked = await refsRepo.attach(
            recordId: anchor,
            attachmentId: attachmentId,
          );
          if (linked) {
            attachmentRefsWritten += 1;
          } else {
            attachmentRefsSkipped.add(
              '资料库里没有这个文件，引用没挂上:${pending.sourceId}:'
              '$attachmentId',
            );
          }
        }
      }
      if (attachmentRefsWritten > 0 || attachmentRefsSkipped.isNotEmpty) {
        AppLogger.instance.i(
          'bundle 附件引用回填 written=$attachmentRefsWritten '
          'skipped=${attachmentRefsSkipped.length}',
          tag: LogTag.db,
        );
      }
    }

    // ---- 4. 历史会话 ----
    for (final PendingSession session in plan.sessionRows) {
      if (session.verdict != ImportVerdict.added) continue;
      try {
        await dataLayer.partnerDatabase
            .into(dataLayer.partnerDatabase.partnerSessions)
            .insert(
              PartnerSessionsCompanion.insert(
                id: session.sessionId,
                personaKey: session.personaKey,
                title: Value<String>(session.title),
                engineSessionId: Value<String?>(session.engineSessionId),
                createdAt: session.createdAt,
                updatedAt: session.updatedAt,
                archivedAt: Value<String?>(session.archivedAt),
              ),
              mode: InsertMode.insertOrIgnore,
            );
        sessions += 1;
        // **会话也必须进伙伴域账本**（A4-④ 的第二个计数源）。
        //
        // 此前只有心智对象登记账本，会话写完不登记——于是重导时
        // `classify` 查不到这一行，会话段永远判「新增 1」。用户看到的是
        // 「上次导过了，这次又说新增」，与审计件那个矛盾是同一类。
        // 账本行的 `sourceNamespace` 与 inspect 阶段的 `classify` 同一个字面量
        // （`dshpartner.partner.session`），改一处必须改两处。
        await ImportLedger.forPartner(dataLayer.partnerDatabase).record(
          ImportLedgerEntry(
            domain: ImportDomain.partner,
            sourceNamespace: 'dshpartner.partner.session',
            sourceId: session.sessionId,
            localId: session.sessionId,
            contentSha256: session.contentSha256,
            importedAt: _now,
            personaKey: session.personaKey,
          ),
        );
      } catch (error) {
        failures.add('session:${error.runtimeType}');
      }
    }

    // ---- 5. 审计七件：**只写只读审计语义** ----
    //
    // 本工程没有独立的「导入审计表」，契约 §10.5.3 要的是「只写只读审计表、
    // 不进启动对账、不自动续办」。落点是**伙伴域 MD 的审计区**
    // （`personas/<key>/journal/import-audit.md`）——它不是心智对象、
    // 不进水位的输入、不被任何启动对账读。见报告偏离节。
    audit = await _writeAuditDigest(plan);

    // ---- 6. 巩固水位：**不推进**（§10.5.2）----
    //
    // 导入的对象登记为 imported（不进水位的起点），而 `advance` 一次都不调。
    // 因此 `watermarkAdvanced` 恒为 0——这不是「碰巧没推进」，是**不调用**。
    int watermarkAdvanced = 0;
    final WatermarkStore? wm = watermarkStore;
    if (wm != null) {
      final Map<String, Set<String>> byPersona = <String, Set<String>>{};
      for (final PendingMemoryObject object in plan.memoryObjects) {
        if (object.verdict != ImportVerdict.added) continue;
        byPersona
            .putIfAbsent(object.personaKey, () => <String>{})
            .add(object.sourceId);
      }
      for (final MapEntry<String, Set<String>> e in byPersona.entries) {
        // `markImport` 只登记 imported 集合与 `putIfAbsent(id, 1)`，
        // 不调用 `advance`——水位条目数不变。
        await wm.markImport(e.key, e.value, at: _now);
      }
    }

    // ---- 7. 本地 journal：**只加一条 `import` 事件**（§10.5.4）----
    // **只写一条**（§10.5.4：「本地 journal 只新增一条 `import` 事件」）。
    //
    // 一个 bundle 可能带多个 persona 的心智，但「这次导入」是**一个**本地事件：
    // 按 persona 各写一条会让本地流水把一次动作记成 N 次，而 N 是包内
    // persona 数——那是包的形状泄漏到本地时间序里。
    // 事件落在第一个 persona 的 journal（`personaKeys` 是 `Set`，取排序首项
    // 保证可复现）；其余 persona 的导入事实记在 `import-audit.md` 摘要里。
    bool importedEventWritten = false;
    final List<String> keys = dataLayer.personaKeys.toList(growable: false)
      ..sort();
    if (keys.isNotEmpty) {
      try {
        await _appendImportJournalEvent(plan, keys.first);
        importedEventWritten = true;
      } catch (error) {
        failures.add('journal:${error.runtimeType}');
      }
    }

    AppLogger.instance.i(
      'bundle 导入完成 tasks=$tasks records=$records memory=$memory '
      'sessions=$sessions conflict=${plan.conflicts}',
      tag: LogTag.db,
    );

    return ImportApplyReport(
      ok: failures.isEmpty,
      bundleId: plan.bundleId,
      tasksWritten: tasks,
      recordsWritten: records,
      memoryWritten: memory,
      sessionsWritten: sessions,
      auditWritten: audit,
      ledgerRows: ledgerRows,
      failures: failures,
      committedSteps: committedSteps,
      watermarkAdvanced: watermarkAdvanced,
      importedEventWritten: importedEventWritten,
      attachmentRefsWritten: attachmentRefsWritten,
      attachmentRefsSkipped: attachmentRefsSkipped,
      portableTablesWritten: portableTablesWritten,
    );
  }

  /// 从账本行的 `recordIdsJson`（形如 `[42]`）取第一个整数。
  ///
  /// 单条 `create` 步只写一行，所以"第一个"就是它。**解析不出返回 null**，
  /// 由调用方计入 skipped——不猜 id，猜错就是把附件挂到别人身上。
  static int? _firstIntInIdsJson(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return null;
      for (final Object? item in decoded) {
        if (item is int) return item;
        if (item is String) {
          final int? parsed = int.tryParse(item);
          if (parsed != null) return parsed;
        }
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  // -------------------------------------------------------------------------
  // inspect 的各域实现
  // -------------------------------------------------------------------------

  Future<ImportGroupResult> _inspectTasks(
    Directory bundleDir,
    Set<String> actual,
    _InspectContext ctx,
  ) async {
    final ImportGroupResult group = ImportGroupResult(
      pathPatternId: BundlePaths.tasks.id,
      path: BundlePaths.tasks.pattern,
      domain: ImportTarget.task,
    );
    if (!actual.contains(BundlePaths.tasks.pattern)) {
      ctx.fatal.add('tasks_missing');
      return group;
    }
    final String text = await File(
      p.join(bundleDir.path, BundlePaths.tasks.pattern),
    ).readAsString();
    final List<ParsedTaskLine> lines;
    try {
      lines = TaskMarkdownFormat.parse(text);
    } on FormatException catch (error) {
      ctx.fatal.add('tasks_invalid:${error.message}');
      return group;
    }

    // 逐条分类。任务的来源 ID 用包内的整数 id（`dshpartner.task` 命名空间）。
    //
    // **为什么用整数 id 而不是标题**：契约 §10.2.3 要求「还原层级与字段」，
    // 层级靠 `parentTaskId`，标题不是身份（两条同名任务是两个任务）。
    int stepIndex = 0;
    int reminderStepsRestored = 0;

    // **真正排进写链的任务源 id**。
    //
    // 不能拿 `group.items` 里的 `added` 反查：item 在判定「新增」时就加进去了，
    // 而后面还有引用完整性/层级一致性两道闸会把某条任务**撤下**（不排步）。
    // 拿 item 反查会让「被撤下的任务」仍然出现在提醒覆盖的 `taskRef` 里，
    // 提交器解析不到 → 整批 `unexpected`，而根因是导入侧的计数口径错了。
    final Set<int> scheduledTaskIds = <int>{};

    // ---- 0. 清单与分组（`tasks.md` 的人读前言，P4 补）----
    //
    // 层级是三层：`task_lists` → `task_list_groups` → `tasks.parentTaskId`。
    // 只还原第三层（本文件 W7-1 的原状）会让导入后的任务全部落在「收集箱」，
    // 用户看到的是「我的清单没了」——而 `tasks.md` 里其实写全了两层。
    //
    // **为什么这三类步骤必须排在最前**：清单是分组的父、清单/分组是任务的
    // 归属位。提交器解析 `listRef`/`groupRef` 时要求被指向的行**已经在本批
    // 事务里创建过**（`_resolveRefId` 不猜）。
    final TaskTreeIndex tree = TaskTreeIndex.parse(text);
    for (int i = 0; i < tree.lists.length; i++) {
      final ParsedTaskPreambleEntry entry = tree.lists[i];
      final String sourceId = 'list-${entry.id}';
      final String hash = _sha256('list|${entry.name}');
      final LedgerClassification cls =
          await ImportLedger.forTask(dataLayer.taskDatabase).classify(
            sourceNamespace: 'dshpartner.task',
            sourceId: sourceId,
            contentSha256: hash,
          );
      group.items.add(
        ImportItemVerdict(
          domain: ImportTarget.task,
          kind: 'task_list',
          sourceId: sourceId,
          title: entry.name,
          verdict: cls.verdict,
          reason: cls.reason,
          contentSha256: hash,
        ),
      );
      if (cls.verdict != ImportVerdict.added) continue;
      ctx.taskSteps.add(
        FrozenStep(
          stepIndex: stepIndex,
          domain: 'task',
          module: 'bundle',
          operation: 'create-list',
          payload: <String, Object?>{
            // 包里的 id 是**源设备**的自增整数，跨设备必然重号：
            // 只作批内引用键（`refKey`/`listRef`）使用，不落成本机主键。
            'refKey': 'list-${entry.id}',
            'name': entry.name,
            // **排序优先用包里的真值**（W3-3）：导出侧现在写 `sortOrder=`，
            // 直接沿用它，跨设备后仍是原来的绝对序。
            // 旧包没有这个键（只写 `id`）时退回「出现序即原序」：
            // 导出按 `sortOrder` 升序写前言，所以下标就是相对顺序。
            // 全写 0 会让清单顺序变成「数据库插入顺序」，用户看到的
            // 清单抽屉会乱——这是刻意保留的兜底，不是遗留。
            'sortOrder': entry.sortOrder ?? i,
            // **颜色只在包里有时才写**（W3-4）：`null` 表示「源设备也没设」，
            // 此时不传这个键，让本机保持默认；传 null 会被提交器当成
            // 「显式清空」，那是另一种语义。
            if (entry.color != null) 'color': entry.color,
          },
        ),
      );
      stepIndex += 1;
    }
    for (int i = 0; i < tree.groups.length; i++) {
      final ParsedTaskPreambleEntry entry = tree.groups[i];
      final String sourceId = 'group-${entry.id}';
      final String hash = _sha256('group|${entry.name}|${entry.listId}');
      final LedgerClassification cls =
          await ImportLedger.forTask(dataLayer.taskDatabase).classify(
            sourceNamespace: 'dshpartner.task',
            sourceId: sourceId,
            contentSha256: hash,
          );
      group.items.add(
        ImportItemVerdict(
          domain: ImportTarget.task,
          kind: 'task_group',
          sourceId: sourceId,
          title: entry.name,
          verdict: cls.verdict,
          reason: cls.reason,
          contentSha256: hash,
        ),
      );
      if (cls.verdict != ImportVerdict.added) continue;
      ctx.taskSteps.add(
        FrozenStep(
          stepIndex: stepIndex,
          domain: 'task',
          module: 'bundle',
          operation: 'create-group',
          payload: <String, Object?>{
            'refKey': 'group-${entry.id}',
            'listRef': 'list-${entry.listId}',
            'name': entry.name,
            'sortOrder': i,
          },
        ),
      );
      stepIndex += 1;
    }

    // ---- 1. 任务本体 ----
    for (final ParsedTaskLine line in lines) {
      final int? sourceId = line.fields['id'] is int
          ? line.fields['id']! as int
          : int.tryParse('${line.fields['id'] ?? ''}');
      if (sourceId == null) {
        group.rejected.add('task_without_id:${line.title}');
        continue;
      }
      final String hash = _sha256(_taskHashInput(line));
      final LedgerClassification cls =
          await ImportLedger.forTask(dataLayer.taskDatabase).classify(
            sourceNamespace: 'dshpartner.task',
            sourceId: '$sourceId',
            contentSha256: hash,
          );
      final ImportItemVerdict verdict = ImportItemVerdict(
        domain: ImportTarget.task,
        kind: 'task',
        sourceId: '$sourceId',
        title: line.title,
        verdict: cls.verdict,
        reason: cls.reason,
        contentSha256: hash,
      );
      group.items.add(verdict);
      // 附件引用（契约 `09` §9.6.3）：先按「包内带了几条」登记，稍后
      // 按真实判决改口径——重复/冲突的任务**不补挂**（导入的语义是「把包里的
      // 东西加进来」，不是按包内附件表改写用户现有任务）。
      final List<String> declaredAttachments = _parseAttachmentIds(
        line.fields['attachments'],
      );
      if (cls.verdict != ImportVerdict.added) {
        if (declaredAttachments.isNotEmpty) {
          ctx.pendingAttachmentRefs.add(
            PendingAttachmentRef(
              sourceId: '$sourceId',
              attachmentIds: declaredAttachments,
              skippedReason: cls.verdict == ImportVerdict.duplicate
                  ? '任务在包内是重复的，引用没回填:$sourceId'
                  : '任务在包内是冲突的，引用没回填:$sourceId',
            ),
          );
        }
        continue;
      }

      final int? declaredParent = line.fields['parentTaskId'] is int
          ? line.fields['parentTaskId']! as int
          : null;
      final int? declaredList = line.fields['listId'] is int
          ? line.fields['listId']! as int
          : null;
      final int? declaredGroup = line.fields['listGroupId'] is int
          ? line.fields['listGroupId']! as int
          : null;
      // **缩进即层级**：`depth > 0` 但 `parentTaskId` 缺失说明包内层级与
      // 字段不一致（`TaskMarkdownFormat` 的纪律要求两处一致）。这种包不
      // 静默当根任务——那会让子任务跑到最外层（§12.3 处置规则 3 的同一条
      // 理由：不静默放平层级）。
      if (line.depth > 0 && declaredParent == null) {
        group.rejected.add('task_child_without_parent:$sourceId');
        if (declaredAttachments.isNotEmpty) {
          ctx.pendingAttachmentRefs.add(
            PendingAttachmentRef(
              sourceId: '$sourceId',
              attachmentIds: declaredAttachments,
              skippedReason: '任务在包内被拒了，引用没回填:$sourceId',
            ),
          );
        }
        continue;
      }
      // **归属位同理**：任务声明了 `listId`/`listGroupId`，而前言里没有那张
      // 清单/分组（导出侧 `_collect` 取的是 `taskLists` 全表，含已软删，
      // 所以"前言里没有"只可能是包本身不一致）。这时**拒绝该任务**而不是
      // 让它悄悄落进收集箱——用户看不出"我的任务换了一个清单"。
      if (declaredList != null && !tree.listIds.contains(declaredList)) {
        group.rejected.add('task_list_not_in_bundle:$sourceId:$declaredList');
        if (declaredAttachments.isNotEmpty) {
          ctx.pendingAttachmentRefs.add(
            PendingAttachmentRef(
              sourceId: '$sourceId',
              attachmentIds: declaredAttachments,
              skippedReason: '任务在包内被拒了，引用没回填:$sourceId',
            ),
          );
        }
        continue;
      }
      if (declaredGroup != null && !tree.groupIds.contains(declaredGroup)) {
        group.rejected.add('task_group_not_in_bundle:$sourceId:$declaredGroup');
        if (declaredAttachments.isNotEmpty) {
          ctx.pendingAttachmentRefs.add(
            PendingAttachmentRef(
              sourceId: '$sourceId',
              attachmentIds: declaredAttachments,
              skippedReason: '任务在包内被拒了，引用没回填:$sourceId',
            ),
          );
        }
        continue;
      }
      ctx.taskSteps.add(
        FrozenStep(
          stepIndex: stepIndex,
          domain: 'task',
          module: 'bundle',
          operation: 'create',
          payload: <String, Object?>{
            // id 不传给写链：任务 id 是自增整数，跨设备重号不可避免，
            // 写链也不接受外部指定 id（`TaskCommitStep` 的 create 分支不带 id）。
            // 父子关系因此靠「先父后子」的顺序 + `parentRef` 表达，
            // 组织位同理走 `listRef`/`groupRef`（P4 补）。
            'refKey': 'task-$sourceId',
            'title': line.title,
            'content': line.fields['content'],
            'status': line.fields['status'] ?? 'pending',
            'priority': line.fields['priority'] ?? 'medium',
            'source': 'import',
            'plannedStart': line.fields['plannedStart'],
            'plannedEnd': line.fields['plannedEnd'],
            'checklist': line.fields['checklist'],
            'recurrence': line.fields['recurrence'],
            'siblingOrder': line.fields['siblingOrder'],
            'sortOrder': line.fields['sortOrder'],
            // 专注累计（§10.5.3：`focus.yaml` 只读审计，**累计值以
            // `tasks.md` 为准**——所以它必须随任务行还原，不能从审计件补）。
            'focusSeconds': line.fields['focusSeconds'],
            'focusSessions': line.fields['focusSessions'],
            'lastFocusSessionId': line.fields['lastFocusSessionId'],
            if (declaredParent != null) 'parentRef': 'task-$declaredParent',
            if (declaredList != null) 'listRef': 'list-$declaredList',
            if (declaredGroup != null) 'groupRef': 'group-$declaredGroup',
          },
        ),
      );
      if (declaredAttachments.isNotEmpty) {
        // **这一步真会新增**，附件回填挂在它身上：apply 提交后按
        // `plan:<planId>:<stepIndex>` 读回本机任务 id。
        ctx.pendingAttachmentRefs.add(
          PendingAttachmentRef(
            sourceId: '$sourceId',
            taskStepIndex: stepIndex,
            attachmentIds: declaredAttachments,
          ),
        );
      }
      scheduledTaskIds.add(sourceId);
      stepIndex += 1;
    }

    // ---- 2. 提醒覆盖（`任务/reminders.yaml`，P4 补）----
    //
    // **只从任务域读**：规则来源就是包内的这份文件（导出侧从
    // `task_reminder_overrides` 渲染）。不读伙伴域的 `personaSettings` /
    // `reminder_defaults.yaml`——那是本机的全局默认值，导入不得用源设备的
    // 默认值把它盖掉（「无 G 式切换」）。
    final List<ParsedReminderOverride> overrides =
        await _parseReminderOverrides(bundleDir, actual, ctx);
    for (final ParsedReminderOverride override in overrides) {
      // **覆盖行只挂在「本批真的会创建」的任务上**（`scheduledTaskIds`，
      // 不是 `group.items` 的 added —— 后者含后来被撤下的任务）。
      //
      // 任务判「相同」= 本机已有那一行，但本机 id 与包内 id 不同（自增整数
      // 跨设备重号）。写链只能按本批 `taskRef` 解析，拿不到「源 id →
      // 本机 id」的映射——这是写链能力缺口（见报告），不猜、不按标题兜底。
      if (!scheduledTaskIds.contains(override.taskId)) {
        final bool taskInBundle = group.items.any(
          (ImportItemVerdict i) =>
              i.kind == 'task' && i.sourceId == '${override.taskId}',
        );
        group.rejected.add(
          taskInBundle
              ? 'reminder_deferred_no_local_id:${override.taskId}'
              : 'reminder_for_unknown_task:${override.taskId}',
        );
        if (taskInBundle) {
          group.counters['reminder_overrides_deferred'] =
              (group.counters['reminder_overrides_deferred'] ?? 0) + 1;
        }
        continue;
      }
      ctx.taskSteps.add(
        FrozenStep(
          stepIndex: stepIndex,
          domain: 'task',
          module: 'bundle',
          operation: 'set-reminder',
          payload: <String, Object?>{
            'taskRef': 'task-${override.taskId}',
            'mode': override.mode,
            'leadMinutes': override.leadMinutes,
            'fixedTime': override.fixedTime,
            'updatedAt': override.updatedAt,
          },
        ),
      );
      stepIndex += 1;
      reminderStepsRestored += 1;
    }

    // 分组结果里补可见计数（确认卡要看得见它会写几行）。
    //
    // **为什么不塞进 `group.items`**：items 是**有业务身份的对象**（每个都会
    // 落一行导入账本映射）。「还原了 2 条清单、3 条提醒」不是对象，是一条
    // 计数事实；把它当 item 会让账本里出现 `sourceId=tasks.md#preamble`
    // 这种没有 localId 的行，那是自造脏数据。
    if (tree.lists.isNotEmpty) group.counters['task_lists'] = tree.lists.length;
    if (tree.groups.isNotEmpty) {
      group.counters['task_groups'] = tree.groups.length;
    }
    if (reminderStepsRestored > 0) {
      group.counters['reminder_overrides'] = reminderStepsRestored;
    }
    return group;
  }

  /// 读 `任务/reminders.yaml`（P4）。
  ///
  /// ## 只从任务域读
  ///
  /// 规则来源只有这份文件（导出侧 `TaskReminderFormat.render` 从
  /// `task_reminder_overrides` 渲染，是本机任务域的真值投影）。
  /// **不读伙伴域**：全局默认值在 `personas/<key>/reminder_defaults.yaml`，
  /// 那是**本机**的默认值；导入拿源设备的默认值去覆盖它，等于换了一台设备
  /// 就顺手改了用户在这台设备上的提醒习惯——那正是 P4 要排除的「G 式切换」。
  /// 所以本方法只出现在 `ImportTarget.task` 的分组里，不碰
  /// `dataLayer.partnerDatabase`、不碰 `PersonaSettingsStore`。
  ///
  /// ## 解析失败 = 整包拒绝
  ///
  /// 与 `tasks.md` 同一条纪律：半解析出来的规则会让「哪些任务的提醒变了」
  /// 无法回答，比没有规则更难收拾（§10.5.1 第 1 条 fail-closed）。
  Future<List<ParsedReminderOverride>> _parseReminderOverrides(
    Directory bundleDir,
    Set<String> actual,
    _InspectContext ctx,
  ) async {
    final String rel = BundlePaths.reminders.pattern;
    if (!actual.contains(rel)) {
      // 契约把 reminders.yaml 列为必备路径（§10.2.1 的树）；缺失即整包拒绝。
      ctx.fatal.add('reminders_missing');
      return <ParsedReminderOverride>[];
    }
    final String text = await File(p.join(bundleDir.path, rel)).readAsString();
    final result = TaskReminderFormat.parse(text);
    ctx.fatal.addAll(result.errors);
    return result.rows;
  }

  Future<ImportGroupResult> _inspectRecords(
    Directory bundleDir,
    Set<String> actual,
    _InspectContext ctx,
  ) async {
    final ImportGroupResult group = ImportGroupResult(
      pathPatternId: BundlePaths.recordArchived.id,
      path: '记录/',
      domain: ImportTarget.records,
    );
    final List<String> recordFiles =
        actual
            .where((String rel) => rel.startsWith('记录/') && rel.endsWith('.md'))
            .toList(growable: false)
          ..sort();
    // **`stepIndex` 必须在整个导入里唯一**，不能按域各自从 0 数：
    // `FrozenStep.operationId(planId) = 'plan:<planId>:<stepIndex>'` 是域账本的
    // 幂等键（契约 `06` §6.1.4），两个域各有一个 index=0 就会撞同一个键——
    // 账本 upsert 覆盖前一行，而业务行是两行。实测表现：第 0 条记录写不进去、
    // 整次导入报 `write_chain:unexpected`，且根因在账本而不是记录本身。
    int stepIndex = ctx.taskSteps.length;
    final Set<String> registeredTypes = <String>{
      for (final RecordTypeV2Row t
          in await dataLayer.recordsDatabase
              .select(dataLayer.recordsDatabase.recordTypesV2)
              .get())
        t.typeKey,
    };
    final Set<String> bundleTypes = <String>{};
    if (actual.contains(BundlePaths.recordTypes.pattern)) {
      final Object? decoded = loadYaml(
        await File(
          p.join(bundleDir.path, BundlePaths.recordTypes.pattern),
        ).readAsString(),
      );
      if (decoded is Map && decoded['types'] is List) {
        for (final Object? item in decoded['types']! as List) {
          if (item is Map && item['typeKey'] is String) {
            bundleTypes.add(item['typeKey']! as String);
          }
        }
      }
    }

    for (final String rel in recordFiles) {
      final String text = await File(p.join(bundleDir.path, rel))
          .readAsString();
      final ({Map<String, Object?> frontMatter, String body})? split =
          RecordFrontMatter.split(text);
      if (split == null) {
        ctx.fatal.add('record_frontmatter_invalid:$rel');
        continue;
      }
      final String id = '${split.frontMatter['id'] ?? ''}';
      if (id.isEmpty) {
        ctx.fatal.add('record_id_missing:$rel');
        continue;
      }
      final String typeKey = '${split.frontMatter['typeKey'] ?? ''}';
      // §10.2.3「不自动注册」：包内有本地未注册类型时 inspect 明示，
      // 用户确认后走类型管理入口。这里**拒绝该类记录**并给出稳定原因，
      // 而不是悄悄按 note 落库（那会让用户的数据变成另一种类型）。
      if (!registeredTypes.contains(typeKey) &&
          !bundleTypes.contains(typeKey)) {
        group.rejected.add('unregistered_type:$typeKey:$id');
        continue;
      }
      final String bodyHash = _sha256(split.body);
      final String declaredHash = '${split.frontMatter['contentSha256'] ?? ''}';
      if (declaredHash.isNotEmpty && declaredHash != bodyHash) {
        // **hash 不符整包拒绝**（§10.5.1 第 1 条：hash 校验失败 fail-closed）。
        ctx.fatal.add('record_hash_mismatch:$id');
        continue;
      }
      final LedgerClassification cls =
          await ImportLedger.forRecords(dataLayer.recordsDatabase).classify(
            sourceNamespace: 'dshpartner.records',
            sourceId: id,
            contentSha256: bodyHash,
          );
      // **记录域与心智同一条纪律**（§10.5.6）：记录的 id 是**稳定字符串**
      // （§12.6.1：跨库引用与导出往返），所以本地可能本来就有同 id 的行，
      // 而账本里没有映射（首次导入、或账本被删库重建）。此时 `added` 会让
      // 写链用同 id 再插一行 → 主键冲突 → 整批 `unexpected`，
      // 表现是「包里的记录导不进去」而错误码只说 `unexpected`。
      //
      // 语义与心智一致：同 id 同内容 → 跳过计「相同」；同 id 不同内容
      // → 可见冲突，不覆盖。
      final ImportVerdict recordVerdict;
      final String? recordReason;
      final RecordV2Row? existingRecord =
          await (dataLayer.recordsDatabase.select(
            dataLayer.recordsDatabase.recordsV2,
          )..where((RecordsV2 t) => t.id.equals(id))).getSingleOrNull();
      if (cls.verdict == ImportVerdict.added && existingRecord != null) {
        final String localHash = _sha256(existingRecord.content);
        if (localHash == bodyHash) {
          recordVerdict = ImportVerdict.duplicate;
          recordReason = 'local_identical';
        } else {
          recordVerdict = ImportVerdict.conflict;
          recordReason = 'local_content_differs';
        }
      } else {
        recordVerdict = cls.verdict;
        recordReason = cls.reason;
      }
      group.items.add(
        ImportItemVerdict(
          domain: ImportTarget.records,
          kind: 'record',
          sourceId: id,
          title: '${split.frontMatter['title'] ?? ''}',
          verdict: recordVerdict,
          reason: recordReason,
          contentSha256: bodyHash,
        ),
      );
      final List<String> recordAttachments = _parseAttachmentIds(
        split.frontMatter['attachments'],
      );
      if (recordVerdict != ImportVerdict.added) {
        if (recordAttachments.isNotEmpty) {
          ctx.pendingAttachmentRefs.add(
            PendingAttachmentRef(
              sourceId: id,
              attachmentIds: recordAttachments,
              skippedReason: recordVerdict == ImportVerdict.duplicate
                  ? '记录在包内是重复的，引用没回填:$id'
                  : '记录在包内是冲突的，引用没回填:$id',
            ),
          );
        }
        continue;
      }
      if (recordAttachments.isNotEmpty) {
        // 记录的 id 导入后沿用，所以这里直接带着源 id——apply 不用读账本。
        ctx.pendingAttachmentRefs.add(
          PendingAttachmentRef(
            sourceId: id,
            recordId: id,
            attachmentIds: recordAttachments,
          ),
        );
      }
      ctx.recordSteps.add(
        FrozenStep(
          stepIndex: stepIndex,
          domain: 'records',
          module: 'bundle',
          operation: 'create',
          payload: <String, Object?>{
            // 记录 id 是稳定字符串（跨库引用与导出往返，§12.6.1），
            // 所以可以直接沿用包内 id——这正是「remap ID」对记录域的实现：
            // 不需要 remap，因为 id 本来就是全局唯一的稳定值。
            'id': id,
            'typeKey': typeKey,
            'title': split.frontMatter['title'] ?? '',
            // **正文里的文件链接改回本机落盘路径**（契约 P3 的 `inline_md`）。
            //
            // 导出侧把链接改写成了包内相对路径（`文件/files/...`），
            // 这里按「该文件导入后会落在哪」反查回去。落点由
            // `FileStorageService.storeHotFile` 决定：`<root>/<sha><ext>`，
            // 而 sha 与 ext 在包里已知——所以**在 inspect 阶段就能算出来**，
            // 不需要等文件真的落盘。
            //
            // 为什么不在 apply 里改：`FrozenStep.payload` 参与
            // `payloadHash`，改了会让账本对账口径与 inspect 时不一致。
            'content': RecordLinkRewriter.rewrite(
              split.body,
              ctx.fileLinkMappings,
            ).text,
            'kind': split.frontMatter['kind'],
            'folderPath': split.frontMatter['folderPath'],
            'fieldsJson': split.frontMatter['fields'] ?? '{}',
            'source': 'import',
          },
        ),
      );
      stepIndex += 1;
    }
    return group;
  }

  Future<List<ImportGroupResult>> _inspectMemory(
    Directory bundleDir,
    Set<String> actual,
    _InspectContext ctx,
  ) async {
    final List<ImportGroupResult> groups = <ImportGroupResult>[];
    // 逐 personaKey 分组（路径第 3 段）。
    final Map<String, List<String>> byPersona = <String, List<String>>{};
    for (final String rel in actual) {
      if (!rel.startsWith('伙伴/personas/')) continue;
      final List<String> parts = rel.split('/');
      if (parts.length < 4) continue;
      byPersona.putIfAbsent(parts[2], () => <String>[]).add(rel);
    }

    for (final MapEntry<String, List<String>> e in byPersona.entries) {
      final String personaKey = e.key;
      final ImportGroupResult group = ImportGroupResult(
        pathPatternId: BundlePaths.memoryEpisodes.id,
        path: '伙伴/personas/$personaKey/memory/',
        domain: ImportTarget.partner,
      );
      if (!dataLayer.personaKeys.contains(personaKey)) {
        // 未知 persona：整包拒绝。落一个不在白名单的 persona 目录会绕过
        // `MemoryPathJail`（它的判据就是「第一段必须是当前 pack 的 key」）。
        ctx.fatal.add('persona_not_allowed:$personaKey');
        groups.add(group);
        continue;
      }
      // 快照类（只读审计，不写）
      final List<String> memoryDirs = <String>[
        'self_narrative',
        // L4 每日画像（`memory/portrait/<YYYY-MM-DD>.md`）。不在这里列出来，
        // 带画像的包会被判 `memory_path_unknown` 整包拒绝——这正是本波修的那条。
        'portrait',
        'episodes',
        'impressions',
        'beliefs',
        'work_context',
        'environment_facts',
        'action_experience',
      ];
      // ---- 预扫描：先把本 persona 的全部对象 ID 收进已知集合 ----
      //
      // 心智对象的 `sources` 可以指向**同 persona 的另一个心智对象**
      // （典型：L1 段引用派生它的 episode）。`listSync` 的返回顺序不保证，
      // 若边遍历边校验，一条引用「还没遍历到」的对象就会被判
      // `unknownCommit`——表现是「包内自洽的包只有一部分能导入」。
      //
      // 两遍扫描是这类「引用图内自洽」问题的最小解法：先收 ID，再判内容。
      for (final String rel in e.value) {
        final String sub = rel.substring(
          '伙伴/personas/$personaKey/memory/'.length,
        );
        if (sub.startsWith('journal/')) continue;
        if (sub == 'SOUL.md' || sub == 'MEMORY.md' || sub == 'self_state.md') {
          continue;
        }
        final MemoryDocument? doc = MemoryDocument.tryParse(
          await File(p.join(bundleDir.path, rel)).readAsString(),
        );
        final String? id = doc?.id;
        if (id != null && id.isNotEmpty) ctx.knownObjectIdCandidates.add(id);
      }

      for (final String rel in e.value) {
        final String sub = rel.substring(
          '伙伴/personas/$personaKey/memory/'.length,
        );
        if (sub == 'SOUL.md' || sub == 'MEMORY.md' || sub == 'self_state.md') {
          if (sub == 'MEMORY.md') {
            ctx.indexSnapshotText = await File(p.join(bundleDir.path, rel))
                .readAsString();
          } else {
            ctx.snapshots[sub] = await File(p.join(bundleDir.path, rel))
                .readAsString();
          }
          continue;
        }
        if (sub == 'journal/events.md') {
          ctx.journalSnapshot = await File(p.join(bundleDir.path, rel))
              .readAsString();
          continue;
        }
        if (sub.startsWith('journal/revisions/')) {
          ctx.revisionsSnapshot[sub.substring(
            'journal/revisions/'.length,
          )] = await File(p.join(bundleDir.path, rel))
              .readAsString();
          continue;
        }
        final int slash = sub.indexOf('/');
        if (slash < 0) continue;
        final String areaName = sub.substring(0, slash);
        if (!memoryDirs.contains(areaName)) {
          ctx.fatal.add('memory_path_unknown:$sub');
          continue;
        }
        final String fileName = sub.substring(slash + 1);
        final String raw = await File(p.join(bundleDir.path, rel))
            .readAsString();
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        if (doc == null) {
          // §10.5.1 末段：心智写入必须过校验器；front-matter 解析不了的
          // 对象连「是不是心智对象」都判不了，整包拒绝。
          ctx.fatal.add('memory_frontmatter_invalid:$sub');
          continue;
        }
        // §10.2.5：文件名与 front-matter 身份不一致即拒绝导入。
        final String? id = doc.id;
        if (id == null || id.isEmpty) {
          ctx.fatal.add('memory_id_missing:$sub');
          continue;
        }
        if (areaName == 'self_narrative') {
          final String? sectionKey = doc.sectionKey;
          if (sectionKey == null ||
              fileName != '$sectionKey.md' ||
              !NarrativeSection.isKnown(sectionKey)) {
            ctx.fatal.add('memory_section_key_invalid:$sub');
            continue;
          }
        } else if (areaName == 'portrait') {
          // 画像的文件名是**日期**、对象 ID 是 `pt-<persona>-<日期>`，
          // 与「文件名 == <对象 id>.md」这条对不上，故单独判。
          //
          // 日期键只从 `period_end` 取（画像的覆盖区间终点就是那一天）——
          // 不拿文件名反推：反推等于「包写什么就信什么」，id 与路径能一起漂。
          final String? end = doc.periodEnd;
          final DateTime? at = end == null
              ? null
              : tryParsePortraitDateKey(end);
          if (at == null) {
            ctx.fatal.add('memory_portrait_date_invalid:$sub');
            continue;
          }
          final String dateKey = portraitDateKey(at);
          if (sub != portraitRelativePath(dateKey) ||
              id != portraitObjectId(personaKey, dateKey)) {
            ctx.fatal.add('memory_portrait_name_mismatch:$sub');
            continue;
          }
        } else if (fileName != '$id.md') {
          ctx.fatal.add('memory_filename_mismatch:$sub');
          continue;
        }

        // **在 inspect 阶段就跑一遍校验器**（§10.5.1 末段「四条路一个校验器」
        // + 第 1 条「inspect 只读、不完整或损坏的包 fail-closed，不写任何域」）。
        //
        // 只在 apply 阶段校验是不够的：那时前面几条对象已经写进本地了，
        // 「坏 front-matter 导入零写入」就不成立。校验器本身不碰 IO
        // （它的第 2 项由 store 在写前再判一次 jail），所以在只读阶段调用安全。
        try {
          await MemoryWriteValidator.validate(
            MemoryWriteRequest(
              personaKey: personaKey,
              relativePath: sub,
              frontMatter: doc.frontMatter,
              body: doc.body,
            ),
            context: MemoryValidationContext(
              existingRevision: 0,
              knownObjectIds: ctx.knownObjectIdCandidates,
              knownSessionIds: ctx.knownSessionIds,
              knownTaskIds: ctx.knownTaskIds,
              knownRecordIds: ctx.knownRecordIds,
            ),
            jail: dataLayer.jail,
          );
        } on MemoryWriteException catch (error) {
          // 整包拒绝：一条非法对象说明导出侧没走校验器（或是被篡改的包）。
          ctx.fatal.add('memory_invalid:${error.code.name}:$sub');
          continue;
        }

        final String hash = _sha256(
          MemoryDocument.renderForWrite(doc.frontMatter, doc.body),
        );
        final LedgerClassification cls =
            await ImportLedger.forPartner(dataLayer.partnerDatabase).classify(
              sourceNamespace: 'dshpartner.partner',
              sourceId: id,
              contentSha256: hash,
            );
        // **账本之外还有第二个判重面：本地磁盘上的同名对象**。
        //
        // 为什么必须有这一层：账本只在「本机导入过这个包」时才有行。
        // 一个对象可能本地本来就有（用户手写、或旧版本导入但账本被删库重建），
        // 而账本里没有映射——此时 `classify` 会返回 `added`，写入器随后按
        // §4.2.3 第 6 项（revision 必须等于当前 + 1）拒绝，整条导入报
        // `memory-conflict`。表现是「包里明明有的东西导不进去，原因却是冲突」。
        //
        // 正确语义（§10.5.6）：同一身份、内容相同 → 跳过计「相同」；
        // 内容不同 → **可见冲突**，不覆盖。两种都不该尝试写。
        final String? localRaw = await dataLayer.memoryStore.readRaw(
          personaKey,
          sub,
        );
        final LedgerClassification effective;
        if (cls.verdict == ImportVerdict.added && localRaw != null) {
          final String localHash = _sha256(localRaw);
          effective = localHash == hash
              ? LedgerClassification(
                  verdict: ImportVerdict.duplicate,
                  reason: 'local_identical',
                )
              : LedgerClassification(
                  verdict: ImportVerdict.conflict,
                  reason: 'local_content_differs',
                );
        } else {
          effective = cls;
        }
        // 冲突时展示必须含 revision 与 updated_at 两侧值（§10.5.6 末条）。
        final ImportItemVerdict verdict = ImportItemVerdict(
          domain: ImportTarget.partner,
          kind: 'memory',
          sourceId: id,
          title: doc.summary ?? '',
          verdict: effective.verdict,
          contentSha256: hash,
          reason: effective.verdict == ImportVerdict.conflict
              ? 'local=local_content_differs '
                    'revision_bundle=${doc.revision} '
                    'updated_at_bundle=${doc.updatedAt ?? ''} '
                    'hash_bundle=${hash.substring(0, 8)}'
              : effective.reason,
        );
        group.items.add(verdict);
        ctx.memoryObjects.add(
          PendingMemoryObject(
            personaKey: personaKey,
            relativePath: sub,
            frontMatter: doc.frontMatter,
            body: doc.body,
            contentSha256: hash,
            sourceId: id,
            verdict: effective.verdict,
          ),
        );
        // 包内 journal 与 MEMORY.md 的 hash 记进审计（§10.5.4）。
      }
      groups.add(group);
    }
    return groups;
  }

  /// 读包内的用户共享区画像（W3-2）。
  ///
  /// ## 为什么单独一段
  ///
  /// 生产环境的画像真实落点是共享用户区（`user/portrait/<日期>.md`），
  /// 不是 persona 根；[_inspectMemory] 只管 `伙伴/personas/<key>/memory/`，
  /// 两者不是同一批对象。旧包（布局 v2）把画像放在 persona 根，仍由
  /// [_inspectMemory] 照旧处理——两处都收，互不覆盖。
  ///
  /// 判重用**同一分流读本地**：先 `readSharedPortraitRaw`（共享根）
  /// 再回落 `readRaw`（persona 根）。只读 persona 根会在生产环境查不到
  /// 本地已有画像，把「相同」误判成「新增」，随后 apply 写共享根时
  /// 撞 revision 冲突。
  Future<({ImportGroupResult group, List<PortablePortraitFile> files})>
  _inspectPortraits(
    Directory bundleDir,
    Set<String> actual,
    _InspectContext ctx,
  ) async {
    final ImportGroupResult group = ImportGroupResult(
      pathPatternId: BundlePaths.userPortrait.id,
      path: '用户/portrait/',
      domain: ImportTarget.partner,
    );
    final List<PortablePortraitFile> files = <PortablePortraitFile>[];
    final List<String> rels =
        actual
            .where(
              (String rel) =>
                  rel.startsWith('用户/portrait/') && rel.endsWith('.md'),
            )
            .toList()
          ..sort();
    for (final String rel in rels) {
      final String raw = await File(p.join(bundleDir.path, rel)).readAsString();
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) {
        ctx.fatal.add('portrait_frontmatter_invalid:$rel');
        continue;
      }
      // 日期键只从 `period_end` 取（与 [_inspectMemory] 同口径）：不拿文件名
      // 反推——反推等于「包写什么就信什么」，id 与路径能一起漂。
      final String? end = doc.periodEnd;
      final DateTime? at = end == null ? null : tryParsePortraitDateKey(end);
      if (at == null) {
        ctx.fatal.add('portrait_date_invalid:$rel');
        continue;
      }
      final String dateKey = portraitDateKey(at);
      final String relativePath = portraitRelativePath(dateKey);
      if (rel != '用户/$relativePath') {
        ctx.fatal.add('portrait_name_mismatch:$rel');
        continue;
      }
      // 先取 `source_persona_key`，回落 `persona_key`：渲染器
      // （`MemoryDocument.renderForWrite`）只输出白名单键，
      // `source_persona_key` 不在其内，写盘时会被静默丢弃——生产环境的
      // 真实画像文件只有 `persona_key`。两边都读，别让真实包判成非法。
      final String personaKey =
          '${doc.frontMatter['source_persona_key'] ?? doc.frontMatter['persona_key'] ?? ''}';
      if (personaKey.isEmpty) {
        ctx.fatal.add('portrait_persona_missing:$rel');
        continue;
      }
      if (!dataLayer.personaKeys.contains(personaKey)) {
        // 与 [_inspectMemory] 同一条：未知 persona 整包拒绝。落一个不在
        // 白名单的 persona 会绕过 `MemoryPathJail` 的判据。
        ctx.fatal.add('persona_not_allowed:$personaKey');
        continue;
      }
      final String? id = doc.id;
      if (id == null ||
          id.isEmpty ||
          id != portraitObjectId(personaKey, dateKey)) {
        ctx.fatal.add('portrait_id_mismatch:$rel');
        continue;
      }
      try {
        // 共享根写入不走 jail（`writeSharedPortrait` 内部传 jail: null），
        // 所以这里也用 null——路径合法性已由上面的相对路径比对保证。
        await MemoryWriteValidator.validate(
          MemoryWriteRequest(
            personaKey: personaKey,
            relativePath: relativePath,
            frontMatter: doc.frontMatter,
            body: doc.body,
          ),
          context: MemoryValidationContext(
            existingRevision: 0,
            knownObjectIds: ctx.knownObjectIdCandidates,
            knownSessionIds: ctx.knownSessionIds,
            knownTaskIds: ctx.knownTaskIds,
            knownRecordIds: ctx.knownRecordIds,
          ),
          jail: null,
        );
      } on MemoryWriteException catch (error) {
        ctx.fatal.add('portrait_invalid:${error.code.name}:$rel');
        continue;
      }
      final String hash = _sha256(
        MemoryDocument.renderForWrite(doc.frontMatter, doc.body),
      );
      String? localRaw;
      if (dataLayer.memoryStore.hasSharedUserRoot) {
        localRaw = await dataLayer.memoryStore.readSharedPortraitRaw(
          relativePath,
        );
      }
      localRaw ??= await dataLayer.memoryStore.readRaw(
        personaKey,
        relativePath,
      );
      final ImportVerdict verdict;
      if (localRaw == null) {
        verdict = ImportVerdict.added;
      } else {
        verdict = _sha256(localRaw) == hash
            ? ImportVerdict.duplicate
            : ImportVerdict.conflict;
      }
      group.items.add(
        ImportItemVerdict(
          domain: ImportTarget.partner,
          kind: 'portrait',
          sourceId: id,
          title: doc.summary ?? '',
          verdict: verdict,
          contentSha256: hash,
          reason: verdict == ImportVerdict.conflict
              ? 'local_content_differs'
              : null,
        ),
      );
      if (verdict != ImportVerdict.added) continue;
      files.add(
        PortablePortraitFile(
          personaKey: personaKey,
          relativePath: relativePath,
          frontMatter: doc.frontMatter,
          body: doc.body,
          existingRevision: localRaw == null
              ? 0
              : (MemoryDocument.tryParse(localRaw)?.revision ?? 0),
          sourceId: id,
          contentSha256: hash,
        ),
      );
    }
    return (group: group, files: files);
  }

  /// 读包内的可携表（`伙伴/portable/<tableName>.jsonl`）。
  ///
  /// ## 三条判据
  ///
  /// 1. 行必须是合法 CanonicalJson（一条坏行 = 这张表损坏 = 整包拒绝）；
  /// 2. 列集必须与注册表逐字一致（多列少列都拒绝，不「尽力而为」）；
  /// 3. 声明条数（manifest.portableTables）与实际行数必须相等。
  ///
  /// 声明缺键（v2 旧包）时整表跳过：旧包没有这段，不能因此判坏包。
  Future<
    ({ImportGroupResult group, Map<String, List<Map<String, Object?>>> rows})
  >
  _inspectPortableTables(
    Directory bundleDir,
    Set<String> actual,
    _InspectContext ctx,
    BundleManifest manifest,
  ) async {
    final ImportGroupResult group = ImportGroupResult(
      pathPatternId: BundlePaths.portableTable.id,
      path: '伙伴/portable/',
      domain: ImportTarget.partner,
    );
    final Map<String, List<Map<String, Object?>>> rows =
        <String, List<Map<String, Object?>>>{};
    for (final PortableTableSpec spec in kPortableTables) {
      final String rel = '伙伴/portable/${spec.tableName}.jsonl';
      final int? declared = manifest.portableTables[spec.tableName];
      final File file = File(p.join(bundleDir.path, rel));
      if (!await file.exists()) {
        if (declared != null && declared > 0) {
          ctx.fatal.add('portable_table_missing:${spec.tableName}');
        }
        continue;
      }
      final String text = await file.readAsString();
      final List<Map<String, Object?>> tableRows = <Map<String, Object?>>[];
      bool broken = false;
      final List<String> lines = const LineSplitter().convert(text);
      for (int i = 0; i < lines.length; i++) {
        final String line = lines[i].trim();
        if (line.isEmpty) continue;
        final Map<String, Object?>? decoded = CanonicalJson.decode(line);
        if (decoded == null) {
          ctx.fatal.add(
            'portable_table_invalid:${spec.tableName}:line=${i + 1}',
          );
          broken = true;
          break;
        }
        try {
          verifyPortableColumns(spec, decoded);
        } on PortableTableException catch (error) {
          ctx.fatal.add(
            'portable_table_columns:${spec.tableName}:${error.detail}',
          );
          broken = true;
          break;
        }
        tableRows.add(decoded);
      }
      if (broken) continue;
      if (declared != null && declared != tableRows.length) {
        ctx.fatal.add(
          'portable_table_count_mismatch:${spec.tableName}:'
          'declared=$declared/actual=${tableRows.length}',
        );
      }
      // **必须进导入账本**：可携表是整表快照，不是「一次写进去就完事」的
      // 追加数据。恒判 added 会让第二次导入的确认卡又报五条新增（实际写 0），
      // 与审计件那个「重导还是新增 7」是同一个矛盾。
      //
      // 判重键是**整表正文的 hash**，不是逐行：表是全量还原，只要源表变了
      // 整表就该判 conflict；逐行判重会造出「一半行保留、一半行新增」的
      // 混合状态，而 restore 是 `insertOnConflictUpdate` 全表覆盖，对不上。
      final String hash = _sha256(text);
      final LedgerClassification cls =
          await ImportLedger.forPartner(dataLayer.partnerDatabase).classify(
            sourceNamespace: 'dshpartner.partner.portable',
            sourceId: spec.tableName,
            contentSha256: hash,
          );
      group.items.add(
        ImportItemVerdict(
          domain: ImportTarget.partner,
          kind: 'portable_table',
          sourceId: spec.tableName,
          title: spec.tableName,
          verdict: cls.verdict,
          contentSha256: hash,
          reason: cls.reason,
        ),
      );
      // 只把 added 表交给 apply；duplicate / conflict 不再重写一遍。
      if (cls.verdict != ImportVerdict.added) continue;
      rows[spec.tableName] = tableRows;
    }
    return (group: group, rows: rows);
  }

  Future<ImportGroupResult> _inspectSessions(
    Directory bundleDir,
    Set<String> actual,
    _InspectContext ctx,
  ) async {
    final ImportGroupResult group = ImportGroupResult(
      pathPatternId: BundlePaths.sessionEntry.id,
      path: '伙伴/sessions/',
      domain: ImportTarget.partner,
    );
    for (final String rel in actual) {
      if (!rel.startsWith('伙伴/sessions/')) continue;
      if (!rel.endsWith('.md')) continue;
      final List<String> parts = rel.split('/');
      if (parts.length != 4) continue;
      final String personaKey = parts[2];
      final String text = await File(p.join(bundleDir.path, rel))
          .readAsString();
      final Map<String, Object?> frontMatter = _parseSimpleFrontMatter(text);
      final String sessionId = '${frontMatter['sessionId'] ?? ''}';
      if (sessionId.isEmpty) {
        ctx.fatal.add('session_id_missing:$rel');
        continue;
      }
      final LedgerClassification cls =
          await ImportLedger.forPartner(dataLayer.partnerDatabase).classify(
            sourceNamespace: 'dshpartner.partner.session',
            sourceId: sessionId,
            contentSha256: _sha256(text),
          );
      group.items.add(
        ImportItemVerdict(
          domain: ImportTarget.partner,
          kind: 'session',
          sourceId: sessionId,
          title: '${frontMatter['title'] ?? ''}',
          verdict: cls.verdict,
          contentSha256: _sha256(text),
        ),
      );
      if (cls.verdict != ImportVerdict.added) continue;
      ctx.sessions.add(
        PendingSession(
          personaKey: personaKey,
          sessionId: sessionId,
          title: '${frontMatter['title'] ?? ''}',
          createdAt: '${frontMatter['createdAt'] ?? _now.toIso8601String()}',
          updatedAt: '${frontMatter['updatedAt'] ?? _now.toIso8601String()}',
          engineSessionId: frontMatter['engineSessionId'] as String?,
          archivedAt: frontMatter['archivedAt'] as String?,
          verdict: cls.verdict,
          contentSha256: _sha256(text),
        ),
      );
    }
    return group;
  }

  Future<ImportGroupResult> _inspectAudit(
    Directory bundleDir,
    Set<String> actual,
    _InspectContext ctx,
  ) async {
    final ImportGroupResult group = ImportGroupResult(
      pathPatternId: BundlePaths.auditEngineActions.id,
      path: '伙伴/audit/',
      domain: ImportTarget.partner,
    );
    for (final String rel in actual) {
      if (!rel.startsWith('伙伴/audit/')) continue;
      if (!rel.endsWith('.yaml')) continue;
      ctx.auditFiles[rel] = await File(p.join(bundleDir.path, rel))
          .readAsString();
      group.items.add(
        ImportItemVerdict(
          domain: ImportTarget.partner,
          kind: 'audit',
          sourceId: rel,
          title: p.basename(rel),
          // **A4-④**：审计件是只读参考，不写库、不判重。
          // 判 `skipped-audit-only` 而不是 `added`，三类计数都不含它——
          // 这样「检查说新增 7 / 导入写 0 / 重导还是新增 7」的矛盾消失：
          // 审计件从一开始就不进写入计数。
          verdict: ImportVerdict.added,
          auditOnly: true,
          skipReason: ImportSkipReasons.skippedAuditOnly,
          reason: ImportSkipReasons.skippedAuditOnly,
        ),
      );
    }
    return group;
  }

  // -------------------------------------------------------------------------
  // 写入辅助
  // -------------------------------------------------------------------------

  /// 登记任务/记录的账本行（逐域、逐库）。
  ///
  /// `localId` 的口径：**任务域只对「本机 id 已知」的行填真实 id**。
  /// 任务、清单、分组的主键都是自增整数，写链在创建时铸新号，导入侧拿不到
  /// （`DomainBatchExecutor` 只回 `ids`，且一次批返回的是混合域的 id 序列）。
  /// 所以：
  /// - 任务（`sourceId` 是整数串）：`localId` 暂记源 id —— 与 W7-1 一致，
  ///   后续重复导入靠 `(sourceNamespace, sourceId)` 判重，不靠 localId；
  /// - 清单/分组（`sourceId` 形如 `list-3` / `group-1`）：同样记源标识。
  ///
  /// **这是已知的债**（写链能力缺口，见报告）：契约 §10.5.1 第 5 条要求
  /// `localId` 是**本机** id。要补齐，`DomainBatchResult` 需要回传
  /// 「步骤下标 → 业务 id」的映射，而它现在只回一个扁平 `ids` 列表。
  Future<int> _recordLedger(
    ImportLedger ledger,
    ImportPlan plan,
    ImportTarget target,
  ) async {
    int written = 0;
    for (final ImportGroupResult group in plan.groups) {
      if (group.domain != target) continue;
      for (final ImportItemVerdict item in group.items) {
        if (item.verdict != ImportVerdict.added) continue;
        try {
          await ledger.record(
            ImportLedgerEntry(
              domain: ledger.domain,
              sourceNamespace: target == ImportTarget.task
                  ? 'dshpartner.task'
                  : 'dshpartner.records',
              sourceId: item.sourceId,
              localId: item.sourceId,
              contentSha256: item.contentSha256,
              importedAt: _now,
              // **任务与记录库跨人格共享**（契约 §5.1.4 的 C2，
              // `ImportItemVerdict` 因此不带人格字段）：一条任务不属于某个人格，
              // 账本行的人格留空串。清空某个人格的记忆只删伙伴域那几行，
              // 不动任务/记录账本。
              personaKey: '',
            ),
          );
          written += 1;
        } catch (_) {
          // 重复行（同 hash）由 `record` 幂等；冲突行已在上层被排除。
        }
      }
    }
    return written;
  }

  Future<int> _recordMemoryLedger(
    ImportPlan plan,
    PendingMemoryObject object,
  ) async {
    final ImportLedger ledger = ImportLedger.forPartner(
      dataLayer.partnerDatabase,
    );
    await ledger.record(
      ImportLedgerEntry(
        domain: ImportDomain.partner,
        sourceNamespace: 'dshpartner.partner',
        sourceId: object.sourceId,
        localId: object.sourceId,
        contentSha256: object.contentSha256,
        importedAt: _now,
        // 心智对象按人格落盘，这一行属于它的人：清空这个人格时连带删掉。
        personaKey: object.personaKey,
      ),
    );
    return 1;
  }

  /// 写审计摘要（不是业务写入，不进任何对账）。
  Future<int> _writeAuditDigest(ImportPlan plan) async {
    int written = 0;
    for (final String personaKey in dataLayer.personaKeys) {
      final Directory dir = Directory(
        p.join(
          dataLayer.filesDir,
          PartnerPaths.personasDir,
          personaKey,
          'journal',
        ),
      );
      if (!await dir.exists()) continue;
      final File file = File(p.join(dir.path, 'import-audit.md'));
      final StringBuffer out = StringBuffer();
      if (await file.exists()) {
        out.write(await file.readAsString());
      } else {
        out.writeln('# 导入审计（只读，不进对账、不进水位的输入）');
        out.writeln();
      }
      out
        ..writeln('## ${_now.toIso8601String()} bundle=${plan.bundleId}')
        ..writeln(
          '- 新增=${plan.added} 相同=${plan.duplicates} '
          '冲突=${plan.conflicts} 拒绝=${plan.rejected}',
        )
        ..writeln(
          '- journalSnapshotHash=${_sha256(plan.journalEventsSnapshot)} '
          '（包内 journal **不并入本地流水**，§10.5.4）',
        )
        ..writeln(
          '- memoryIndexSnapshotHash=${_sha256(plan.indexSnapshot)} '
          '（MEMORY.md 快照不替换本地索引，§10.5.4）',
        )
        ..writeln(
          '- revisions=${plan.revisionsSnapshot.length} '
          'auditFiles=${plan.auditFiles.length}',
        )
        ..writeln(
          '- engineCoverage=${plan.manifest.engineCoverage} '
          'degraded=${plan.engineDegraded.length}',
        )
        // `focus.yaml` 是**只读审计**（§10.5.3）：累计值以 `tasks.md` 为准，
        // 不双写。这里只记它的 hash 与「有没有」，不重建 focus 运行态，
        // 也不从它补任务的累计列——补了就出现两份真源。
        ..writeln('- focusAudit=${_focusAuditDigest(plan)}');
      await _appendSafely(file, out.toString());
      written += 1;
    }
    return written;
  }

  /// `focus.yaml` 的审计摘要（§10.5.3：「只读审计；累计值以 tasks.md 为准」）。
  ///
  /// 只回 `present` + sha256：**不解析 session 列表、不重建运行态**。
  /// 导入后本机不该出现「别人正在专注」这件事——那是运行态，不是历史事实。
  static String _focusAuditDigest(ImportPlan plan) {
    final String? text = plan.auditFiles[BundlePaths.auditFocus.pattern];
    if (text == null) return 'absent';
    return 'sha256=${_sha256(text)}';
  }

  /// 追加一条本地 `import` journal 事件（§10.5.4）。
  ///
  /// **只一条**：包内 journal（可能几百行）一行都不进来。
  Future<void> _appendImportJournalEvent(
    ImportPlan plan,
    String personaKey,
  ) async {
    final File journal = File(
      p.join(
        dataLayer.filesDir,
        PartnerPaths.personasDir,
        personaKey,
        'journal',
        'events.md',
      ),
    );
    if (!await journal.parent.exists()) return;
    final JournalEvent event = JournalEvent(
      at: _now,
      kind: 'import',
      objectId: plan.bundleId,
      path: 'journal/events.md',
      revision: 0,
      afterHash: _sha256(plan.journalEventsSnapshot),
      actorKind: 'import',
      note:
          'added=${plan.added} same=${plan.duplicates} '
          'conflict=${plan.conflicts} rejected=${plan.rejected}',
    );
    await _appendSafely(journal, '${event.format()}\n');
  }

  static Future<void> _appendSafely(File file, String text) async {
    await file.parent.create(recursive: true);
    await file.writeAsString(text, mode: FileMode.append, flush: true);
  }

  int _diskRevision(String personaKey, String relativePath) {
    final File file = File(
      p.join(
        dataLayer.filesDir,
        PartnerPaths.personasDir,
        personaKey,
        relativePath,
      ),
    );
    if (!file.existsSync()) return 0;
    final MemoryDocument? doc = MemoryDocument.tryParse(
      file.readAsStringSync(),
    );
    return doc?.revision ?? -1;
  }

  // -------------------------------------------------------------------------
  // 工具
  // -------------------------------------------------------------------------

  /// 本机已有的心智对象 ID（校验器上下文用）。
  Future<Set<String>> _localMemoryIds() async {
    final Set<String> out = <String>{};
    for (final String personaKey in dataLayer.personaKeys) {
      final Directory dir = Directory(
        p.join(dataLayer.filesDir, PartnerPaths.personasDir, personaKey),
      );
      if (!await dir.exists()) continue;
      await for (final FileSystemEntity entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File || !entity.path.endsWith('.md')) continue;
        if (entity.path.contains('journal')) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(
          await entity.readAsString(),
        );
        final String? id = doc?.id;
        if (id != null && id.isNotEmpty) out.add(id);
      }
    }
    return out;
  }

  static Future<Set<String>> _listFiles(Directory root) async {
    final Set<String> out = <String>{};
    if (!await root.exists()) return out;
    await for (final FileSystemEntity entity in root.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      out.add(p.relative(entity.path, from: root.path).replaceAll(r'\', '/'));
    }
    return out;
  }

  /// 读任务行 / 记录前言里的 `attachments` 值。
  ///
  /// 导出侧写的是 **JSON 字符串**（`TaskMarkdownFormat._scalar` 没有 List
  /// 分支，见 `bundle_exporter` 的注释），而 parse 回来的形态取决于来源：
  /// 导出再解析得到 List，手写包可能是一个裸串。两种都收，**解析不出就返回
  /// 空表**——一个畸形的附件字段不该让整条任务导不进来（附件是关系，
  /// 不是内容；内容坏了才该 fail-closed）。
  static List<String> _parseAttachmentIds(Object? raw) {
    Object? value = raw;
    if (value == null) return const <String>[];
    if (value is String) {
      final String text = value.trim();
      if (text.isEmpty || text == 'null') return const <String>[];
      try {
        value = jsonDecode(text);
      } catch (_) {
        return const <String>[];
      }
    }
    if (value is! List) return const <String>[];
    return <String>[
      for (final Object? item in value)
        if (item is String && item.isNotEmpty) item,
    ];
  }

  /// 任务判重 hash 的输入（契约 `09` §9.6.3：任务行附件键**不进 hash**）。
  ///
  /// ## 为什么必须剔掉 `attachments`
  ///
  /// 附件是**引用关系**，不是任务内容。把它算进 hash 的后果是确定的：老包
  /// （G22 之前导出，任务行没有 `attachments` 键）与新包（同一批任务，多一个
  /// `attachments: []`）算出两个不同的 hash，于是同一批任务重导永远判
  /// 「冲突」——用户看到的是「我什么都没改，它说内容不一样」。
  ///
  /// 剔掉之后，附件挂没挂上不影响「这条任务是不是同一条」，这正是引用
  /// 与内容的边界。**先复制再删**：`line.fields` 是 parse 的产物，直接
  /// `remove` 会污染后面构造步骤 payload 的读取。
  static String _taskHashInput(ParsedTaskLine line) {
    final Map<String, Object?> fields = <String, Object?>{...line.fields}
      ..remove('attachments');
    return jsonEncode(<String, Object?>{
      'title': line.title,
      'completed': line.completed,
      ...fields,
    });
  }

  static String _sha256(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  static String _sha256Bytes(List<int> bytes) =>
      sha256.convert(bytes).toString();

  static Map<String, Object?> _parseSimpleFrontMatter(String text) {
    final Map<String, Object?> out = <String, Object?>{};
    if (!text.startsWith('---')) return out;
    final int end = text.indexOf('\n---', 3);
    if (end < 0) return out;
    for (final String line in const LineSplitter().convert(
      text.substring(3, end),
    )) {
      final int colon = line.indexOf(':');
      if (colon <= 0) continue;
      final String key = line.substring(0, colon).trim();
      final String raw = line.substring(colon + 1).trim();
      if (raw == 'null' || raw.isEmpty) {
        out[key] = null;
      } else if (raw.startsWith('"') && raw.endsWith('"')) {
        try {
          out[key] = jsonDecode(raw);
        } on FormatException {
          out[key] = raw;
        }
      } else {
        out[key] = raw;
      }
    }
    return out;
  }

  static BundleManifest _emptyManifest() => BundleManifest(
    bundleId: '',
    exportedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    timezone: 'UTC',
    appVersion: '',
    appBuild: '',
    schemaVersions: const <String, int>{},
    domains: BundleDomainCounts(),
    idNamespace: const <String, String>{},
    softDeletePolicy: 'excluded',
    relationPolicyVersion: 'v1',
    engineCoverage: 'unavailable',
    memoryCoverage: const <MemoryCoverage>[],
  );
}

/// inspect 期间的累积状态。
class _InspectContext {
  _InspectContext({
    required this.dataLayer,
    required this.now,
    required this.fatal,
  });

  final PartnerDataLayer dataLayer;
  final DateTime now;
  final List<String> fatal;

  final List<FrozenStep> taskSteps = <FrozenStep>[];
  final List<FrozenStep> recordSteps = <FrozenStep>[];
  final List<PendingMemoryObject> memoryObjects = <PendingMemoryObject>[];

  /// 待回填的附件引用（契约 `09` §9.6.3）。任务段与记录段各自往里加。
  final List<PendingAttachmentRef> pendingAttachmentRefs =
      <PendingAttachmentRef>[];
  final List<PendingSession> sessions = <PendingSession>[];

  /// 包内文件路径 → 本机落盘路径（`inline_md` 重写用）。
  ///
  /// 在**记录段之前**填充：记录正文里的链接要按它改写，而记录段先于文件段
  /// 解析（文件段要做 sha 校验与账本判重，比记录重）。落点由
  /// `storeHotFile` 决定（`<root>/<sha><ext>`），sha 与 ext 在包里已知，
  /// 所以不需要等文件真的落盘就能算出这个映射。
  final List<LinkRewrite> fileLinkMappings = <LinkRewrite>[];
  final Map<String, String> auditFiles = <String, String>{};

  String journalSnapshot = '';
  final Map<String, String> revisionsSnapshot = <String, String>{};

  /// `MEMORY.md` 快照原文（**不替换本地索引**，只取 hash 记审计）。
  String indexSnapshotText = '';

  /// SOUL.md / self_state.md 的原文（只读审计，不落任何域）。
  final Map<String, String> snapshots = <String, String>{};

  final Map<String, String> personaAssets = <String, String>{};

  /// 校验器上下文：包内已见的对象 ID / 会话 / 任务 / 记录。
  ///
  /// **顺序问题**：心智目录在任务段与记录段**之后**解析（`inspect` 的调用顺序），
  /// 所以这里拿到的是完整的三域 ID 集合。若将来调换顺序，
  /// `sources` 指向 `task:12` 的对象会被误判 `unknownCommit`——
  /// 这也是为什么这个集合挂在 ctx 而不是各方法自己攒。
  final Set<String> knownObjectIdCandidates = <String>{};
  final Set<String> knownSessionIds = <String>{};
  final Set<String> knownTaskIds = <String>{};
  final Set<String> knownRecordIds = <String>{};
}
