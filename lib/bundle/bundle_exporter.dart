/// bundle 导出器（契约 `10` §10.1.2、§10.1.3、§10.2.1–§10.2.6；P1–P5、P14、E3/E4/E5/E12）。
///
/// ## 一次导出做四件事，顺序不可换
///
/// 1. **收集**：从三库读出行、从 `personas/` 读心智 MD、从日志目录读窗口内的
///    日志（§10.2.6）；
/// 2. **渲染**：SQLite 行 → 包内文本（`任务/tasks.md`、`记录/**`）；心智 MD
///    **原样复制**，不渲染（§10.1.3「front-matter + 正文逐字节不变」）；
/// 3. **写 staging**：全部写进同级 staging 目录（`lib/files/staging.dart`）；
/// 4. **校验后 promote**：manifest 计数与实物逐项核对，通过才 rename 到正式路径。
///
/// 第 4 步的校验是**导出侧自己的 fail-closed**：manifest 说 13 条心智、实物
/// 只有 11 条时，包不能被发布出去。§10.2.4 原文：「`memoryCoverage` 与实物
/// 计数不符即整包拒绝」。
///
/// ## 「不进包」项的处理不是过滤，是断言
///
/// §10.1.2 有 8 类对象明文**不进包**（技能本体、插件、`.env`、
/// `.credentials.yaml`、ui.json、工作区产物、`AGENTS.md`、内置 pack 二进制）。
/// 本文件的写法是：**只从白名单来源读**（三库 + `personas/` + 日志目录），
/// 而不是「读全目录再过滤」。然后额外跑一次 [ExportGuard] 对产出的每个路径
/// 做反向断言——出现任一「不进」项即导出失败（§10.1.2 末句）。
///
/// 两条都要：只读白名单防「以后有人加了个目录遍历」，反向断言防「白名单
/// 来源自己也混进了不该带的东西」。
library;

import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import '../core/logging/app_logger.dart';
import '../core/logging/log_window.dart';
import '../data/db/databases.dart';
import '../data/db/db_names.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/partner_data_layer.dart';
import '../files/staging.dart';
import '../services/export/field_definitions.dart';
import '../writechain/payload_hash.dart' show CanonicalJson;
import 'bundle_manifest.dart';
import 'record_link_rewriter.dart';
import 'bundle_paths.dart';
import 'bundle_task_format.dart';
import 'portable_tables.dart';

/// 导出选项。
class ExportOptions {
  const ExportOptions({
    this.personaKeys,
    this.includeObservationBlobs = false,
    this.includeRuntimeLogs = false,
    this.includeSoftDeleted = false,
    this.logWindow = const Duration(days: 7),
    this.engineMode = EngineCarryMode.declined,
    this.canExportSessionLog,
    this.engineSessionLog,
    this.relationPolicyVersion = 'v1',
    this.modelRouteSnapshot,
    this.appVersion = '',
    this.appBuild = '',
    this.timezone,
    this.bundleIdFactory,
    this.clock,
  });

  /// 要导出的 persona（默认取数据层的全部）。
  final Set<String>? personaKeys;

  /// 是否导出观察原始帧（§10.2.1：**默认不含，显式勾选**）。
  final bool includeObservationBlobs;

  /// 是否导出引擎原始日志（§10.2.6：**默认不含**，勾选后 manifest 必须标
  /// `containsRawEngineLogs: true`）。
  final bool includeRuntimeLogs;

  /// 是否导出软删墓碑（§10.2.4 的 `softDeletePolicy`，默认 `excluded`）。
  final bool includeSoftDeleted;

  /// 日志窗口（`auditLogs.windowStart` = now - [logWindow]）。
  final Duration logWindow;

  /// 引擎会话段的携带状态（§10.2.4 的 `engineCoverage`）。
  final EngineCarryMode engineMode;

  /// **能力闸**：这个会话的日志能不能导出（P9 的 `canExportSessionLog`）。
  ///
  /// 契约 `10` §10.2.3 原文：「`canExportSessionLog` 为真时逐会话导出 ZIP
  /// 原样入包；**未选或不可用时 `engineCoverage` 如实**」。
  ///
  /// 为什么是注入点而不是导出器自己判：能不能导出取决于引擎侧
  /// （有没有可读的会话日志目录、权限够不够），那是 `lib/engine/` 的知识。
  /// 导出器只消费结论，不自己探测——否则它会依赖引擎层，而 bundle 是
  /// 纯数据层能力。
  ///
  /// `null` = 能力不存在（当前生产就是这个状态），`engineSessions` 恒空、
  /// `engineCoverage` 恒 `declined`，且 `knownGaps` 会写明原因。
  final bool Function(String sessionId)? canExportSessionLog;

  /// **取日志字节**：给定会话 id，返回要打进 ZIP 的内容。
  ///
  /// 返回 `null` 表示这个会话没有可导出的日志（与
  /// [canExportSessionLog] 为假是两种事实：前者是「这个会话没有」，
  /// 后者是「本机没这个能力」）。
  final Future<Uint8List?> Function(String sessionId)? engineSessionLog;

  final String relationPolicyVersion;
  final String? modelRouteSnapshot;
  final String appVersion;
  final String appBuild;

  /// 设备时区名；为空表示 UTC。
  final String? timezone;

  /// 包 ID 生成器（测试注入固定值，生产用时间戳）。
  final String Function()? bundleIdFactory;

  final DateTime Function()? clock;
}

/// 引擎会话段的携带状态（§10.2.4：`carried` / `declined` / `unavailable`）。
enum EngineCarryMode {
  /// 用户选了「带引擎会话原文」，且导出成功。
  carried('carried'),

  /// 用户没选（默认）。
  declined('declined'),

  /// 能力不可用（`canExportSessionLog` 为假 / ZIP 缺失或 hash 不符）。
  unavailable('unavailable');

  const EngineCarryMode(this.wire);

  final String wire;
}

/// 一次导出的结果。
class ExportResult {
  const ExportResult({
    required this.ok,
    required this.bundleDir,
    required this.logDir,
    this.manifest,
    this.failures = const <String>[],
    this.writtenPaths = const <String>[],
    this.promote,
  });

  final bool ok;

  /// bundle 目录（正式路径）。
  final Directory bundleDir;

  /// 日志目录（与 bundle 同级，§10.2.6）。
  final Directory logDir;

  final BundleManifest? manifest;

  /// 失败原因（稳定码，不含用户正文与路径）。
  final List<String> failures;

  /// 实际写出的相对路径。
  final List<String> writtenPaths;

  final PromoteReport? promote;

  @override
  String toString() =>
      'ExportResult(ok=$ok, paths=${writtenPaths.length}, '
      'failures=${failures.length})';
}

/// 导出中止（fail-closed，不发布任何东西）。
class BundleExportException implements Exception {
  const BundleExportException(this.code, {this.detail = ''});

  /// 稳定码（`forbidden_entry` / `manifest_mismatch` / `limit_exceeded`…）。
  final String code;
  final String detail;

  @override
  String toString() => detail.isEmpty
      ? 'BundleExportException($code)'
      : 'BundleExportException($code, $detail)';
}

/// 导出器。
class BundleExporter {
  BundleExporter({
    required this.dataLayer,
    this.options = const ExportOptions(),
    this.assetReader,
  });

  final PartnerDataLayer dataLayer;
  final ExportOptions options;

  /// 读资产文件的**可选**入口（未注入时按仓库相对路径读磁盘）。
  ///
  /// `lib/bundle/` 是纯 Dart 层（`check_layering.py` 按纯 Dart 对待），不能
  /// import Flutter；而 `assets/prompts_src/...` 在设备上只存在于 Flutter 的
  /// asset bundle 里。所以「怎么读」由装配处注入（`lib/app/bundle_page.dart`
  /// 传 `rootBundle.loadString`），本层只认这一个函数签名。
  final Future<String?> Function(String assetPath)? assetReader;

  DateTime get _now => (options.clock ?? DateTime.now)();

  /// 导出到 [exportRoot] 下的 `<bundleId>/`。
  ///
  /// 返回的 [ExportResult.bundleDir] 是**正式路径**（promote 之后）。
  Future<ExportResult> exportTo(Directory exportRoot) async {
    final DateTime now = _now;
    final String bundleId =
        options.bundleIdFactory?.call() ??
        'bundle-${now.toUtc().toIso8601String().replaceAll(RegExp(r'[:.]'), '-')}';
    final Directory bundleDir = Directory(p.join(exportRoot.path, bundleId));
    final Directory logDir = Directory(p.join(exportRoot.path, '日志'));

    AppLogger.instance.i(
      'bundle 导出开始 source=${PartnerPaths.allDbFileNames.length}db',
      tag: LogTag.db,
    );

    final StagingArea staging = await StagingArea.createFor(bundleDir);
    // 日志目录与 bundle 同级（§10.2.6），**同一次导出动作产出**。
    final StagingArea logStaging = await StagingArea.createFor(logDir);
    try {
      final _Collected collected = await _collect();
      // **日志先产出、manifest 后建**（P8 缺陷 5）。
      //
      // 旧顺序是「promote 之后才写日志」，而 manifest 在 promote 之前就固化了
      // `auditLogs` —— 于是包里 `auditLogs` 恒为 null，读者无法从 manifest
      // 确认日志是否随包（§10.2.6「manifest 的 auditLogs 交叉引用」）。
      // 日志的产出只依赖 `collected` 与 `now`，与 bundle 的写入无先后耦合，
      // 因此把它提前是唯一自洽的顺序：**manifest 声明的每一项都必须已经存在**。
      await _writeLogs(logStaging, collected, now);
      final BundleManifest manifest = await _render(
        staging,
        collected: collected,
        bundleId: bundleId,
        now: now,
      );
      // 校验：manifest 声明的计数 vs staging 里的实物（§10.2.4 末句）。
      _verifyCounts(manifest, staging);
      // 校验：36 条路径模式逐条都有实物（§10.2.1；P1）。
      _verifyPathCoverage(staging.written.keys);
      // 反向断言：「不进包」项零命中（§10.1.2；E4/E5/E12）。
      ExportGuard.assertNoForbiddenEntries(staging.written.keys);

      final PromoteReport report = await staging.promoteTo(bundleDir);
      if (!report.ok) {
        throw BundleExportException(
          'promote_failed',
          detail: report.failed.join(','),
        );
      }

      // 日志目录单独 promote（同一条 staging 纪律）。
      //
      // **放在 bundle promote 之后**：bundle 没发布出去时日志也不该发布——
      // 一份「有日志、没包」的目录会让读者以为导出成功过。
      await logStaging.promoteTo(logDir);

      AppLogger.instance.i(
        'bundle 导出完成 paths=${staging.written.length} '
        'memory=${collected.memoryCoverage.length} '
        'auditLogs=${manifest.auditLogs?.files.length ?? 0}',
        tag: LogTag.db,
      );
      // **必须 flush 再返回**（P8-R2 报告 §3-②）：`AppLogger` 有 1 秒/批量
      // 缓冲，导出到「刚写完日志」这个窗口时，`app-<date>.log` 在包里会是
      // 0 字节——读者拿到包只看到空日志，那正是 P8 判据要防的「声明与实物不符」。
      await AppLogger.instance.flush();
      return ExportResult(
        ok: true,
        bundleDir: bundleDir,
        logDir: logDir,
        manifest: _lastManifest,
        writtenPaths: staging.written.keys.toList(growable: false)..sort(),
        promote: report,
      );
    } finally {
      await logStaging.discard();
      await staging.discard();
    }
  }

  BundleManifest? _lastManifest;

  // -------------------------------------------------------------------------
  // 1. 收集
  // -------------------------------------------------------------------------

  Future<_Collected> _collect() async {
    final _Collected out = _Collected();

    // ---- 任务域 ----
    final TaskDatabase taskDb = dataLayer.taskDatabase;
    out.taskLists = await taskDb.select(taskDb.taskLists).get();
    out.taskGroups = await taskDb.select(taskDb.taskListGroups).get();
    final List<TaskRow> allTasks = await taskDb.select(taskDb.tasks).get();
    out.tasks = options.includeSoftDeleted
        ? allTasks
        : allTasks
              .where((TaskRow t) => t.deletedAt == null)
              .toList(growable: false);
    // 提醒覆盖：只导「当前任务仍在」的那些行。
    //
    // 孤儿覆盖行导出后在目标设备会成为脏数据（引用了不存在的 taskId），
    // 而 §10.2.3 要求「还原规则」，一条指向虚空的行不是规则。
    final Set<int> liveTaskIds = out.tasks.map((TaskRow t) => t.id).toSet();
    final List<TaskReminderOverrideRow> overrides = await taskDb
        .select(taskDb.taskReminderOverrides)
        .get();
    out.reminderOverrides = overrides
        .where((TaskReminderOverrideRow r) => liveTaskIds.contains(r.taskId))
        .toList(growable: false);

    // ---- 记录域 ----
    final RecordsDatabase recDb = dataLayer.recordsDatabase;
    out.recordTypes = await recDb.select(recDb.recordTypesV2).get();
    final List<RecordV2Row> allRecords = await recDb
        .select(recDb.recordsV2)
        .get();
    out.records = options.includeSoftDeleted
        ? allRecords
        : allRecords
              .where((RecordV2Row r) => r.deletedAt == null)
              .toList(growable: false);
    final Set<String> liveRecordIds = out.records
        .map((RecordV2Row r) => r.id)
        .toSet();
    final List<FileLibraryEntryV2Row> files = await recDb
        .select(recDb.fileLibraryEntriesV2)
        .get();
    out.files = options.includeSoftDeleted
        ? files
        : files
              .where((FileLibraryEntryV2Row f) => f.deletedAt == null)
              .toList(growable: false);
    final List<AttachmentRow> attachments = await recDb
        .select(recDb.attachments)
        .get();
    out.attachments = attachments;
    final List<AttachmentRefRow> refs = await recDb
        .select(recDb.attachmentRefs)
        .get();
    // 引用行的锚有两种形态（契约 `09` §9.6.3）：记录侧直接用记录 id，
    // 任务侧是 `task:<本机任务 id>`。**只放行活着的锚**——锚指向已删的
    // 任务或记录时，导出的引用在目标设备上是孤儿（挂不到任何东西）。
    out.attachmentRefs = refs
        .where(
          (AttachmentRefRow r) =>
              liveRecordIds.contains(r.recordId) ||
              (r.recordId.startsWith('task:') &&
                  liveTaskIds.contains(
                    int.tryParse(r.recordId.substring('task:'.length)),
                  )),
        )
        .toList(growable: false);

    // ---- 伙伴域审计 ----
    final PartnerDatabase partnerDb = dataLayer.partnerDatabase;
    out.sessions = await partnerDb.select(partnerDb.partnerSessions).get();
    out.plans = await partnerDb.select(partnerDb.plans).get();
    out.outreach = await partnerDb.select(partnerDb.outreach).get();
    out.engineActions = await partnerDb.select(partnerDb.engineActionsV2).get();
    out.skillInstallations = await partnerDb
        .select(partnerDb.skillInstallations)
        .get();
    out.focusSessions = await partnerDb.select(partnerDb.focusSessions).get();

    // ---- 伙伴域可携表（五张，同一事务）----
    //
    // 五张表必须在**同一个事务快照**里读完：分散读会让「会话历史」与
    // 「人际关系」落在两个时刻，包里出现互相矛盾的引用（历史行指向一份
    // 尚未收集的关系）。事务在这里不是并发防御，是一致性要求。
    out.portableTables = await partnerDb.transaction(() async {
      final Map<String, List<Map<String, Object?>>> tables =
          <String, List<Map<String, Object?>>>{};
      for (final PortableTableSpec spec in kPortableTables) {
        tables[spec.tableName] = await spec.collect(partnerDb);
      }
      return tables;
    });

    // ---- 用户共享区每日画像（W3-2 第 2 条）----
    //
    // 生产侧 `hasSharedUserRoot` 恒真（`bootstrapPartnerDataLayer` 必建
    // `user/portrait/`），画像的真实落点是 `user/portrait/<日期>.md`，
    // 不在 `personas/<key>/`。只读 persona 根会导出一份**空画像包**。
    final MemoryStore memoryStore = dataLayer.memoryStore;
    if (memoryStore.hasSharedUserRoot) {
      final List<String> portraits = await memoryStore.listSharedPortraits();
      portraits.sort();
      final String prefix = '${MemoryArea.portrait.segment}/';
      for (final String relative in portraits) {
        final String? text = await memoryStore.readSharedPortraitRaw(relative);
        if (text == null) continue;
        // 包内落点是 `用户/portrait/<日期>.md`（见 BundlePaths.userPortrait）。
        final String name = relative.startsWith(prefix)
            ? relative.substring(prefix.length)
            : p.basename(relative);
        out.userPortraits[name] = text;
      }
    }

    // ---- 伙伴域心智（MD 文件，原样复制）----
    final Set<String> keys = options.personaKeys ?? dataLayer.personaKeys;
    for (final String key in keys.toList(growable: false)..sort()) {
      out.memory[key] = await _collectMemory(key);
    }

    // ---- 伙伴域 MD 快照（persona.md / binding.yaml）----
    for (final String key in keys.toList(growable: false)..sort()) {
      final PersonaAssets assets = await _collectPersonaAssets(key);
      out.personaAssets[key] = assets;
      // **读不到资产不许静默为空**：缺 `persona.md` 快照要进 manifest 的
      // `knownGaps`，否则外部审计看到空快照只会读成「本来就没有人格」。
      if (assets.personaMarkdown.isEmpty &&
          !out.assetGaps.any(
            (PortableGap gap) => gap.table == kPersonaPromptAssetGapTable,
          )) {
        out.assetGaps.add(
          PortableGap(
            table: kPersonaPromptAssetGapTable,
            reason: PortableGapReason.derived,
            impact:
                '人格提示词资产读不到（persona=$key），包内缺 persona.md 快照；'
                '导入不替换本地资产，目标设备按自身版本重建。',
          ),
        );
      }
    }

    return out;
  }

  /// 读一个 persona 的心智目录（13 条模式里的 13 条）。
  Future<MemoryTree> _collectMemory(String personaKey) async {
    final Directory root = Directory(
      p.join(dataLayer.filesDir, PartnerPaths.personasDir, personaKey),
    );
    final MemoryTree tree = MemoryTree(personaKey: personaKey);
    if (!await root.exists()) return tree;
    for (final MemoryArea area in MemoryArea.values) {
      if (area.isFile) {
        final File file = File(p.join(root.path, area.segment));
        if (await file.exists()) {
          tree.files[area.segment] = await _readUtf8(file);
        }
        continue;
      }
      if (area == MemoryArea.journal) {
        final File events = File(p.join(root.path, 'journal', 'events.md'));
        if (await events.exists()) {
          tree.journalEvents = await _readUtf8(events);
        }
        final Directory revisions = Directory(
          p.join(root.path, 'journal', 'revisions'),
        );
        if (await revisions.exists()) {
          await for (final FileSystemEntity entity in revisions.list(
            recursive: true,
            followLinks: false,
          )) {
            if (entity is! File) continue;
            final String rel = p.relative(entity.path, from: revisions.path);
            tree.revisions[rel.replaceAll(r'\', '/')] = await _readUtf8(entity);
          }
        }
        continue;
      }
      final Directory dir = Directory(p.join(root.path, area.segment));
      if (!await dir.exists()) continue;
      final Map<String, String> byName = <String, String>{};
      await for (final FileSystemEntity entity in dir.list(
        followLinks: false,
      )) {
        // 符号链接一律跳过（§10.2.5：「导出拒绝符号链接」）。
        if (entity is! File) continue;
        final String name = p.basename(entity.path);
        if (!name.endsWith('.md')) continue;
        if (name.contains('.tmp')) continue;
        byName[name] = await _readUtf8(entity);
      }
      tree.directories[area.segment] = byName;
    }
    return tree;
  }

  /// 读 persona.md / binding.yaml 快照。
  ///
  /// `persona.md` 的内容来自**人格提示词资产**（`assets/prompts_src/partner/
  /// persona/` 下 `\<key>.yaml` 的 `content` 段）——bundle 里它是「人格提示词
  /// 正文快照」（`分章稿` §5.3.2），不是从内存态取的。
  ///
  /// **它只读审计**（§10.5.5）：导出带它是为了让外部审计看到「当时的人格是
  /// 什么样」，导入时**不替换**本地资产。
  Future<PersonaAssets> _collectPersonaAssets(String personaKey) async {
    final PersonaAssets assets = PersonaAssets(personaKey: personaKey);
    // 资产键**一律用正斜杠**：`rootBundle` 的键是包内路径，Windows 的
    // `p.join` 会给出反斜杠，两种读法不能共用同一个串。
    final String assetPath =
        'assets/prompts_src/partner/persona/$personaKey.yaml';
    final String? markdown = await _readAssetText(assetPath);
    if (markdown != null) {
      assets.personaMarkdown = markdown;
      assets.personaHash = sha256.convert(utf8.encode(markdown)).toString();
    }
    final File binding = File(
      p.join(
        dataLayer.filesDir,
        PartnerPaths.personasDir,
        personaKey,
        'binding.yaml',
      ),
    );
    if (await binding.exists()) {
      assets.bindingYaml = await binding.readAsString();
    }
    return assets;
  }

  /// 读一个资产文件的正文（[assetReader] 优先，未注入时走仓库相对路径）。
  ///
  /// **读不到返回 null、由调用方记缺口**：返回空串会把「资产读不到」与
  /// 「资产内容本来就是空的」压成同一种事实，manifest 就再也分不清了。
  Future<String?> _readAssetText(String assetPath) async {
    final reader = assetReader;
    if (reader != null) {
      try {
        return await reader(assetPath);
      } catch (_) {
        return null;
      }
    }
    final File file = File(assetPath);
    if (!await file.exists()) return null;
    return _readUtf8(file);
  }

  static Future<String> _readUtf8(File file) async {
    final List<int> bytes = await file.readAsBytes();
    // **UTF-8 无 BOM**（§10.2.5）：包里不留 BOM，否则 contentSha256 往返会差三字节。
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return utf8.decode(bytes.sublist(3));
    }
    return utf8.decode(bytes);
  }

  // -------------------------------------------------------------------------
  // 2. 渲染 + 3. 写 staging
  // -------------------------------------------------------------------------

  Future<BundleManifest> _render(
    StagingArea staging, {
    required _Collected collected,
    required String bundleId,
    required DateTime now,
  }) async {
    final List<String> paths = <String>[];

    // ---- 任务 ----
    final String tasksMd = _renderTasks(collected);
    await staging.writeText(BundlePaths.tasks.pattern, tasksMd);
    paths.add(BundlePaths.tasks.pattern);

    await staging.writeText(
      BundlePaths.reminders.pattern,
      TaskReminderFormat.render(
        collected.reminderOverrides.map(
          (TaskReminderOverrideRow row) => (
            taskId: row.taskId,
            mode: row.mode,
            leadMinutes: row.leadMinutes,
            fixedTime: row.fixedTime,
            updatedAt: row.updatedAt,
          ),
        ),
      ),
    );
    paths.add(BundlePaths.reminders.pattern);

    // ---- 记录 ----
    await staging.writeText(
      BundlePaths.recordTypes.pattern,
      _renderRecordTypes(collected),
    );
    paths.add(BundlePaths.recordTypes.pattern);

    for (final RecordV2Row record in collected.records) {
      final String rel = _recordPath(record);
      await staging.writeText(rel, _renderRecord(record, collected));
      paths.add(rel);
    }

    // ---- 文件 / 附件索引 ----
    final ({String yaml, List<String> paths}) fileIndex = await _writeFileIndex(
      staging,
      collected,
      now,
    );
    await staging.writeText(BundlePaths.fileIndex.pattern, fileIndex.yaml);
    paths.add(BundlePaths.fileIndex.pattern);
    paths.addAll(fileIndex.paths);

    // ---- 伙伴：人格快照 ----
    for (final PersonaAssets assets in collected.personaAssets.values) {
      final String base = '伙伴/personas/${assets.personaKey}';
      if (assets.personaMarkdown.isNotEmpty) {
        await staging.writeText('$base/persona.md', assets.personaMarkdown);
        paths.add('$base/persona.md');
      }
      if (assets.bindingYaml.isNotEmpty) {
        await staging.writeText('$base/binding.yaml', assets.bindingYaml);
        paths.add('$base/binding.yaml');
      }
    }

    // ---- 伙伴：心智目录（13 条模式，原样复制）----
    //
    // 两处**只在导出副本上**的加工（本地文件一个字节都不改）：
    // 1. 无 journal 事件的对象补 `provenance: unrecorded`（P8 缺陷 11）；
    // 2. 扫 `sources` 里的 `file:`，包外的收进 `manifest.uncarriedSources`
    //    （P8 缺陷 10）。
    final List<String> unrecordedIds = <String>[];
    final List<_UncarriedSource> uncarried = <_UncarriedSource>[];
    for (final MemoryTree tree in collected.memory.values) {
      final String base = '伙伴/personas/${tree.personaKey}/memory';
      for (final MapEntry<String, String> e in tree.files.entries) {
        await staging.writeText('$base/${e.key}', e.value);
        paths.add('$base/${e.key}');
      }
      final Set<String> covered = _journalCoveredIds(tree.journalEvents);
      for (final MapEntry<String, Map<String, String>> dir
          in tree.directories.entries) {
        for (final MapEntry<String, String> e in dir.value.entries) {
          final String objectId = e.key.endsWith('.md')
              ? e.key.substring(0, e.key.length - 3)
              : e.key;
          final String rel = '$base/${dir.key}/${e.key}';
          // **原样复制**：§10.1.3 的「front-matter + 正文逐字节不变」是
          // P15 的硬判据，往对象文件里注字段就把它破了。无 journal 覆盖的
          // 对象改登记在 manifest 的 `knownGaps`（S12 认可的说明位）。
          await staging.writeText(rel, e.value);
          paths.add(rel);
          if (!covered.contains(objectId)) {
            unrecordedIds.add(objectId);
          }
          uncarried.addAll(_uncarriedOf(e.value, objectId));
        }
      }
      if (tree.journalEvents != null) {
        await staging.writeText('$base/journal/events.md', tree.journalEvents!);
        paths.add('$base/journal/events.md');
      }
      for (final MapEntry<String, String> e in tree.revisions.entries) {
        await staging.writeText('$base/journal/revisions/${e.key}', e.value);
        paths.add('$base/journal/revisions/${e.key}');
      }
    }
    // 包外 `file:` 的来源：`paths` 只有到这里才是完整的（含审计八件与记录），
    // 早一步判断会把「稍后才写出的记录」误判成包内。
    collected.unrecordedObjectIds = unrecordedIds;

    // ---- 伙伴：会话长期条目 ----
    for (final PartnerSessionRow session in collected.sessions) {
      final String rel =
          '伙伴/sessions/${session.personaKey}/${_safeId(session.id)}.md';
      await staging.writeText(rel, _renderSession(session));
      paths.add(rel);
    }

    // ---- 用户共享区：每日画像 ----
    //
    // 画像是**全体伙伴共用**的一份（`user/portrait/<日期>.md`），不是
    // `personas/<key>/` 下的副本。不带它就是「换机后伙伴对这个人的理解归零」。
    for (final MapEntry<String, String> e in collected.userPortraits.entries) {
      final String rel = '用户/${MemoryArea.portrait.segment}/${e.key}';
      await staging.writeText(rel, e.value);
      paths.add(rel);
    }

    // ---- 伙伴：五张可携表（JSONL，一行一条 CanonicalJson）----
    //
    // **空表也写空文件**：路径存在与否本身就是「这张表进没进包」的凭据，
    // 「没有文件」与「表里没有行」是两件事（§10.2.1 的路径清单语义）。
    for (final PortableTableSpec spec in kPortableTables) {
      final List<Map<String, Object?>> rows =
          collected.portableTables[spec.tableName] ??
          const <Map<String, Object?>>[];
      final String rel = '伙伴/portable/${spec.tableName}.jsonl';
      await staging.writeText(rel, _renderPortableJsonl(rows));
      paths.add(rel);
    }

    // ---- 伙伴：审计八件 ----
    await _writeAudit(staging, collected, paths);

    // 到这里 `paths` 才完整：此刻才能判「这条 `file:` 到底在不在包里」。
    final Set<String> inBundle = paths.toSet();
    collected.uncarriedSources = <_UncarriedSource>[
      for (final _UncarriedSource s in uncarried)
        if (!inBundle.contains(s.path)) s,
    ];

    // ---- manifest（最后写：它要引用已写出的 pathManifest）----
    //
    // **`manifest.yaml` 自己也要进 `paths`**（P8 缺陷 4）。它是包内的一个实物，
    // 而 `paths` 是读者判断「我看到的 N 个文件就是全部」的唯一凭据
    // （§10.2.1「目录清单也只写在 manifest 一处」）。写在 `_buildManifest`
    // **之前**加进列表，否则声明里永远差自己这一条——清单少一条，读者就
    // 永远无法确认完整性（门禁 S8）。
    // ---- 引擎会话（P9，可选段）----
    //
    // 契约 `10` §10.2.3：「`canExportSessionLog` 为真时逐会话导出 ZIP
    // 原样入包；未选或不可用时 `engineCoverage` 如实」。
    //
    // 三态语义（不能合并）：
    // - 用户没选 → `declined`，包内无 `引擎/sessions/`；
    // - 选了但能力不存在 → `unavailable`（**与 declined 是两种事实**）；
    // - 选了且有能力 → `carried`，逐会话 ZIP + sha256。
    final _EngineCarry engineCarry = await _writeEngineSessions(
      staging,
      collected,
      paths,
    );

    paths.add(BundlePaths.manifest.pattern);
    final BundleManifest manifest = _buildManifest(
      collected: collected,
      bundleId: bundleId,
      now: now,
      paths: paths,
      engineCarry: engineCarry,
    );
    _lastManifest = manifest;
    await staging.writeText(BundlePaths.manifest.pattern, manifest.toYaml());

    return manifest;
  }

  /// 从 `journal/events.md` 里取出「有事件的对象 id」集合。
  ///
  /// 判定口径与 `check_bundle_selfdescription.py` 的 S12 逐字一致：任意一行里
  /// `id=<非空白>` 的第一个命中即算覆盖。**只认事件的 `id=`**，不认
  /// `path=`（一个对象改了名但没写事件，靠 path 判断会把「漏记」洗成「有记」）。
  static Set<String> _journalCoveredIds(String? events) {
    if (events == null || events.isEmpty) return const <String>{};
    final Set<String> out = <String>{};
    for (final String line in const LineSplitter().convert(events)) {
      final RegExpMatch? m = RegExp(r'\bid=(\S+)').firstMatch(line);
      if (m != null) out.add(m.group(1)!);
    }
    return out;
  }

  /// 给**导出副本**补 `provenance: unrecorded` 的**登记位**（P8 缺陷 11）。
  ///
  /// ## 为什么登记在 manifest 而不是写进对象文件
  ///
  /// 缺陷清单的最小改法原文是「导出时给无事件对象补 `provenance: unrecorded`」，
  /// 但契约 `10` §10.1.3 对心智文件的要求是「**原样复制（front-matter + 正文
  /// 逐字节不变）**，不渲染、不合并、不筛选字段」，P15 的判据逐字节比对
  /// 「包内对象 == 本地对象」。往对象里注字段会**同时**破坏这两条。
  ///
  /// 两条要求在这里冲突，本波的处理是：
  /// 1. 对象文件保持逐字节不变（§10.1.3 / P15 是契约级判据）；
  /// 2. 无事件对象逐个登记进 `manifest.knownGaps`，**用词就是
  ///    `provenance: unrecorded`**——它正是 S12 两个合法说明位之一，
  ///    外部读者据此区分「从未写过」与「导出漏了」。
  ///
  /// **待裁定**：若产品要的是「对象文件里逐对象带 provenance 字段」，
  /// 那必须先改 `10` §10.1.3 的「逐字节不变」与 P15 的判据，
  /// 否则两个判据不可能同时为真。见施工报告「待裁定」段。
  static String _provenanceNote(List<String> unrecordedIds) =>
      'provenance: unrecorded —— 以下心智对象在 journal/events.md 里没有任何'
      '事件，导出侧如实标注（读者据此区分「从未写过」与「导出漏了」）：'
      '${unrecordedIds.join('、')}';

  /// 从一个心智对象的 front-matter 里取出**包外** `sources` 里的 `file:` 项。
  ///
  /// 契约 `10` §10.1.2 允许 `sources` 引用包外文件（源文件不强制随包），
  /// 但 §10.2.4 要求「包内对象能被外部审计定位」——所以未携带的那些必须
  /// 在 manifest 里**登记为已知缺口**，否则读者会把「没带」读成「不存在」。
  static List<_UncarriedSource> _uncarriedOf(String content, String objectId) {
    if (!content.startsWith('---')) return const <_UncarriedSource>[];
    final int end = content.indexOf('\n---', 3);
    if (end < 0) return const <_UncarriedSource>[];
    final List<_UncarriedSource> out = <_UncarriedSource>[];
    for (final String line in const LineSplitter().convert(
      content.substring(3, end),
    )) {
      final RegExpMatch? m = RegExp(r'^\s*-\s*"?file:([^"\s]+)"?\s*$')
          .firstMatch(line);
      if (m == null) continue;
      out.add(_UncarriedSource(objectId: objectId, path: m.group(1)!));
    }
    return out;
  }

  String _renderTasks(_Collected collected) {
    final Map<int, List<TaskRow>> childrenOf = <int, List<TaskRow>>{};
    final List<TaskRow> roots = <TaskRow>[];
    final Set<int> ids = collected.tasks.map((TaskRow t) => t.id).toSet();
    for (final TaskRow task in collected.tasks) {
      final int? parent = task.parentTaskId;
      // 父任务不在本次导出范围（被软删）时，该任务升为根：留着一个指向
      // 不存在父的行，导入后会成为孤儿节点。
      if (parent == null || !ids.contains(parent)) {
        roots.add(task);
      } else {
        childrenOf.putIfAbsent(parent, () => <TaskRow>[]).add(task);
      }
    }
    int byOrder(TaskRow a, TaskRow b) {
      final int bySibling = a.siblingOrder.compareTo(b.siblingOrder);
      if (bySibling != 0) return bySibling;
      final int bySort = a.sortOrder.compareTo(b.sortOrder);
      if (bySort != 0) return bySort;
      return a.id.compareTo(b.id);
    }

    roots.sort(byOrder);
    for (final List<TaskRow> list in childrenOf.values) {
      list.sort(byOrder);
    }

    final StringBuffer out = StringBuffer(
      TaskTreeIndex.renderPreamble(
        lists: collected.taskLists.map(
          (TaskListRow row) => (
            id: row.id,
            name: row.name,
            sortOrder: row.sortOrder,
            color: row.color,
          ),
        ),
        groups: collected.taskGroups.map(
          (TaskListGroupRow row) => (
            id: row.id,
            name: row.name,
            sortOrder: row.sortOrder,
            listId: row.listId,
          ),
        ),
      ),
    );

    void emit(TaskRow task, int depth) {
      out.write(
        TaskMarkdownFormat.renderTaskLine(
          depth: depth,
          completed: task.status == 'completed',
          title: task.title,
          fields: <String, Object?>{
            'id': task.id,
            'status': task.status,
            'priority': task.priority,
            'source': task.source,
            'createdAt': task.createdAt.toUtc().toIso8601String(),
            'updatedAt': task.updatedAt.toUtc().toIso8601String(),
            'completedAt': task.completedAt?.toUtc().toIso8601String(),
            'plannedStart': task.plannedStart?.toUtc().toIso8601String(),
            'plannedEnd': task.plannedEnd?.toUtc().toIso8601String(),
            'listId': task.listId,
            'listGroupId': task.listGroupId,
            'parentTaskId': task.parentTaskId,
            'siblingOrder': task.siblingOrder,
            'sortOrder': task.sortOrder,
            'checklist': task.checklist,
            'recurrence': task.recurrence,
            'focusSeconds': task.focusSeconds,
            'focusSessions': task.focusSessions,
            'lastFocusSessionId': task.lastFocusSessionId,
            'version': task.version,
            'content': task.content,
            // 附件引用（契约 `09` §9.6.3）：任务行的 `attachments` 是
            // **JSON 字符串**，不是 List。`TaskMarkdownFormat._scalar` 没有
            // List 分支，直接给 List 会被 `toString()` 成 `[a, b]`（逗号后
            // 带空格、元素不带引号），导入侧 `jsonDecode` 必失败——包里的
            // 附件就静默丢了。没有附件写 `[]`，不写 null（null 与「空」在
            // 导入侧是两件事，前者会被当成「这个包不携带附件信息」）。
            'attachments': jsonEncode(
              <String>[
                for (final AttachmentRefRow ref in collected.attachmentRefs)
                  if (ref.recordId == 'task:${task.id}') ref.attachmentId,
              ]..sort(),
            ),
          },
        ),
      );
      for (final TaskRow child in childrenOf[task.id] ?? const <TaskRow>[]) {
        emit(child, depth + 1);
      }
    }

    for (final TaskRow root in roots) {
      emit(root, 0);
    }
    return out.toString();
  }

  String _renderRecordTypes(_Collected collected) {
    final StringBuffer out = StringBuffer()
      ..writeln('# 记录类型注册表（§10.2.3：不自动注册）')
      ..writeln('types:');
    for (final RecordTypeV2Row type
        in (collected.recordTypes.toList()..sort(
          (RecordTypeV2Row a, RecordTypeV2Row b) =>
              a.typeKey.compareTo(b.typeKey),
        ))) {
      out
        ..writeln('  - typeKey: ${type.typeKey}')
        ..writeln('    label: ${jsonEncode(type.label)}')
        ..writeln('    icon: ${jsonEncode(type.icon)}')
        ..writeln('    color: ${jsonEncode(type.color)}')
        ..writeln('    isActive: ${type.isActive}')
        ..writeln('    sortOrder: ${type.sortOrder}')
        ..writeln('    schemaJson: ${jsonEncode(type.schemaJson)}');
      if (type.extractionContractRef != null) {
        out.writeln(
          '    extractionContractRef: ${jsonEncode(type.extractionContractRef)}',
        );
      }
      out
        ..writeln('    createdAt: ${type.createdAt.toUtc().toIso8601String()}')
        ..writeln('    updatedAt: ${type.updatedAt.toUtc().toIso8601String()}');
    }
    return out.toString();
  }

  /// 记录的包内相对路径（§10.2.1 的两种落点：归档 `<folderPath 逐段成目录>`
  /// 与 `未归档/`）。
  String _recordPath(RecordV2Row record) {
    final String typeKey = SafeName.sanitizeTitle(record.typeKey);
    final List<String> folder =
        SafeName.normalizeFolderPath(record.folderPath) ?? const <String>[];
    final String name = SafeName.recordFileName(record.id, record.title);
    if (folder.isEmpty) {
      return '记录/$typeKey/未归档/$name';
    }
    final List<String> safe = <String>[
      for (final String segment in folder) SafeName.sanitizeTitle(segment),
    ];
    return '记录/$typeKey/${safe.join('/')}/$name';
  }

  /// 导出引擎会话段（P9）。
  ///
  /// ## 三态语义（不能合并）
  ///
  /// | 情形 | `engineCoverage` | 包内 |
  /// |---|---|---|
  /// | 用户没选 | `declined` | 无 `引擎/sessions/` |
  /// | 选了但能力不存在 | `unavailable` | 无 |
  /// | 选了且有能力 | `carried` | 逐会话 ZIP + sha256 |
  ///
  /// **`declined` 与 `unavailable` 必须分开**：前者是用户决定，后者是产品
  /// 缺口。合并成一个值会让审计读不出「这个包为什么没有引擎原文」。
  Future<_EngineCarry> _writeEngineSessions(
    StagingArea staging,
    _Collected collected,
    List<String> paths,
  ) async {
    if (options.engineMode == EngineCarryMode.declined) {
      return const _EngineCarry(
        coverage: EngineCarryMode.declined,
        entries: <EngineSessionEntry>[],
      );
    }
    final bool Function(String)? can = options.canExportSessionLog;
    final Future<Uint8List?> Function(String)? reader =
        options.engineSessionLog;
    if (can == null || reader == null) {
      // 选了但本机没这个能力：如实标 unavailable，不假装 carried。
      return const _EngineCarry(
        coverage: EngineCarryMode.unavailable,
        entries: <EngineSessionEntry>[],
        degraded: <String>['canExportSessionLog-not-implemented'],
      );
    }

    final List<EngineSessionEntry> entries = <EngineSessionEntry>[];
    final List<String> degraded = <String>[];
    for (final PartnerSessionRow session in collected.sessions) {
      final String id = session.id;
      if (!can(id)) {
        degraded.add('session_log_not_exportable:$id');
        continue;
      }
      Uint8List? bytes;
      try {
        bytes = await reader(id);
      } catch (error) {
        // 只记类型：日志正文与路径都不进包。
        degraded.add('session_log_read_failed:$id:${error.runtimeType}');
        continue;
      }
      if (bytes == null) {
        degraded.add('session_log_empty:$id');
        continue;
      }

      // **ZIP 原样入包**（契约原文），不是把字节塞进 manifest。
      final Archive archive = Archive()
        ..addFile(ArchiveFile('session-$id.log', bytes.length, bytes));
      final List<int> zipped = ZipEncoder().encode(archive);
      final String rel = '引擎/sessions/$id.zip';
      await staging.writeBytes(rel, Uint8List.fromList(zipped));
      paths.add(rel);

      entries.add(
        EngineSessionEntry(
          sessionId: id,
          partnerSessionId: id,
          containsSubtree: false,
          zipSha256: _sha256Bytes(Uint8List.fromList(zipped)),
        ),
      );
    }

    return _EngineCarry(
      coverage: entries.isEmpty
          ? EngineCarryMode.unavailable
          : EngineCarryMode.carried,
      entries: entries,
      degraded: degraded,
    );
  }

  /// 字节的 sha256（与字符串版分开：ZIP 是二进制，不能先解码）。
  static String _sha256Bytes(Uint8List bytes) =>
      sha256.convert(bytes).toString();

  /// 记录正文里「本机文件路径 → 包内路径」的映射表。
  ///
  /// 只覆盖**确实进了包**的文件（`present: true`）：原件读不到的那些在包里
  /// 没有对应物，把链接改过去只会变成另一种死链——保持原样，让接收方看到
  /// 一个指向「原设备路径」的链接，至少语义上还是「这条记录当时引用了它」。
  List<LinkRewrite> _recordLinkMappings(_Collected collected) {
    final List<LinkRewrite> out = <LinkRewrite>[];
    for (final FileLibraryEntryV2Row file in collected.files) {
      final String uri = file.originalFileUri.trim();
      if (uri.isEmpty) continue;
      final String ext = _extensionOf(file.originalFileName);
      final String safeName = SafeName.sanitizeTitle(file.title);
      final String bundleRel = '文件/files/${file.id}-$safeName$ext';
      // `originalFileUri` 是落盘绝对路径；正文里的链接可能写绝对路径，
      // 也可能只写文件名。两种都登记（精确匹配，不做模糊）。
      out.add(LinkRewrite(from: uri, to: bundleRel));
      final String base = uri.split('/').last;
      if (base.isNotEmpty && base != uri) {
        out.add(LinkRewrite(from: base, to: bundleRel));
      }
    }
    return out;
  }

  String _renderRecord(RecordV2Row record, _Collected collected) {
    // 正文先重写链接，再算 hash、再写出——三处用**同一个字符串**。
    final String renderedContent = RecordLinkRewriter.rewrite(
      record.content,
      _recordLinkMappings(collected),
    ).text;
    final List<String> attachmentIds = <String>[
      for (final AttachmentRefRow ref in collected.attachmentRefs)
        if (ref.recordId == record.id) ref.attachmentId,
    ]..sort();
    return RecordFrontMatter.render(
      <String, Object?>{
        'id': record.id,
        'typeKey': record.typeKey,
        'kind': record.kind,
        'format': record.format,
        'title': record.title,
        'folderPath': record.folderPath,
        'occurredAt': record.occurredAt?.toUtc().toIso8601String(),
        'source': record.source,
        'version': record.version,
        'createdAt': record.createdAt.toUtc().toIso8601String(),
        'updatedAt': record.updatedAt.toUtc().toIso8601String(),
        // **hash 必须按「最终写进包的正文」算**，不能按改写前的 `record.content`。
        //
        // 正文里的文件链接会被改写成包内路径（见下方 `RecordLinkRewriter`），
        // 改写后字节数变了。若 hash 仍按原正文算，导入侧用包内正文一验就是
        // `record_hash_mismatch`，整条记录被 fail-closed 拒收——
        // 那正是「链接重写」与「hash 校验」两条纪律撞在一起的地方。
        'contentSha256': _sha256(renderedContent),
        'fields': record.fieldsJson,
        'attachments': jsonEncode(attachmentIds),
        'sourceUpdatedAt': record.updatedAt.toUtc().toIso8601String(),
      },
      // 正文用重写后的版本（与上面 `contentSha256` 同源）。
      renderedContent,
    );
  }

  String _renderSession(PartnerSessionRow session) {
    final StringBuffer out = StringBuffer('---\n')
      ..writeln('sessionId: ${jsonEncode(session.id)}')
      ..writeln('personaKey: ${jsonEncode(session.personaKey)}')
      ..writeln('title: ${jsonEncode(session.title)}')
      ..writeln(
        'engineSessionId: ${session.engineSessionId == null ? 'null' : jsonEncode(session.engineSessionId)}',
      )
      ..writeln('createdAt: ${session.createdAt}')
      ..writeln('updatedAt: ${session.updatedAt}')
      ..writeln('archivedAt: ${session.archivedAt ?? 'null'}')
      ..writeln('---')
      ..writeln()
      ..write(session.title);
    return out.toString();
  }

  Future<({String yaml, List<String> paths})> _writeFileIndex(
    StagingArea staging,
    _Collected collected,
    DateTime now,
  ) async {
    final List<String> written = <String>[];
    final StringBuffer out = StringBuffer()
      ..writeln('# 文件资产与附件索引（§10.2.3：重写 storagePath 与 inline_md 链接）')
      ..writeln('files:');
    for (final FileLibraryEntryV2Row file
        in (collected.files.toList()..sort(
          (FileLibraryEntryV2Row a, FileLibraryEntryV2Row b) =>
              a.id.compareTo(b.id),
        ))) {
      final File? source = _resolveStoredFile(file.originalFileUri);
      final String ext = _extensionOf(file.originalFileName);
      final String safeName = SafeName.sanitizeTitle(file.title);
      final String bundleName = '${file.id}-$safeName$ext';
      String? sha;
      int bytes = 0;
      if (source != null && await source.exists()) {
        final List<int> data = await source.readAsBytes();
        sha = sha256.convert(data).toString();
        bytes = data.length;
        await staging.writeBytes('文件/files/$bundleName', data);
        written.add('文件/files/$bundleName');
      } else {
        // 原件不可读：**不静默跳过**（§10.2.5「不截断、不静默跳过」）。
        // 索引里留 `present: false` 并写 manifest 的降级原因，
        // 让导入侧与审计都能看到「这条只有元数据」。
        sha = null;
      }
      out
        ..writeln('  - id: ${file.id}')
        ..writeln('    title: ${jsonEncode(file.title)}')
        ..writeln('    fileType: ${file.fileType}')
        ..writeln('    originalFileName: ${jsonEncode(file.originalFileName)}')
        ..writeln('    sha256: ${sha ?? jsonEncode(file.contentSha256)}')
        ..writeln('    bytes: $bytes')
        ..writeln(
          '    path: ${jsonEncode(written.contains('文件/files/$bundleName') ? '文件/files/$bundleName' : null)}',
        )
        ..writeln('    present: ${written.contains('文件/files/$bundleName')}')
        ..writeln('    archiveStatus: ${file.archiveStatus}')
        ..writeln('    source: ${file.source}')
        ..writeln('    createdAt: ${file.createdAt.toUtc().toIso8601String()}')
        ..writeln('    updatedAt: ${file.updatedAt.toUtc().toIso8601String()}');
    }
    out.writeln('attachments:');
    for (final AttachmentRow attachment
        in (collected.attachments.toList()
          ..sort((AttachmentRow a, AttachmentRow b) => a.id.compareTo(b.id)))) {
      final File? source = _resolveStoredFile(attachment.storagePath);
      final String ext = _extensionOf(attachment.storagePath);
      final String bundleName =
          '${attachment.id}-${SafeName.sanitizeTitle(attachment.id)}$ext';
      String? sha;
      int bytes = 0;
      if (source != null && await source.exists()) {
        final List<int> data = await source.readAsBytes();
        sha = sha256.convert(data).toString();
        bytes = data.length;
        await staging.writeBytes('文件/attachments/$bundleName', data);
        written.add('文件/attachments/$bundleName');
      }
      out
        ..writeln('  - id: ${attachment.id}')
        ..writeln('    mimeType: ${jsonEncode(attachment.mimeType)}')
        ..writeln('    sha256: ${sha ?? attachment.sha256}')
        ..writeln('    bytes: $bytes')
        ..writeln(
          '    path: ${jsonEncode(written.contains('文件/attachments/$bundleName') ? '文件/attachments/$bundleName' : null)}',
        )
        ..writeln(
          '    present: ${written.contains('文件/attachments/$bundleName')}',
        )
        ..writeln('    createdAt: ${attachment.createdAt}');
    }
    return (yaml: out.toString(), paths: written);
  }

  Future<void> _writeAudit(
    StagingArea staging,
    _Collected collected,
    List<String> paths,
  ) async {
    // plans.yaml（**逐 persona 必须有一份**，空也写）
    //
    // P5 的判据是「伙伴域审计七件齐全」。如果只在「有 plan 行」时才写
    // `plans.yaml`，一个从未执行过提案的设备导出的包就少一件——外部审计
    // 无法区分「没有计划」与「导出漏了计划」。空文件写的是 `plans: []`，
    // 它是一句事实（「当时没有计划」），不是一个缺项。
    final Map<String, List<PlanRow>> plansByPersona = <String, List<PlanRow>>{};
    for (final String key in _personaKeysOf(collected)) {
      plansByPersona[key] = <PlanRow>[];
    }
    for (final PlanRow plan in collected.plans) {
      plansByPersona.putIfAbsent(plan.personaKey, () => <PlanRow>[]).add(plan);
    }
    for (final MapEntry<String, List<PlanRow>> e in plansByPersona.entries) {
      final StringBuffer out = StringBuffer()
        ..writeln('# 提案/步骤/回执（§10.5.3：只写只读审计表，不自动续办）')
        ..writeln('plans:');
      for (final PlanRow plan
          in (e.value.toList()..sort(
            (PlanRow a, PlanRow b) => a.createdAt.compareTo(b.createdAt),
          ))) {
        out
          ..writeln('  - id: ${plan.id}')
          ..writeln('    status: ${plan.status}')
          ..writeln('    contractVersion: ${plan.contractVersion}')
          ..writeln('    payloadHash: ${plan.payloadHash}')
          ..writeln('    sessionId: ${plan.sessionId}')
          ..writeln('    createdAt: ${plan.createdAt}')
          ..writeln('    updatedAt: ${plan.updatedAt}')
          ..writeln('    settledAt: ${plan.settledAt ?? 'null'}');
      }
      final String rel = '伙伴/audit/${e.key}/plans.yaml';
      await staging.writeText(rel, out.toString());
      paths.add(rel);
    }

    // outreach.yaml（逐 persona，经任务域不可关联时归第一个 persona）
    //
    // **字段与 `outreach` 表列一一对应**（P8 缺陷 6）。旧版漏了四列：
    // `snoozedUntil` / `expiresAt` / `bodyText` / `firstPendingAt`。读者拿不到
    // 它们就无法回答「这条为什么现在没推」——`snoozed` 的行在只看 `state`
    // 时和「被遗漏」长得一样。可空列照实写 `null`，**不省略字段**：
    // 「字段不在」与「字段是空」是两件事。
    final StringBuffer outreach = StringBuffer()
      ..writeln('# 主动介入待决项（§10.5.3：导入不恢复）')
      ..writeln('outreach:');
    for (final OutreachData row
        in (collected.outreach.toList()
          ..sort((OutreachData a, OutreachData b) => a.id.compareTo(b.id)))) {
      outreach
        ..writeln('  - id: ${row.id}')
        ..writeln('    kind: ${row.kind}')
        ..writeln('    sourceId: ${row.sourceId}')
        ..writeln('    state: ${row.state}')
        ..writeln('    bodyText: ${jsonEncode(row.bodyText)}')
        ..writeln('    occurrenceAt: ${row.occurrenceAt}')
        ..writeln('    firstPendingAt: ${row.firstPendingAt}')
        ..writeln('    expiresAt: ${row.expiresAt ?? 'null'}')
        ..writeln('    snoozedUntil: ${row.snoozedUntil ?? 'null'}')
        ..writeln('    createdAt: ${row.createdAt}')
        ..writeln('    updatedAt: ${row.updatedAt}');
    }
    for (final String personaKey in _personaKeysOf(collected)) {
      final String rel = '伙伴/audit/$personaKey/outreach.yaml';
      await staging.writeText(rel, outreach.toString());
      paths.add(rel);
    }

    // observations.yaml（persona 中立，单文件）
    final StringBuffer observations = StringBuffer()
      ..writeln('# 观察索引摘要（§10.1.4：帧与 blob 默认不含）')
      ..writeln('observations: []')
      ..writeln('blobsIncluded: ${options.includeObservationBlobs}');
    await staging.writeText(
      BundlePaths.auditObservations.pattern,
      observations.toString(),
    );
    paths.add(BundlePaths.auditObservations.pattern);

    // capabilities.yaml
    final StringBuffer capabilities = StringBuffer()
      ..writeln('# 能力声明与健康快照（§10.5.3：只作历史声明，目标设备重验）')
      ..writeln('grants: []')
      ..writeln('health: []');
    await staging.writeText(
      BundlePaths.auditCapabilities.pattern,
      capabilities.toString(),
    );
    paths.add(BundlePaths.auditCapabilities.pattern);

    // engine_actions.yaml
    final StringBuffer engineActions = StringBuffer()
      ..writeln('# 引擎动作账本（§10.5.3：不重建账本、不触发重放）')
      ..writeln('actions:');
    for (final EngineActionV2Row row
        in (collected.engineActions.toList()..sort(
          (EngineActionV2Row a, EngineActionV2Row b) =>
              a.operationId.compareTo(b.operationId),
        ))) {
      engineActions
        ..writeln('  - operationId: ${row.operationId}')
        ..writeln('    planId: ${row.planId}')
        ..writeln('    stepIndex: ${row.stepIndex}')
        ..writeln('    status: ${row.status}')
        ..writeln('    disposition: ${row.disposition ?? 'null'}')
        ..writeln(
          '    sideEffectStartedAt: ${row.sideEffectStartedAt ?? 'null'}',
        )
        ..writeln('    createdAt: ${row.createdAt}');
    }
    await staging.writeText(
      BundlePaths.auditEngineActions.pattern,
      engineActions.toString(),
    );
    paths.add(BundlePaths.auditEngineActions.pattern);

    // skill_installations.yaml（E3）
    final StringBuffer skills = StringBuffer()
      ..writeln('# 技能安装与授权审计（E3；§10.5.3：重装必须重新走 inspect）')
      ..writeln('installations:');
    for (final SkillInstallationRow row
        in (collected.skillInstallations.toList()..sort(
          (SkillInstallationRow a, SkillInstallationRow b) =>
              a.at.compareTo(b.at),
        ))) {
      skills
        ..writeln('  - id: ${row.id}')
        ..writeln('    personaKey: ${row.personaKey}')
        ..writeln('    skillName: ${row.skillName}')
        ..writeln('    version: ${row.version}')
        ..writeln('    status: ${row.status}')
        ..writeln('    at: ${row.at}');
    }
    await staging.writeText(
      BundlePaths.auditSkillInstallations.pattern,
      skills.toString(),
    );
    paths.add(BundlePaths.auditSkillInstallations.pattern);

    // focus.yaml（累计值以任务为准，不双写）
    final StringBuffer focus = StringBuffer()
      ..writeln('# 专注运行态与累计（§10.5.3：累计值以 tasks.md 为准）')
      ..writeln('sessions:');
    for (final FocusSessionRow row
        in (collected.focusSessions.toList()..sort(
          (FocusSessionRow a, FocusSessionRow b) =>
              a.startedAt.compareTo(b.startedAt),
        ))) {
      focus
        ..writeln('  - sessionId: ${row.sessionId}')
        ..writeln('    taskId: ${row.taskId}')
        ..writeln('    personaKey: ${row.personaKey}')
        ..writeln('    plannedMinutes: ${row.plannedMinutes}')
        ..writeln('    startedAt: ${row.startedAt}')
        ..writeln('    state: ${row.state}')
        ..writeln('    settledAt: ${row.settledAt ?? 'null'}');
    }
    await staging.writeText(BundlePaths.auditFocus.pattern, focus.toString());
    paths.add(BundlePaths.auditFocus.pattern);
  }

  List<String> _personaKeysOf(_Collected collected) {
    final Set<String> keys = <String>{
      ...collected.memory.keys,
      ...collected.personaAssets.keys,
    };
    return keys.toList(growable: false)..sort();
  }

  Future<void> _writeLogs(
    StagingArea staging,
    _Collected collected,
    DateTime now,
  ) async {
    final DateTime windowStart = now.subtract(options.logWindow);
    final String suffix = _dateStamp(now);
    // 日志正文来自 `AppLogger` 的落点；目录不可用时写空文件并如实标注。
    final String? logDir = AppLogger.instance.logDirPath;
    final List<String> files = <String>[
      'reminders-$suffix.log',
      'app-$suffix.log',
      'engine-actions-$suffix.log',
      if (options.includeRuntimeLogs) 'runtime-$suffix.log',
      'index.yaml',
    ];
    for (final String name in files) {
      if (name == 'index.yaml') continue;
      final String content = await _readLogWindow(logDir, name, windowStart);
      await staging.writeText(name, content);
    }
    final StringBuffer index = StringBuffer()
      ..writeln('windowStart: ${windowStart.toUtc().toIso8601String()}')
      ..writeln('windowEnd: ${now.toUtc().toIso8601String()}')
      ..writeln('files:');
    for (final String name in files) {
      if (name == 'index.yaml') continue;
      final String? content = await staging.readText(name);
      // **每个文件一句用途**：只给 `name` + `sha256` 等于三张没有标签的
      // 化验单，读者不知道该读哪份（§10.2.6 要回答「提醒为何沉默」）。
      index
        ..writeln('  - name: $name')
        ..writeln('    description: ${jsonEncode(_logFileDescription(name))}')
        ..writeln('    sha256: ${_sha256(content ?? '')}');
    }
    index.writeln('containsRawEngineLogs: ${options.includeRuntimeLogs}');
    await staging.writeText('index.yaml', index.toString());
    collected.auditLogs = AuditLogsBlock(
      dirName: '日志',
      windowStart: windowStart,
      windowEnd: now,
      files: <String, String>{
        for (final String name in files)
          if (name != 'index.yaml')
            name: _sha256((await staging.readText(name)) ?? ''),
      },
      containsRawEngineLogs: options.includeRuntimeLogs,
    );
  }

  /// 一份日志文件回答哪一问（§10.2.6 的「内容」列，逐字落地）。
  static String _logFileDescription(String name) {
    if (name.startsWith('reminders-')) {
      return '提醒求值与投递：每条一次决策，含 reason（scheduled / cancelled / '
          'kept / skipped-quiet / skipped-done / deferred / persist-failed）、'
          'entry（哪一路入口）、taskId 与 occurrenceKey（稳定 ID）、detail 与 '
          'triggerAt。不含任务标题与正文——这是「提醒为何触发或沉默」的唯一答案来源。';
    }
    if (name.startsWith('app-')) {
      return '壳侧应用日志：阶段名、稳定 ID、计数、错误码、异常类型；'
          '不含异常原文、不含路径、不含用户内容。';
    }
    if (name.startsWith('engine-actions-')) {
      return '引擎动作的时间序视图，与 伙伴/audit/engine_actions.yaml 同源同事实；'
          'yaml 是权威形态，本文件只按时间重排，不新增字段。';
    }
    if (name.startsWith('runtime-')) {
      return '引擎原始日志（默认不含，显式勾选才导出）。';
    }
    return '日志文件。';
  }

  Future<String> _readLogWindow(
    String? logDir,
    String fileName,
    DateTime since,
  ) async {
    if (logDir == null) return '';
    final base = fileName.substring(0, fileName.length - '.log'.length);
    final separator = base.lastIndexOf('-');
    final shards = await LogWindow.shards(
      Directory(logDir),
      base.substring(0, separator),
      day: base.substring(separator + 1),
    );
    final out = <String>[];
    for (final file in shards) {
      await for (final row in LogWindow.lines(file, since)) {
        out.add(row.text);
      }
    }
    return out.isEmpty ? '' : '${out.join('\n')}\n';
  }

  static String _dateStamp(DateTime at) {
    final DateTime local = at.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}${two(local.month)}${two(local.day)}';
  }

  // -------------------------------------------------------------------------
  // 4. 校验
  // -------------------------------------------------------------------------

  BundleManifest _buildManifest({
    required _EngineCarry engineCarry,
    required _Collected collected,
    required String bundleId,
    required DateTime now,
    required List<String> paths,
  }) {
    final Map<String, int> recordsByType = <String, int>{};
    final Map<String, int> recordsByKind = <String, int>{};
    for (final RecordV2Row record in collected.records) {
      recordsByType.update(record.typeKey, (int v) => v + 1, ifAbsent: () => 1);
      final String kind = record.kind ?? '(none)';
      recordsByKind.update(kind, (int v) => v + 1, ifAbsent: () => 1);
    }
    final List<MemoryCoverage> coverage = <MemoryCoverage>[
      for (final MemoryTree tree in collected.memory.values) tree.toCoverage(),
    ];
    return BundleManifest(
      bundleId: bundleId,
      exportedAt: now,
      timezone: options.timezone ?? 'UTC',
      appVersion: options.appVersion,
      appBuild: options.appBuild,
      schemaVersions: <String, int>{
        for (final PartnerDb db in <PartnerDb>[
          PartnerDb.task,
          PartnerDb.records,
          PartnerDb.partner,
        ])
          db.suffix: db.schemaVersion,
      },
      domains: BundleDomainCounts(
        tasks: collected.tasks.length,
        taskLists: collected.taskLists.length,
        taskGroups: collected.taskGroups.length,
        reminderOverrides: collected.reminderOverrides.length,
        recordsByType: recordsByType,
        recordsByKind: recordsByKind,
        recordTypes: collected.recordTypes.length,
        files: collected.files.length,
        attachments: collected.attachments.length,
        sessions: collected.sessions.length,
        planRows: collected.plans.length,
        outreachRows: collected.outreach.length,
        observationRows: 0,
        capabilities: 0,
        engineActions: collected.engineActions.length,
        skillInstallations: collected.skillInstallations.length,
        focusSessions: collected.focusSessions.length,
      ),
      portableTables: <String, int>{
        for (final PortableTableSpec spec in kPortableTables)
          spec.tableName:
              (collected.portableTables[spec.tableName] ??
                      const <Map<String, Object?>>[])
                  .length,
      },
      idNamespace: const <String, String>{
        'task': 'dshpartner.task',
        'records': 'dshpartner.records',
        'partner': 'dshpartner.partner',
      },
      softDeletePolicy: options.includeSoftDeleted
          ? 'included_tombstone'
          : 'excluded',
      relationPolicyVersion: options.relationPolicyVersion,
      engineCoverage: engineCarry.coverage.wire,
      engineSessions: engineCarry.entries,
      memoryCoverage: coverage,
      auditLogs: collected.auditLogs,
      modelRouteSnapshot: options.modelRouteSnapshot,
      containsRawEngineLogs: options.includeRuntimeLogs,
      pathManifest: paths,
      uncarriedSources: <UncarriedSourceEntry>[
        for (final _UncarriedSource s in collected.uncarriedSources)
          UncarriedSourceEntry(
            objectId: s.objectId,
            source: 'file:${s.path}',
            reason:
                '源文件不在本次导出范围内（§10.1.2：`sources` 可引用包外'
                '文件，但未携带项必须在 manifest 登记，否则读者会把「没带」'
                '读成「不存在」）',
          ),
      ],
      knownGaps: <String>[
        // **可携缺口**（W3-2）：由 `kPortableGaps` 派生成句。形状仍是
        // `List<String>`；下面四条既有固定句原样保留，一个都不替换。
        for (final PortableGap gap in kPortableGaps) gap.sentence,
        // 资产读取缺口是**本次导出的运行时事实**（真的读不到），与按口径
        // 的缺口分开收集、同形状写进 knownGaps。
        for (final PortableGap gap in collected.assetGaps) gap.sentence,
        if (collected.uncarriedSources.isNotEmpty)
          '以下 `sources` 指向包外文件，本包未携带（见 uncarriedSources）：'
              '${collected.uncarriedSources.map((_UncarriedSource s) => s.path).join('、')}',
        if (collected.unrecordedObjectIds.isNotEmpty)
          _provenanceNote(collected.unrecordedObjectIds),
        // 引擎段的**逐会话**降级原因（读失败/空/不可导出）。
        if (engineCarry.degraded.isNotEmpty)
          '引擎会话段降级：${engineCarry.degraded.join('、')}',
        // **引擎会话原文导出能力当前不存在**（P9）。
        //
        // 契约 `10` §10.2.3 的原文是「`canExportSessionLog` 为真时逐会话导出
        // ZIP 原样入包；未选或不可用时 `engineCoverage` 如实」。本工程**没有**
        // `canExportSessionLog` 的实现（全库只有一处注释提到它），
        // 所以 `engineCoverage` 恒为 `declined`、`engineSessions` 恒为空。
        //
        // 这条必须写进 `knownGaps` 而不是留空：外部审计读到空的
        // `engineSessions` 时，无法区分「用户没选」和「能力不存在」——
        // 前者是合规状态，后者是缺口。**声明如实**正是 P9 的判据本体。
        '引擎会话原文导出能力当前不存在（`canExportSessionLog` 无实现）：'
            '本包 engineCoverage=${options.engineMode.wire}、engineSessions 为空。'
            '用户可在下次导出时选择携带（该能力落地后生效）。',
      ],
    );
  }

  /// manifest 计数 vs 实物（§10.2.4：「与实物计数不符即整包拒绝」）。
  ///
  /// 逐**项**核对而不是只对总数：总数相等而分项不等是最容易发生的漂移
  /// （「13 条心智」里 `episodes` 少一条、`beliefs` 多一条，总数仍是 13）。
  void _verifyCounts(BundleManifest manifest, StagingArea staging) {
    final List<String> mismatches = <String>[];

    // ---- 心智：每个 persona 的 byType 总数 == 目录里实有对象文件数 ----
    for (final MemoryCoverage coverage in manifest.memoryCoverage) {
      final int declared = coverage.byType.values.fold(
        0,
        (int a, int b) => a + b,
      );
      if (declared != coverage.objectFiles) {
        mismatches.add(
          'memory:${coverage.personaKey}:declared=$declared/'
          'files=${coverage.objectFiles}',
        );
      }
      final String base =
          '伙伴/personas/${coverage.personaKey}/memory/journal/revisions';
      final int actual = staging.written.keys
          .where((String k) => k.startsWith('$base/'))
          .length;
      if (coverage.revisionFiles != actual) {
        mismatches.add(
          'revisions:${coverage.personaKey}:declared=${coverage.revisionFiles}'
          '/actual=$actual',
        );
      }
    }

    // ---- 记录：manifest 的 byType/byKind 分项 vs 包内记录 MD 的 front-matter ----
    final Map<String, int> actualByType = <String, int>{};
    final Map<String, int> actualByKind = <String, int>{};
    for (final String rel in staging.written.keys) {
      if (!rel.startsWith('记录/')) continue;
      if (!rel.endsWith('.md')) continue;
      final String? text = _stagedTextSync(staging, rel);
      if (text == null) continue;
      final ({Map<String, Object?> frontMatter, String body})? split =
          RecordFrontMatter.split(text);
      if (split == null) {
        mismatches.add('record_frontmatter:$rel');
        continue;
      }
      final String typeKey = '${split.frontMatter['typeKey'] ?? ''}';
      actualByType.update(typeKey, (int v) => v + 1, ifAbsent: () => 1);
      final Object? kind = split.frontMatter['kind'];
      final String kindKey = kind == null ? '(none)' : '$kind';
      actualByKind.update(kindKey, (int v) => v + 1, ifAbsent: () => 1);
    }
    _compareMaps(
      'records.byType',
      manifest.domains.recordsByType,
      actualByType,
      mismatches,
    );
    _compareMaps(
      'records.byKind',
      manifest.domains.recordsByKind,
      actualByKind,
      mismatches,
    );

    // ---- 任务：manifest.tasks == tasks.md 里的复选框行数 ----
    final String? tasksMd = _stagedTextSync(staging, BundlePaths.tasks.pattern);
    if (tasksMd != null) {
      final int lines = tasksMd
          .split('\n')
          .where((String l) => l.trimLeft().startsWith('- ['))
          .length;
      if (lines != manifest.domains.tasks) {
        mismatches.add(
          'tasks:declared=${manifest.domains.tasks}/actual=$lines',
        );
      }
    }

    // ---- 文件/附件：manifest 计数 == index.yaml 的条目数 ----
    final String? fileIndex = _stagedTextSync(
      staging,
      BundlePaths.fileIndex.pattern,
    );
    if (fileIndex != null) {
      final List<String> lines = fileIndex.split('\n');
      final int files = lines
          .where((String l) => l.trim().startsWith('- id:'))
          .length;
      // 两个段各有一个 `- id:`，用分段计数更准。
      final int splitAt = lines.indexWhere(
        (String l) => l.trim() == 'attachments:',
      );
      final int fileCount = splitAt < 0
          ? 0
          : lines
                .take(splitAt)
                .where((String l) => l.trim().startsWith('- id:'))
                .length;
      final int attachmentCount = splitAt < 0
          ? files
          : lines
                .skip(splitAt)
                .where((String l) => l.trim().startsWith('- id:'))
                .length;
      if (fileCount != manifest.domains.files) {
        mismatches.add(
          'files:declared=${manifest.domains.files}/actual=$fileCount',
        );
      }
      if (attachmentCount != manifest.domains.attachments) {
        mismatches.add(
          'attachments:declared=${manifest.domains.attachments}/'
          'actual=$attachmentCount',
        );
      }
    }

    // ---- 审计七件：按 yaml 里的列表元素数逐件核对 ----
    _compareAuditCount(
      'plans',
      manifest.domains.planRows,
      staging,
      '伙伴/audit/',
      'plans.yaml',
      mismatches,
    );
    _compareAuditCount(
      'skillInstallations',
      manifest.domains.skillInstallations,
      staging,
      '伙伴/audit/',
      'skill_installations.yaml',
      mismatches,
    );
    _compareAuditCount(
      'engineActions',
      manifest.domains.engineActions,
      staging,
      '伙伴/audit/',
      'engine_actions.yaml',
      mismatches,
    );

    // ---- 可携表：manifest 声明的行数 == 包内 JSONL 的实际行数 ----
    //
    // 这条不只看总数：逐表核对，报错带**表名与两边数**——「routines 少了
    // 一行」与「整包少一张表」是两种缺陷，混成一个总数就分不清。
    for (final PortableTableSpec spec in kPortableTables) {
      final int declared = manifest.portableTables[spec.tableName] ?? 0;
      final String rel = '伙伴/portable/${spec.tableName}.jsonl';
      final String? text = _stagedTextSync(staging, rel);
      if (text == null) {
        mismatches.add('portable[${spec.tableName}]:missing_file');
        continue;
      }
      final int actual = text
          .split('\n')
          .where((String line) => line.trim().isNotEmpty)
          .length;
      if (declared != actual) {
        mismatches.add(
          'portable[${spec.tableName}]:declared=$declared/actual=$actual',
        );
      }
    }

    if (mismatches.isNotEmpty) {
      throw BundleExportException(
        'manifest_mismatch',
        detail: mismatches.take(5).join(';'),
      );
    }
  }

  /// 可携表的 JSONL 正文：一行一条 CanonicalJson，行末留换行。
  ///
  /// 空表返回**空字符串**（0 字节文件）：JSONL 里「没有行」只能用空文件
  /// 表达，写一行 `[]` 会被读成「一条数组行」。
  static String _renderPortableJsonl(List<Map<String, Object?>> rows) {
    if (rows.isEmpty) return '';
    final StringBuffer buffer = StringBuffer();
    for (final Map<String, Object?> row in rows) {
      buffer.writeln(CanonicalJson.encode(row));
    }
    return buffer.toString();
  }

  /// 一条 `- ` 列表元素计数（审计 yaml 的核对口径）。
  void _compareAuditCount(
    String label,
    int declared,
    StagingArea staging,
    String prefix,
    String fileName,
    List<String> mismatches,
  ) {
    int actual = 0;
    for (final String rel in staging.written.keys) {
      if (!rel.startsWith(prefix) || !rel.endsWith(fileName)) continue;
      final String? text = _stagedTextSync(staging, rel);
      if (text == null) continue;
      actual += text
          .split('\n')
          .where((String l) => l.trim().startsWith('- '))
          .length;
      // plans / engine_actions / skill_installations 都是逐 persona 分文件
      // （plans）或单文件（其余），累计即总数。
    }
    if (actual != declared) {
      mismatches.add('$label:declared=$declared/actual=$actual');
    }
  }

  static void _compareMaps(
    String label,
    Map<String, int> declared,
    Map<String, int> actual,
    List<String> mismatches,
  ) {
    final Set<String> keys = <String>{...declared.keys, ...actual.keys};
    for (final String key in keys.toList(growable: false)..sort()) {
      final int d = declared[key] ?? 0;
      final int a = actual[key] ?? 0;
      if (d != a) mismatches.add('$label[$key]:declared=$d/actual=$a');
    }
  }

  /// staging 的同步读（校验阶段用；staging 刚写得完，内容一定在）。
  ///
  /// **只在 `written` 里有的路径可读**，读不到返回 null 而不是抛：
  /// 校验要能一次报出全部不符项，而不是在第一条就中断。
  static String? _stagedTextSync(StagingArea staging, String rel) {
    // 内存替身直接有内容；磁盘实现走 File。用 `readText` 的同步近似：
    // 这里刻意同步，避免把 `_verifyCounts` 变成 async 后每个调用点都要 await。
    if (!staging.onDisk) return staging.inMemoryFiles[rel];
    final File file = File(p.join(staging.root.path, rel));
    if (!file.existsSync()) return null;
    return file.readAsStringSync();
  }

  /// 36 条路径模式逐条都要有实物（§10.2.1；P1「包内 36 路径全在」）。
  ///
  /// **这条检查只判「模式命中」**：`记录/<typeKey>/…` 这类含占位符的模式
  /// 在库里没有对应行时不产生文件，那是**数据为空**而不是**实现漏了一条**。
  /// 所以判据是「必选模式要么命中、要么该域确实为空」，用 manifest 的计数
  /// 作「确实为空」的依据。
  ///
  /// 那些在空库下也必须有实物的路径（`manifest.yaml`、
  /// `任务/tasks.md`、`任务/reminders.yaml`、`记录/record_types.yaml`、
  /// `文件/index.yaml`、八件审计 yaml、`persona.md`/`binding.yaml`）
  /// 是**无条件必在**的，缺一条即导出失败。
  void _verifyPathCoverage(Iterable<String> writtenPaths) {
    final Set<String> written = writtenPaths.toSet();
    final List<String> missing = <String>[
      for (final BundlePathPattern entry in BundlePaths.requiredFiles)
        if (!written.contains(entry.pattern)) entry.pattern,
    ];
    // 每条路径模式都必须在 `BundlePaths.all` 里有对应承载者（防「常量表里有
    // 一条、代码里没人写」）。这里的检查是**反向**的：包内出现的每个路径
    // 都要能匹配到某条模式，否则说明写出了一条契约里不存在的路径。
    for (final String rel in written) {
      if (!BundlePaths.containsPath(rel)) {
        missing.add('$rel:no_pattern');
      }
    }
    if (missing.isNotEmpty) {
      throw BundleExportException(
        'layout_incomplete',
        detail: missing.take(5).join(';'),
      );
    }
  }

  // -------------------------------------------------------------------------
  // 工具
  // -------------------------------------------------------------------------

  /// `personas/<key>/binding.yaml` 与资料库原件的物理位置解析。
  ///
  /// **只允许落在 App 私有目录内**：解析结果以 `dataLayer.filesDir` 为前缀，
  /// 否则返回 null。这条不是防御性编程，而是 §10.1.2「工作区产物不进包」
  /// 的执行点——一个 `file:///sdcard/...` 的原始 URI 若被当作可读路径，
  /// 导出就会把一个外部文件打进包里。
  File? _resolveStoredFile(String? path) {
    if (path == null || path.isEmpty) return null;
    if (path.startsWith('content://') || path.startsWith('file://')) {
      return null;
    }
    final String absolute = p.isAbsolute(path)
        ? p.normalize(path)
        : p.normalize(p.join(dataLayer.filesDir, path));
    if (!p.isWithin(dataLayer.filesDir, absolute)) return null;
    return File(absolute);
  }

  static String _extensionOf(String name) {
    if (name.isEmpty) return '';
    final String ext = p.extension(name);
    if (ext.isEmpty) return '';
    // 只保留「字母数字」的扩展名，避免把标题里的点当扩展名。
    if (!RegExp(r'^\.[A-Za-z0-9]{1,8}$').hasMatch(ext)) return '';
    return ext.toLowerCase();
  }

  static String _safeId(String id) =>
      id.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');

  static String _sha256(String text) =>
      sha256.convert(utf8.encode(text)).toString();
}

/// 收集到的全部素材（一次导出的快照，不持有库连接）。

/// 引擎会话段的携带结果。
class _EngineCarry {
  const _EngineCarry({
    required this.coverage,
    required this.entries,
    this.degraded = const <String>[],
  });

  final EngineCarryMode coverage;
  final List<EngineSessionEntry> entries;

  /// 降级原因（逐会话）。**不静默**：写进 `knownGaps`。
  final List<String> degraded;
}

class _Collected {
  List<TaskListRow> taskLists = <TaskListRow>[];
  List<TaskListGroupRow> taskGroups = <TaskListGroupRow>[];
  List<TaskRow> tasks = <TaskRow>[];
  List<TaskReminderOverrideRow> reminderOverrides = <TaskReminderOverrideRow>[];
  List<RecordTypeV2Row> recordTypes = <RecordTypeV2Row>[];
  List<RecordV2Row> records = <RecordV2Row>[];
  List<FileLibraryEntryV2Row> files = <FileLibraryEntryV2Row>[];
  List<AttachmentRow> attachments = <AttachmentRow>[];
  List<AttachmentRefRow> attachmentRefs = <AttachmentRefRow>[];
  List<PartnerSessionRow> sessions = <PartnerSessionRow>[];
  List<PlanRow> plans = <PlanRow>[];
  List<OutreachData> outreach = <OutreachData>[];
  List<EngineActionV2Row> engineActions = <EngineActionV2Row>[];
  List<SkillInstallationRow> skillInstallations = <SkillInstallationRow>[];
  List<FocusSessionRow> focusSessions = <FocusSessionRow>[];

  /// personaKey → 心智树。
  final Map<String, MemoryTree> memory = <String, MemoryTree>{};

  /// personaKey → 人格快照。
  final Map<String, PersonaAssets> personaAssets = <String, PersonaAssets>{};

  AuditLogsBlock? auditLogs;

  /// 五张可携表（tableName → 行），按 [kPortableTables] 顺序收集。
  ///
  /// 与 `domains` 是两套口径：`domains` 按**对象类**计数（17 个字段），
  /// 这里按**表**计行数，另存在 manifest 的 `portableTables`。两者不合流。
  Map<String, List<Map<String, Object?>>> portableTables =
      <String, List<Map<String, Object?>>>{};

  /// 用户共享区每日画像：`<日期>.md` → 全文（不含 `portrait/` 前缀）。
  final Map<String, String> userPortraits = <String, String>{};

  /// 运行时读不到的人格提示词资产缺口（与 [kPortableGaps] 同形）。
  final List<PortableGap> assetGaps = <PortableGap>[];

  /// `sources` 指向包外、没有随包携带的 `file:` 项（P8 缺陷 10）。
  List<_UncarriedSource> uncarriedSources = <_UncarriedSource>[];

  /// 没有 journal 事件、导出时补了 `provenance: unrecorded` 的对象 id
  /// （P8 缺陷 11）。写进 manifest 的 `readingGuide.knownGaps`。
  List<String> unrecordedObjectIds = <String>[];

  /// 心智覆盖（manifest 的 `memoryCoverage`）。
  List<MemoryCoverage> get memoryCoverage => <MemoryCoverage>[
    for (final MemoryTree tree in memory.values) tree.toCoverage(),
  ];

  /// personaKey → 该 persona 的审计行数（plans 按 persona 分文件）。
  Set<String> get personaKeys {
    final Set<String> keys = <String>{...memory.keys, ...personaAssets.keys};
    for (final PlanRow plan in plans) {
      keys.add(plan.personaKey);
    }
    return keys;
  }
}

/// 一个 persona 的心智目录内容（**原样文本**，不解析）。
class MemoryTree {
  MemoryTree({required this.personaKey});

  final String personaKey;

  /// 顶层单文件（SOUL.md / MEMORY.md / self_state.md）→ 全文。
  final Map<String, String> files = <String, String>{};

  /// 目录类（self_narrative / episodes / …）→ 文件名 → 全文。
  final Map<String, Map<String, String>> directories =
      <String, Map<String, String>>{};

  /// `journal/events.md` 全文。
  String? journalEvents;

  /// `journal/revisions/<objectId>/<rev>.md` → 全文。
  final Map<String, String> revisions = <String, String>{};

  /// 统计成 manifest 的 `memoryCoverage`。
  ///
  /// **只读取 front-matter 的两个字段**（`type` / `status`），正文不解析、
  /// 不进 manifest（§10.2.4 末句）。
  MemoryCoverage toCoverage() {
    final Map<String, int> byType = <String, int>{};
    final Map<String, int> byStatus = <String, int>{};
    int objectFiles = 0;
    for (final Map<String, String> dir in directories.values) {
      for (final String content in dir.values) {
        objectFiles += 1;
        final String? type = _frontMatterValue(content, 'type');
        final String? status = _frontMatterValue(content, 'status');
        if (type != null) {
          byType.update(type, (int v) => v + 1, ifAbsent: () => 1);
        }
        if (status != null) {
          byStatus.update(status, (int v) => v + 1, ifAbsent: () => 1);
        }
      }
    }
    // **注释行不是事件**（S3 要求 journal 带事件类型说明，那是注释）。
    // 只数非空且不以 `#` 开头的行——否则「补一句说明」会让计数凭空 +1，
    // 而 `memoryCoverage.journalEvents` 是给读者对账用的（契约 `10` §10.1.3）。
    final int events = journalEvents == null
        ? 0
        : const LineSplitter().convert(journalEvents!).where((String l) {
            final String t = l.trim();
            return t.isNotEmpty && !t.startsWith('#');
          }).length;
    return MemoryCoverage(
      personaKey: personaKey,
      byType: byType,
      byStatus: byStatus,
      journalEvents: events,
      revisionFiles: revisions.length,
      objectFiles: objectFiles,
    );
  }

  /// 从 front-matter 里取一个顶层键（只认 `key: value` 一行）。
  ///
  /// 不用 `yaml` 包：这里只要两个标量，而误用一个能解析任意 YAML 的解析器
  /// 会把「正文里恰好有一段像 YAML 的文字」也算进 front-matter。
  static String? _frontMatterValue(String content, String key) {
    if (!content.startsWith('---')) return null;
    final int end = content.indexOf('\n---', 3);
    if (end < 0) return null;
    for (final String line in const LineSplitter().convert(
      content.substring(3, end),
    )) {
      final int colon = line.indexOf(':');
      if (colon <= 0) continue;
      if (line.substring(0, colon).trim() != key) continue;
      return line.substring(colon + 1).trim();
    }
    return null;
  }
}

/// 一条待登记的包外来源（导出过程的内部形状）。
class _UncarriedSource {
  const _UncarriedSource({required this.objectId, required this.path});

  final String objectId;

  /// `sources` 里 `file:` 之后的那一段（包内相对路径的写法）。
  final String path;
}

/// 人格快照（persona.md / binding.yaml 的原文）。
class PersonaAssets {
  PersonaAssets({required this.personaKey});

  final String personaKey;
  String personaMarkdown = '';
  String? personaHash;
  String bindingYaml = '';
}

/// 「不进包」项的反向断言（§10.1.2 末句；E4、E5、E12）。
///
/// ## 为什么需要它，既然导出只从白名单来源读
///
/// 两层防护才叫防护。只读白名单来源防「以后有人加了目录遍历」；本断言防
/// 「白名单来源自己也混进了不该带的东西」——例如某个技能安装目录被误配到
/// `personas/` 下、某个 `ui.json` 被日志目录扫进来。
///
/// ## 判据是路径形态，不是内容嗅探
///
/// 内容嗅探（扫文件里有没有 `#!/bin/sh`）会产生假阳性（用户笔记里引用一段
/// shell 代码很正常）。路径形态是**可穷举**的闭集，而 §10.1.2 的不进项
/// 恰好全部有稳定的路径形态。
abstract final class ExportGuard {
  /// 禁止出现在包内的路径形态（§10.1.2 逐项）。
  static const List<String> forbiddenSegmentNames = <String>[
    '.credentials.yaml', // 密钥既不可读也不该外流
    '.env', // 环境变量，可能含密钥
    'cordis.patch.yml', // 插件补丁
    'ui.json', // 仅服务 DSH Go 界面
    'profiles', // 插件配置根
    'workspace', // 引擎工作区产物
    'SKILL.md', // 技能本体（E4）
    'skills', // 技能根（E4）
    'agents', // `.agents/skills` 根
    'AGENTS.md', // 引擎全局指令（E12）
    'manifest.json', // pack 的清单：pack 二进制不进包（§10.5.5）
    'avatar.png',
    'slots',
    'static',
    'anim',
    'emoji',
    'event',
  ];

  /// 断言全部路径合规。出现任一即抛 [BundleExportException]。
  ///
  /// 抛而不是返回布尔：调用方没有「忽略」这个选项（§10.1.2「出现『不进』项
  /// 即导出失败」），一个可被忽略的返回值迟早会被忽略。
  static void assertNoForbiddenEntries(Iterable<String> paths) {
    final List<String> hits = <String>[];
    for (final String path in paths) {
      for (final String segment in path.split('/')) {
        if (forbiddenSegmentNames.contains(segment)) {
          hits.add('$path:segment=$segment');
          break;
        }
      }
      // 引擎会话 ZIP 只允许落在 `引擎/sessions/`（§10.2.1 的唯一可选段）。
      if (path.endsWith('.zip') && !path.startsWith('引擎/sessions/')) {
        hits.add('$path:zip_outside_engine_sessions');
      }
    }
    if (hits.isNotEmpty) {
      throw BundleExportException(
        'forbidden_entry',
        detail: hits.take(5).join(';'),
      );
    }
  }

  /// 体积上限检查（§10.2.5：「单文件与总包设上限，超限 fail-closed，
  /// 不截断不静默跳过」）。
  static void assertWithinLimits({
    required int singleFileBytes,
    required int totalBytes,
  }) {
    const int maxSingle = 64 * 1024 * 1024; // 64 MiB
    const int maxTotal = 512 * 1024 * 1024; // 512 MiB
    if (singleFileBytes > maxSingle) {
      throw const BundleExportException(
        'limit_exceeded',
        detail: 'single_file',
      );
    }
    if (totalBytes > maxTotal) {
      throw const BundleExportException('limit_exceeded', detail: 'total');
    }
  }
}
