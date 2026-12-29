/// 伙伴域数据层的启动入口（契约 `05` §5.1.2、§5.3.4、§5.9.1、`09` §9.6.1）。
///
/// **为什么必须在启动时做一次自检**：数据层的失败形态几乎全是"静默"的——
/// 目录没建、库没开、persona 目录白名单不符，都不会在启动时报错，而是等到
/// 用户第一次点"记住这件事"时才发现写不进去。那时现场已经过去了。
///
/// 四条职责：
/// 1. 建齐物理布局（`db/`、`personas/<key>/`、`inbox/`、`exports/`）；
/// 2. 打开三个库并确认 schema 可用（首建或按 §5.9.1 删库重建），幂等预置 `note`
///    内置记录类型种子（`INSERT OR IGNORE`，不变更 `schemaVersion`）；
/// 3. 将三库（及后续按需挂载的 `ObsDatabase`）纳入 [HotReloadableDatabaseGroup]，
///    供备份热恢复在排他锁下安全关库、原子替换并热重连（无需重启进程）；
/// 4. 跑一次目录白名单扫描，把违规项记进日志（M7 的运行期判据）。
///
/// **不做**：不在启动阶段预建观察库文件（`dshpartner_obs.db` 按需由观察链路挂载）；
/// 不迁移旧结构数据（§5.9.1）。
library;

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show InsertMode, Value;
import 'package:path/path.dart' as p;

import '../core/events/partner_domain_event_bus.dart';
import '../core/logging/app_logger.dart';
import 'db/databases.dart';
import 'db/db_names.dart';
import 'db/record_tables_v2.dart';
import 'memory/memory_path_jail.dart';
import 'memory/memory_store.dart';
import 'memory/portrait_store.dart';

/// 内置 `note` 记录类型键名（契约 `12` §12.6.1）。
const String kBuiltinNoteTypeKey = 'note';

/// 内置 `note` 记录类型的默认 JSON Schema（与 `RecordTypeGate.builtinNote` 同源）。
const String kBuiltinNoteSchemaJson =
    '{"type":"object","required":["title"],'
    '"properties":{'
    '"title":{"type":"string"},'
    '"bodyMd":{"type":"string"},'
    '"kind":{"type":"string","enum":["memo","diary","review","knowledge"]},'
    '"folderPath":{"type":"string"},'
    '"occurredAt":{"type":"string"}'
    '}}';

/// 幂等预置 `record_types_v2` 表的内置 `note` 类型种子（`INSERT OR IGNORE`，不改 `schemaVersion`）。
///
/// 返回 `true` 表示本次确实插入了缺失的 `note` 行；若表内已存在 `type_key = 'note'`
/// （无论是否停用或用户已修改属性），原样保留并返回 `false`。
Future<bool> ensureBuiltinNoteRecordTypeSeeded(
  RecordsDatabase db, {
  DateTime Function()? clock,
}) async {
  final RecordTypeV2Row? existing = await (db.select(db.recordTypesV2)
        ..where((RecordTypesV2 t) => t.typeKey.equals(kBuiltinNoteTypeKey)))
      .getSingleOrNull();
  if (existing != null) return false;

  final DateTime now = (clock ?? DateTime.now)();
  await db.into(db.recordTypesV2).insert(
    RecordTypesV2Companion.insert(
      typeKey: kBuiltinNoteTypeKey,
      label: const Value<String>('笔记'),
      icon: const Value<String>('file-text'),
      color: const Value<String>('primary'),
      schemaJson: kBuiltinNoteSchemaJson,
      isActive: const Value<bool>(true),
      sortOrder: const Value<int>(0),
      createdAt: now,
      updatedAt: now,
    ),
    mode: InsertMode.insertOrIgnore,
  );
  PartnerDomainEventBus.shared.emit(
    RecordTypesChangedEvent(typeKey: kBuiltinNoteTypeKey, occurredAt: now),
  );
  return true;
}

/// 四套 Drift SQLite 连接的可热重连分组与排他锁容器（D193）。
///
/// 允许 `BackupService.restoreFromDate` 在单一排他通道下安全关闭当前打开的
/// `TaskDatabase` / `RecordsDatabase` / `PartnerDatabase` / `ObsDatabase`，
/// 原子覆盖磁盘 `.db` 文件后立刻原位热重连新连接，调用方继续经
/// [PartnerDataLayer] getter 读取新库内容，无需重启进程。
class HotReloadableDatabaseGroup {
  HotReloadableDatabaseGroup({
    required this.filesDir,
    required TaskDatabase taskDatabase,
    required RecordsDatabase recordsDatabase,
    required PartnerDatabase partnerDatabase,
    ObsDatabase? obsDatabase,
    TaskDatabase Function()? reopenTask,
    RecordsDatabase Function()? reopenRecords,
    PartnerDatabase Function()? reopenPartner,
    ObsDatabase Function()? reopenObs,
  }) : _taskDatabase = taskDatabase, // ignore: prefer_initializing_formals
       _recordsDatabase = recordsDatabase, // ignore: prefer_initializing_formals
       _partnerDatabase = partnerDatabase, // ignore: prefer_initializing_formals
       _obsDatabase = obsDatabase, // ignore: prefer_initializing_formals
       _hadObsDatabase = obsDatabase != null,
       _reopenTask = reopenTask, // ignore: prefer_initializing_formals
       _reopenRecords = reopenRecords, // ignore: prefer_initializing_formals
       _reopenPartner = reopenPartner, // ignore: prefer_initializing_formals
       _reopenObs = reopenObs; // ignore: prefer_initializing_formals

  /// App 私有目录绝对路径（`filesDir`）。
  final String filesDir;

  TaskDatabase _taskDatabase;
  RecordsDatabase _recordsDatabase;
  PartnerDatabase _partnerDatabase;
  ObsDatabase? _obsDatabase;
  bool _hadObsDatabase;

  final TaskDatabase Function()? _reopenTask;
  final RecordsDatabase Function()? _reopenRecords;
  final PartnerDatabase Function()? _reopenPartner;
  ObsDatabase Function()? _reopenObs;

  bool _closed = false;
  bool _suspendedForRestore = false;
  Future<void> _exclusiveTail = Future<void>.value();

  /// 数据库连接代次。热恢复会原位替换连接，数据层对象本身不变。
  int _databaseGeneration = 0;
  int get databaseGeneration => _databaseGeneration;

  final Set<void Function()> _databaseGenerationListeners =
      <void Function()>{};

  void addDatabaseGenerationListener(void Function() listener) {
    _databaseGenerationListeners.add(listener);
  }

  void removeDatabaseGenerationListener(void Function() listener) {
    _databaseGenerationListeners.remove(listener);
  }

  void _advanceDatabaseGeneration() {
    _databaseGeneration += 1;
    for (final void Function() listener
        in List<void Function()>.of(_databaseGenerationListeners)) {
      listener();
    }
  }

  /// 按 `filesDir` 登记活跃分组，供 `BackupService` 无感定位在线四库句柄。
  static final Map<String, HotReloadableDatabaseGroup> _registry =
      <String, HotReloadableDatabaseGroup>{};

  static String _registryKey(String dir) =>
      p.normalize(p.absolute(dir)).toLowerCase();

  /// 查找指定 `filesDir` 当前注册的在线数据库分组（未注册或已关闭返回 null）。
  static HotReloadableDatabaseGroup? forFilesDir(String filesDir) {
    final HotReloadableDatabaseGroup? group = _registry[_registryKey(filesDir)];
    if (group == null || group._closed) return null;
    return group;
  }

  /// 注册为指定 `filesDir` 的活跃分组。
  static void register(HotReloadableDatabaseGroup group) {
    if (group.filesDir.trim().isEmpty) return;
    _registry[_registryKey(group.filesDir)] = group;
  }

  /// 从活跃注册表摘除（仅当当前映射仍指向本分组时移除）。
  static void unregister(HotReloadableDatabaseGroup group) {
    if (group.filesDir.trim().isEmpty) return;
    final String key = _registryKey(group.filesDir);
    if (identical(_registry[key], group)) {
      _registry.remove(key);
    }
  }

  TaskDatabase get taskDatabase => _taskDatabase;
  RecordsDatabase get recordsDatabase => _recordsDatabase;
  PartnerDatabase get partnerDatabase => _partnerDatabase;
  ObsDatabase? get obsDatabase => _obsDatabase;

  bool get isClosed => _closed;
  bool get isSuspendedForRestore => _suspendedForRestore;

  /// 是否具备热重连工厂（文件型启动链路自动装配，纯内存测试库为 false）。
  bool get canHotReconnect =>
      _reopenTask != null && _reopenRecords != null && _reopenPartner != null;

  /// 将按需开启的第四库 `ObsDatabase` 挂入本分组，纳入原子热恢复与统一关闭。
  void attachObsDatabase(
    ObsDatabase database, {
    ObsDatabase Function()? reopen,
  }) {
    _obsDatabase = database;
    _hadObsDatabase = true;
    _reopenObs =
        reopen ??
        (filesDir.trim().isEmpty
            ? null
            : () => ObsDatabase(
                openDbFile(file: dbFileFor(filesDir, PartnerDb.obs)),
              ));
  }

  /// 在本分组排他锁内串行执行恢复操作，防止并发恢复交错关库或覆盖句柄。
  Future<T> runExclusive<T>(Future<T> Function() action) {
    final Completer<void> gate = Completer<void>();
    final Future<void> previous = _exclusiveTail;
    _exclusiveTail = gate.future;
    return () async {
      await previous;
      try {
        return await action();
      } finally {
        if (!gate.isCompleted) {
          gate.complete();
        }
      }
    }();
  }

  /// 安全关闭当前四套 Drift 连接，释放磁盘文件锁与 WAL/SHM 句柄（仅恢复前调用）。
  Future<void> closeAllForRestore() async {
    if (_suspendedForRestore) return;
    _suspendedForRestore = true;
    _advanceDatabaseGeneration();
    await _safeClose(_taskDatabase);
    await _safeClose(_recordsDatabase);
    await _safeClose(_partnerDatabase);
    final ObsDatabase? obs = _obsDatabase;
    if (obs != null) {
      await _safeClose(obs);
    }
  }

  /// 原子覆盖磁盘文件后热重连四套 Drift 连接并跑通 `SELECT 1` 探活。
  Future<void> reopenAllAfterRestore() async {
    final TaskDatabase Function()? taskFactory = _reopenTask;
    final RecordsDatabase Function()? recordsFactory = _reopenRecords;
    final PartnerDatabase Function()? partnerFactory = _reopenPartner;
    if (taskFactory == null || recordsFactory == null || partnerFactory == null) {
      throw StateError('database_group_not_reopenable');
    }

    final TaskDatabase nextTask = taskFactory();
    final RecordsDatabase nextRecords = recordsFactory();
    final PartnerDatabase nextPartner = partnerFactory();
    ObsDatabase? nextObs;
    final ObsDatabase Function()? obsFactory = _reopenObs;
    final bool shouldOpenObs =
        obsFactory != null &&
        (_hadObsDatabase ||
            (filesDir.trim().isNotEmpty &&
                dbFileFor(filesDir, PartnerDb.obs).existsSync()));
    if (shouldOpenObs) {
      nextObs = obsFactory();
    }

    try {
      await nextTask.customSelect('SELECT 1').get();
      await nextRecords.customSelect('SELECT 1').get();
      await nextPartner.customSelect('SELECT 1').get();
      if (nextObs != null) {
        await nextObs.customSelect('SELECT 1').get();
      }
    } catch (_) {
      await _safeClose(nextTask);
      await _safeClose(nextRecords);
      await _safeClose(nextPartner);
      if (nextObs != null) {
        await _safeClose(nextObs);
      }
      rethrow;
    }

    _taskDatabase = nextTask;
    _recordsDatabase = nextRecords;
    _partnerDatabase = nextPartner;
    _obsDatabase = nextObs;
    if (nextObs != null) {
      _hadObsDatabase = true;
    }
    _suspendedForRestore = false;
    _advanceDatabaseGeneration();
  }

  /// 永久关闭本分组管理的全部数据库句柄并摘除活跃注册。
  Future<void> close() async {
    _closed = true;
    _advanceDatabaseGeneration();
    unregister(this);
    await _safeClose(_taskDatabase);
    await _safeClose(_recordsDatabase);
    await _safeClose(_partnerDatabase);
    final ObsDatabase? obs = _obsDatabase;
    if (obs != null) {
      await _safeClose(obs);
    }
  }

  static Future<void> _safeClose(dynamic database) async {
    try {
      await database.close();
    } catch (_) {
      // 已关闭的 Drift 实例重复关闭容错，避免影响其余句柄释放。
    }
  }
}

/// 数据层的运行态句柄。
class PartnerDataLayer {
  PartnerDataLayer({
    required this.filesDir,
    required TaskDatabase taskDatabase,
    required RecordsDatabase recordsDatabase,
    required PartnerDatabase partnerDatabase,
    required this.memoryStore,
    required this.jail,
    required this.personaKeys,
    HotReloadableDatabaseGroup? databaseGroup,
    ObsDatabase? obsDatabase,
  }) : databaseGroup =
           databaseGroup ??
           HotReloadableDatabaseGroup(
             filesDir: filesDir,
             taskDatabase: taskDatabase,
             recordsDatabase: recordsDatabase,
             partnerDatabase: partnerDatabase,
             obsDatabase: obsDatabase,
           );

  /// App 私有目录绝对路径（`filesDir`）。
  final String filesDir;

  /// 四套 Drift 数据库的可热重连分组。
  final HotReloadableDatabaseGroup databaseGroup;

  TaskDatabase get taskDatabase => databaseGroup.taskDatabase;
  RecordsDatabase get recordsDatabase => databaseGroup.recordsDatabase;
  PartnerDatabase get partnerDatabase => databaseGroup.partnerDatabase;
  ObsDatabase? get obsDatabase => databaseGroup.obsDatabase;

  /// 心智 MD 的写入器（唯一写入口，见 `MemoryStore`）。
  final MemoryStore memoryStore;

  /// 路径 jail（personaKey 白名单已按 [personaKeys] 装配）。
  final MemoryPathJail jail;

  /// 当前 pack 的 persona key 集合。
  final Set<String> personaKeys;

  /// 挂载观察库 `ObsDatabase`，使其随热恢复流程同步关闭与重连。
  void attachObsDatabase(
    ObsDatabase database, {
    ObsDatabase Function()? reopen,
  }) {
    databaseGroup.attachObsDatabase(database, reopen: reopen);
  }

  Future<void> close() => databaseGroup.close();
}

/// 启动数据层。
///
/// [personaKeys] 由调用方从 persona 资产清单给出（当前只有 `dafeiyu`）。
/// **传空集等于关掉整个心智写入能力**（jail 会拒绝所有 persona），
/// 所以这里对空集显式报错——静默的空集会让「记忆写不进去」变成一个查不出原因的现象。
Future<PartnerDataLayer> bootstrapPartnerDataLayer({
  required String filesDir,
  required Set<String> personaKeys,
  DateTime Function()? clock,
  bool seedBuiltinNoteType = false,
}) async {
  if (personaKeys.isEmpty) {
    throw StateError('personaKeys 不能为空：空集会关闭全部心智写入');
  }

  // ---- 1. 建齐物理布局 ----
  for (final String root in PartnerPaths.productRoots) {
    Directory(p.join(filesDir, root)).createSync(recursive: true);
  }
  for (final String key in personaKeys) {
    final Directory personaDir = Directory(
      p.join(filesDir, PartnerPaths.personasDir, key),
    );
    personaDir.createSync(recursive: true);
    // 白名单目录一次建齐：先建好形状，写入时就只剩"写哪个文件"的问题，
    // 不必在每个写入路径上各自判断"目录在不在"。
    for (final MemoryArea area in MemoryArea.values) {
      if (!area.isDirectory) continue;
      Directory(p.join(personaDir.path, area.segment)).createSync();
    }
    // journal/revisions 是唯一允许的两级嵌套。
    Directory(
      p.join(personaDir.path, 'journal', 'revisions'),
    ).createSync(recursive: true);
  }

  // ---- 2. 打开三个库（并装配热重连工厂）----
  TaskDatabase openTask() =>
      TaskDatabase(openDbFile(file: dbFileFor(filesDir, PartnerDb.task)));
  RecordsDatabase openRecords() =>
      RecordsDatabase(openDbFile(file: dbFileFor(filesDir, PartnerDb.records)));
  PartnerDatabase openPartner() =>
      PartnerDatabase(openDbFile(file: dbFileFor(filesDir, PartnerDb.partner)));
  ObsDatabase openObs() =>
      ObsDatabase(openDbFile(file: dbFileFor(filesDir, PartnerDb.obs)));

  final TaskDatabase taskDb = openTask();
  final RecordsDatabase recordsDb = openRecords();
  final PartnerDatabase partnerDb = openPartner();

  // 首个查询会触发 onCreate/onUpgrade。这里显式跑一次，把失败前移到启动期。
  await taskDb.customSelect('SELECT 1').get();
  await recordsDb.customSelect('SELECT 1').get();
  await partnerDb.customSelect('SELECT 1').get();
  // 按需幂等预置内置 `note` 记录类型种子（INSERT OR IGNORE，不改 schemaVersion）。
  if (seedBuiltinNoteType) {
    await ensureBuiltinNoteRecordTypeSeeded(recordsDb, clock: clock);
  }

  final HotReloadableDatabaseGroup dbGroup = HotReloadableDatabaseGroup(
    filesDir: filesDir,
    taskDatabase: taskDb,
    recordsDatabase: recordsDb,
    partnerDatabase: partnerDb,
    reopenTask: openTask,
    reopenRecords: openRecords,
    reopenPartner: openPartner,
    reopenObs: openObs,
  );
  HotReloadableDatabaseGroup.register(dbGroup);

  final MemoryPathJail jail = MemoryPathJail(
    personasRoot: p.join(filesDir, PartnerPaths.personasDir),
    allowedPersonaKeys: personaKeys,
  );

  // ---- 3. 目录白名单扫描（M7 运行期判据）----
  for (final String key in personaKeys) {
    final List<String> violations = MemoryWhitelist.scanViolations(
      Directory(p.join(filesDir, PartnerPaths.personasDir, key)),
    );
    if (violations.isNotEmpty) {
      // 不抛：一个多余的文件不该阻止应用启动。但必须留痕——
      // 静默忽略等于让白名单变成一句空话。
      AppLogger.instance.w(
        '心智目录白名单违规 persona=$key count=${violations.length} '
        'items=${violations.take(5).join(',')}',
        tag: LogTag.db,
      );
    }
  }

  final String personasRootPath = p.join(filesDir, PartnerPaths.personasDir);
  final String sharedUserRootPath = p.join(filesDir, PartnerPaths.userDir);
  await Directory(
    p.join(sharedUserRootPath, PartnerPaths.userPortraitSubdir),
  ).create(recursive: true);
  await PortraitStore.migrateLegacyPortraits(
    personasRoot: personasRootPath,
    sharedUserRoot: sharedUserRootPath,
    personaKeys: personaKeys,
  );

  AppLogger.instance.i(
    '数据层就绪 dbs=${PartnerPaths.allDbFileNames.length} '
    'personas=${personaKeys.length}',
    tag: LogTag.db,
  );

  return PartnerDataLayer(
    filesDir: filesDir,
    taskDatabase: taskDb,
    recordsDatabase: recordsDb,
    partnerDatabase: partnerDb,
    databaseGroup: dbGroup,
    memoryStore: MemoryStore(
      personasRoot: personasRootPath,
      sharedUserRoot: sharedUserRootPath,
      jail: jail,
      clock: clock,
    ),
    jail: jail,
    personaKeys: personaKeys,
  );
}

/// 当前 pack 的 persona key 清单。
///
/// 内置「大肥鱼（dafeiyu）」与「极其猫（jiqimao）」两套独立生产人格。
const Set<String> kBundledPersonaKeys = <String>{'dafeiyu', 'jiqimao'};
