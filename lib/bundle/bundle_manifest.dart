/// bundle manifest：字段集、读写与**计数一致性**（契约 `10` §10.2.4；P1、P6、P14）。
///
/// ## manifest 是什么
///
/// 它是包的**自描述**：一个不认识本应用的审计 Agent，只读 manifest 就要能判断
/// 「这个包完整吗、导的是什么、能不能信」。所以它只放**计数与版本**，
/// 不放正文摘录（§10.2.4 原文：「`memoryCoverage` 不得写成『心智摘要』或
/// 任何正文摘录：manifest 只放计数与版本，不放内容」）。
///
/// ## 单一真源纪律
///
/// §10.2.1：「`引擎/sessions/` 不设独立索引，会话清单与伙伴会话的对应关系只写
/// 在 `manifest.engineSessions` 一处；目录清单也只写在 manifest 一处」。
/// 所以本文件是**唯一**的清单来源——导出时先写 manifest 再写文件、导入时
/// 先读 manifest 再校验文件，两侧都不得各自维护一份路径表。
///
/// ## 为什么字段用 `String` 键而不是强类型字段的 map
///
/// manifest 必须能被外部工具读（P8 的四问），它的键名是契约文字（
/// `dshpartner.schemaVersions` 这类带点号的键在 YAML 里就是一个字符串）。
/// 强类型化会把「键名」变成「字段名」，那时契约改名与代码改名就成了两件事。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:yaml/yaml.dart';

import '../data/db/db_names.dart';

/// 布局版本（§10.2.4：`bundleLayoutVersion`）。
///
/// **2**：路径闭集多了第 36 条 `memory/portrait/<日期>.md`（每日画像快照）。
/// **3**：又多了两条——用户共享区的每日画像 `用户/portrait/<日期>.md` 与
/// 可携表 `伙伴/portable/<tableName>.jsonl`。
///
/// 布局变了就必须升版本——同一个版本号下容纳两套布局，§10.1.4 的
/// 「不承诺新版读旧版」就失去判据：v3 的包会被 v2 的应用当成读数成功、
/// 然后在 `_verifyPathCoverage` 里以 `no_pattern` 整包拒绝，现象难查。
/// 心智 front-matter 的形状没变，故 [kMemoryFormatVersion] 不动。
const int kBundleLayoutVersion = 3;

/// 心智 front-matter 格式版本（§10.2.4 的 `memoryFormatVersion`）。
///
/// 与 `04` §4.2.2 的格式版本同源。导入侧按它决定校验器分支；不匹配走
/// 「不承诺读旧版」边界（§10.1.4）——**不降级**、不猜。
const int kMemoryFormatVersion = 1;

/// manifest 里**随时间变化**的键。
///
/// P2 的判据是「两次导出 `diff`（剔除 `exportedAt` / `bundleId` 等时间字段）
/// 路径稳定」。这份清单就是「等时间字段」的可执行定义——把剔除规则写成
/// 常量，测试与导出侧才对得上，不会出现「测试剔了三个键、导出多写一个
/// 时间戳」的假通过。
abstract final class BundleManifestTimeKeys {
  /// **子树根**口径：一条键命中即连带整棵子树（`auditLogs` 覆盖
  /// `auditLogs.windowStart`、`auditLogs.files.app-20261106.log` …）。
  ///
  /// 为什么 `auditLogs` 整块是时间字段：`windowStart` = 导出时刻 - 窗口、
  /// `windowEnd` = 导出时刻、`files` 的键名带日期戳。P8 缺陷 5 修好后这个块
  /// 才第一次非 null——它按定义随导出时刻变化，不是内容差异。
  static const List<String> keys = <String>[
    'exportedAt',
    'bundleId',
    'auditLogs',
    // **同时列出会被扁平化比较逐条命中的子键名**。
    //
    // 为什么根 `auditLogs` 还不够：`roundtrip_equivalence_test.dart` 与
    // `export_roundtrip_test.dart` 的 P2 判据把 manifest 压成扁平键
    // （`auditLogs.windowStart`）后与这份清单做**精确**差集。只写根会让
    // 两个子键露成「非时间键差异」——那是缺陷 5 修好后必然出现的一对：
    // 两次导出的窗口起点/终点按定义就不同。
    'auditLogs.windowStart',
    'auditLogs.windowEnd',
    'engine.exportedAt',
  ];

  /// [key] 是否落在时间字段（或其子树）里。
  ///
  /// 用子树判定而不是 `Set.contains`：`auditLogs.windowStart` 这种子键名
  /// 在旧的精确匹配实现里永远匹配不到（那是缺陷 5 修好后暴露的第二个坑）。
  static bool covers(String key) {
    for (final String root in keys) {
      if (key == root) return true;
      if (key.startsWith('$root.') || key.startsWith('$root[')) return true;
    }
    return false;
  }

  /// 把 [keys] 里还以「子键名」形态存在的条目标成子树根。
  ///
  /// 供**测试**用：`roundtrip_equivalence_test.dart` 把一遍扁平的
  /// `differences` 与这份清单做精确匹配，子键名会露成「非时间键差异」。
  /// 本方法把这些名字归一成它们的子树根，测试侧不必各写一遍前缀规则。
  static Set<String> normalize(Iterable<String> flattenedKeys) {
    final Set<String> out = <String>{};
    for (final String key in flattenedKeys) {
      String matched = key;
      for (final String root in keys) {
        if (key == root ||
            key.startsWith('$root.') ||
            key.startsWith('$root[')) {
          matched = root;
          break;
        }
      }
      out.add(matched);
    }
    return out;
  }

  /// [flattenedKeys] 里**不属于**时间字段的那些（去重后）。
  ///
  /// 这是两份 P2 判据真正需要的东西：`(flatDiff - timeKeys)` 在子键名参与
  /// 比较时永远非空（清单写的是根 `auditLogs`、差异给的是
  /// `auditLogs.windowStart`）。把判定收在这里，测试与生产共用一套前缀规则，
  /// 不会出现「导出侧认为是时间字段、测试侧认为不是」的分叉。
  static Set<String> nonTimeKeys(Iterable<String> flattenedKeys) => <String>{
    for (final String key in flattenedKeys)
      if (!covers(key)) key,
  };
}

/// 一次导出的对象计数（manifest `domains` 段的形状）。
class BundleDomainCounts {
  BundleDomainCounts({
    this.tasks = 0,
    this.taskLists = 0,
    this.taskGroups = 0,
    this.reminderOverrides = 0,
    Map<String, int>? recordsByType,
    Map<String, int>? recordsByKind,
    this.recordTypes = 0,
    this.files = 0,
    this.attachments = 0,
    this.sessions = 0,
    this.planRows = 0,
    this.outreachRows = 0,
    this.observationRows = 0,
    this.capabilities = 0,
    this.engineActions = 0,
    this.skillInstallations = 0,
    this.focusSessions = 0,
  }) : recordsByType = recordsByType ?? <String, int>{},
       recordsByKind = recordsByKind ?? <String, int>{};

  int tasks;
  int taskLists;
  int taskGroups;
  int reminderOverrides;

  /// 记录按 `typeKey` 分列（§10.2.4 原文「records 按 type/kind 分列」）。
  final Map<String, int> recordsByType;

  /// 记录按 `kind` 分列。`kind` 为 null 的记录落在键 `"(none)"` 上——
  /// **不折叠成 `memo`**（§12.6.1：null 是「没填」，不是「填了 memo」）。
  final Map<String, int> recordsByKind;

  int recordTypes;
  int files;
  int attachments;
  int sessions;
  int planRows;
  int outreachRows;
  int observationRows;
  int capabilities;
  int engineActions;
  int skillInstallations;
  int focusSessions;

  int get recordsTotal => recordsByType.values.fold(0, (int a, int b) => a + b);

  Map<String, Object?> toJson() => <String, Object?>{
    'tasks': tasks,
    'taskLists': taskLists,
    'taskGroups': taskGroups,
    'reminderOverrides': reminderOverrides,
    'records': <String, Object?>{
      'total': recordsTotal,
      'byType': _sorted(recordsByType),
      'byKind': _sorted(recordsByKind),
    },
    'recordTypes': recordTypes,
    'files': files,
    'attachments': attachments,
    'sessions': sessions,
    'plans': planRows,
    'outreach': outreachRows,
    'observations': observationRows,
    'capabilities': capabilities,
    'engineActions': engineActions,
    'skillInstallations': skillInstallations,
    'focusSessions': focusSessions,
  };

  static BundleDomainCounts fromJson(Map<String, Object?> json) {
    final Map<String, Object?> records =
        (json['records'] as Map?)?.cast<String, Object?>() ??
        <String, Object?>{};
    return BundleDomainCounts(
      tasks: _int(json['tasks']),
      taskLists: _int(json['taskLists']),
      taskGroups: _int(json['taskGroups']),
      reminderOverrides: _int(json['reminderOverrides']),
      recordsByType: _intMap(records['byType']),
      recordsByKind: _intMap(records['byKind']),
      recordTypes: _int(json['recordTypes']),
      files: _int(json['files']),
      attachments: _int(json['attachments']),
      sessions: _int(json['sessions']),
      planRows: _int(json['plans']),
      outreachRows: _int(json['outreach']),
      observationRows: _int(json['observations']),
      capabilities: _int(json['capabilities']),
      engineActions: _int(json['engineActions']),
      skillInstallations: _int(json['skillInstallations']),
      focusSessions: _int(json['focusSessions']),
    );
  }

  static Map<String, int> _intMap(Object? raw) {
    if (raw is! Map) return <String, int>{};
    final Map<String, int> out = <String, int>{};
    for (final MapEntry<Object?, Object?> e in raw.entries) {
      final Object? v = e.value;
      if (e.key is String && v is int) out[e.key! as String] = v;
    }
    return out;
  }

  static Map<String, int> _sorted(Map<String, int> input) {
    final List<String> keys = input.keys.toList(growable: false)..sort();
    return <String, int>{for (final String k in keys) k: input[k]!};
  }

  static int _int(Object? v) => v is int ? v : 0;
}

/// 一个 persona 的心智覆盖计数（§10.2.4 的 `memoryCoverage`）。
///
/// **只放计数**：按 `type` 与 `status` 分列的**对象数**、journal 事件条数、
/// revisions 文件数。正文一个字都不进来。
class MemoryCoverage {
  MemoryCoverage({
    required this.personaKey,
    Map<String, int>? byType,
    Map<String, int>? byStatus,
    this.journalEvents = 0,
    this.revisionFiles = 0,
    this.objectFiles = 0,
  }) : byType = byType ?? <String, int>{},
       byStatus = byStatus ?? <String, int>{};

  final String personaKey;

  /// `type` → 对象数（六类 L3 + L1 段）。
  final Map<String, int> byType;

  /// `status` → 对象数。
  final Map<String, int> byStatus;

  /// `journal/events.md` 的事件行数（空行不计）。
  final int journalEvents;

  /// `journal/revisions/**` 的文件总数（逐 revision）。
  final int revisionFiles;

  /// 心智对象文件总数（不含 SOUL/MEMORY/self_state 三个载体）。
  final int objectFiles;

  Map<String, Object?> toJson() => <String, Object?>{
    'personaKey': personaKey,
    'byType': _sorted(byType),
    'byStatus': _sorted(byStatus),
    'journalEvents': journalEvents,
    'revisionFiles': revisionFiles,
    'objectFiles': objectFiles,
  };

  static MemoryCoverage fromJson(Map<String, Object?> json) => MemoryCoverage(
    personaKey: (json['personaKey'] as String?) ?? '',
    byType: _intMap(json['byType']),
    byStatus: _intMap(json['byStatus']),
    journalEvents: (json['journalEvents'] as int?) ?? 0,
    revisionFiles: (json['revisionFiles'] as int?) ?? 0,
    objectFiles: (json['objectFiles'] as int?) ?? 0,
  );

  static Map<String, int> _intMap(Object? raw) {
    if (raw is! Map) return <String, int>{};
    final Map<String, int> out = <String, int>{};
    for (final MapEntry<Object?, Object?> e in raw.entries) {
      final Object? v = e.value;
      if (e.key is String && v is int) out[e.key! as String] = v;
    }
    return out;
  }

  static Map<String, int> _sorted(Map<String, int> input) {
    final List<String> keys = input.keys.toList(growable: false)..sort();
    return <String, int>{for (final String k in keys) k: input[k]!};
  }
}

/// manifest 的内存形态。
///
/// 字段集按 §10.2.4 + `分章稿` §5.3.3 逐项。
class BundleManifest {
  BundleManifest({
    required this.bundleId,
    required this.exportedAt,
    required this.timezone,
    required this.appVersion,
    required this.appBuild,
    required this.schemaVersions,
    required this.domains,
    required this.idNamespace,
    required this.softDeletePolicy,
    required this.relationPolicyVersion,
    required this.engineCoverage,
    required this.memoryCoverage,
    this.engineSessions = const <EngineSessionEntry>[],
    this.auditLogs,
    this.modelRouteSnapshot,
    this.containsRawEngineLogs = false,
    this.memoryFormatVersion = kMemoryFormatVersion,
    this.layoutVersion = kBundleLayoutVersion,
    this.portableTables = const <String, int>{},
    this.pathManifest = const <String>[],
    this.uncarriedSources = const <UncarriedSourceEntry>[],
    this.knownGaps = const <String>[],
  });

  /// 包身份（导出时铸，所以「两次导出」必然不同，见
  /// [BundleManifestTimeKeys]）。
  final String bundleId;

  /// 导出时刻（UTC，另记 [timezone]）。
  final DateTime exportedAt;

  /// 设备时区（如 `Asia/Shanghai`）。
  final String timezone;

  final String appVersion;
  final String appBuild;

  /// `dshpartner.schemaVersions`：三个库各自的版本。
  final Map<String, int> schemaVersions;

  final BundleDomainCounts domains;

  /// `idNamespace`：三域各自的命名空间。
  final Map<String, String> idNamespace;

  /// `excluded`（默认）或 `included_tombstone`。
  final String softDeletePolicy;

  final String relationPolicyVersion;

  /// `carried` / `declined` / `unavailable`。
  final String engineCoverage;

  /// 已携带的引擎会话（§10.2.1：清单只写这里）。
  final List<EngineSessionEntry> engineSessions;

  /// 每个 personaKey 的心智覆盖。
  final List<MemoryCoverage> memoryCoverage;

  final int memoryFormatVersion;
  final int layoutVersion;

  /// 可携表逐表**导出行数**（键是 SQLite 表名，见 `lib/bundle/portable_tables.dart`）。
  ///
  /// **与 `domains` 的分工**：`domains` 按对象类计数（任务、记录、会话…），
  /// 这里按表计数。两套口径不能互相替代——`domains.sessions` 记的是会话索引
  /// 行数，而 `session_history` 是逐事件行数，差一个量级。
  ///
  /// 空表也要出现（值为 0）：缺键与空表在读者眼里是两件事，前者是「这张表
  /// 没进包」，后者是「进了包但确实没有行」。
  final Map<String, int> portableTables;

  /// `auditLogs` / `redaction`（§10.2.6）。
  final AuditLogsBlock? auditLogs;

  /// 引擎侧当前模型路由的**只读快照**（不含密钥）。
  final String? modelRouteSnapshot;

  /// 日志目录是否含引擎原始日志（§10.2.6：显式勾选时必须标 true）。
  final bool containsRawEngineLogs;

  /// 本次导出实际写出的路径（相对，已替换占位段）。
  ///
  /// **不是** `BundlePaths.all` 那 36 条模式的副本：它是实物清单，用于 P1
  /// 「导出一次 → 包内 36 条路径全在」的逐条核对，以及「目录清单只写在
  /// manifest 一处」这条口径。
  final List<String> pathManifest;

  /// `sources` 里指向**包外**、本包未携带的 `file:` 项（P8 缺陷 10）。
  ///
  /// §10.1.2 允许 `sources` 引用包外文件，但 §10.2.4 要求包内对象能被外部
  /// 审计定位：一条指向包外的来源如果不登记，读者会把「没带」读成「不存在」。
  final List<UncarriedSourceEntry> uncarriedSources;

  /// `readingGuide.knownGaps`：包内已知缺口的**一句话说明**（读者指南位）。
  ///
  /// 门禁 `check_bundle_selfdescription.py` 的 S12 只认两个位置：这个字段
  /// （`readingGuide.knownGaps` 或顶层 `knownGaps`）与 `日志/读者指南.md`。
  /// 放在这里的好处是它随 manifest 一起过 `contentHash`，缺口被改了看得见。
  final List<String> knownGaps;

  /// 转成 YAML 友好的 map（键名逐字按契约）。
  Map<String, Object?> toJson() => <String, Object?>{
    'bundleLayoutVersion': layoutVersion,
    'bundleId': bundleId,
    'app': <String, Object?>{'version': appVersion, 'build': appBuild},
    'dshpartner': <String, Object?>{
      'schemaVersions': <String, Object?>{
        'task': schemaVersions['task'],
        'records': schemaVersions['records'],
        'partner': schemaVersions['partner'],
      },
      'idNamespace': idNamespace,
    },
    'domains': domains.toJson(),
    'exportedAt': exportedAt.toUtc().toIso8601String(),
    'timezone': timezone,
    'softDeletePolicy': softDeletePolicy,
    'relationPolicyVersion': relationPolicyVersion,
    'engine.modelRoute': modelRouteSnapshot,
    'engineCoverage': engineCoverage,
    'engineSessions': <Object?>[
      for (final EngineSessionEntry e in engineSessions) e.toJson(),
    ],
    'memoryCoverage': <Object?>[
      for (final MemoryCoverage c in memoryCoverage) c.toJson(),
    ],
    'memoryFormatVersion': memoryFormatVersion,
    'portableTables': <String, Object?>{
      for (final String name in (portableTables.keys.toList()..sort()))
        name: portableTables[name],
    },
    'auditLogs': auditLogs?.toJson(),
    'redaction': <String, Object?>{
      'userContentInLogs': false,
      'containsRawEngineLogs': containsRawEngineLogs,
    },
    'paths': <String>[...pathManifest]..sort(),
    'uncarriedSources': <Object?>[
      for (final UncarriedSourceEntry e in uncarriedSources) e.toJson(),
    ],
    'knownGaps': <Object?>[...knownGaps],
  };

  /// 序列化为 YAML 文本。
  ///
  /// **不用 `yaml` 包的 `writeYaml` 理由**：它不做键序控制，而 manifest 的
  /// 键序必须稳定（否则两次导出的 manifest 除时间字段外也不同，P2 直接失败）。
  /// 这里手写一个受限 YAML 发射器：只支持 map / list / 标量，键序即插入序。
  String toYaml() => _YamlWriter().write(toJson());

  /// 从 YAML 文本解析。
  ///
  /// **失败即抛**（`FormatException` 或其子类）：§10.5.1 第 1 条要求坏包
  /// fail-closed，而「尽量解析出半个 manifest」正是零写入判据的反面。
  static BundleManifest fromYaml(String text) {
    final Object? decoded;
    try {
      decoded = loadYaml(text);
    } on YamlException catch (error) {
      throw FormatException('manifest 不是合法 YAML：${error.message}');
    }
    if (decoded is! Map) {
      throw const FormatException('manifest 顶层必须是 mapping');
    }
    return fromJson(decoded.cast<Object?, Object?>());
  }

  static BundleManifest fromJson(Map<Object?, Object?> raw) {
    final Map<String, Object?> json = raw.map(
      (Object? k, Object? v) => MapEntry<String, Object?>('$k', v),
    );
    final Map<String, Object?> app =
        (json['app'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
    final Map<String, Object?> dshpartner =
        (json['dshpartner'] as Map?)?.cast<String, Object?>() ??
        <String, Object?>{};
    final Map<String, Object?> domains =
        (json['domains'] as Map?)?.cast<String, Object?>() ??
        <String, Object?>{};
    final Map<String, Object?> schemaVersions =
        (dshpartner['schemaVersions'] as Map?)?.cast<String, Object?>() ??
        <String, Object?>{};
    final Map<String, Object?> idNamespace =
        (dshpartner['idNamespace'] as Map?)?.cast<String, Object?>() ??
        <String, Object?>{};
    final DateTime? exportedAt = DateTime.tryParse(
      (json['exportedAt'] as String?) ?? '',
    );
    if (exportedAt == null) {
      throw const FormatException('manifest 缺 exportedAt 或不是 ISO8601');
    }
    final String bundleId = (json['bundleId'] as String?) ?? '';
    if (bundleId.isEmpty) {
      throw const FormatException('manifest 缺 bundleId');
    }
    final Object? paths = json['paths'];
    return BundleManifest(
      bundleId: bundleId,
      exportedAt: exportedAt,
      timezone: (json['timezone'] as String?) ?? 'UTC',
      appVersion: (app['version'] as String?) ?? '',
      appBuild: (app['build'] as String?) ?? '',
      schemaVersions: <String, int>{
        for (final MapEntry<Object?, Object?> e in schemaVersions.entries)
          if (e.value is int) '${e.key}': e.value! as int,
      },
      domains: BundleDomainCounts.fromJson(domains),
      idNamespace: <String, String>{
        for (final MapEntry<Object?, Object?> e in idNamespace.entries)
          if (e.value is String) '${e.key}': e.value! as String,
      },
      softDeletePolicy: (json['softDeletePolicy'] as String?) ?? 'excluded',
      relationPolicyVersion: (json['relationPolicyVersion'] as String?) ?? 'v1',
      engineCoverage: (json['engineCoverage'] as String?) ?? 'unavailable',
      engineSessions: <EngineSessionEntry>[
        for (final Object? item
            in (json['engineSessions'] as List?) ?? const <Object?>[])
          if (item is Map)
            EngineSessionEntry.fromJson(item.cast<Object?, Object?>()),
      ],
      memoryCoverage: <MemoryCoverage>[
        for (final Object? item
            in (json['memoryCoverage'] as List?) ?? const <Object?>[])
          if (item is Map)
            MemoryCoverage.fromJson(item.cast<String, Object?>()),
      ],
      auditLogs: json['auditLogs'] is Map
          ? AuditLogsBlock.fromJson(
              (json['auditLogs']! as Map).cast<Object?, Object?>(),
            )
          : null,
      modelRouteSnapshot: json['engine.modelRoute'] as String?,
      containsRawEngineLogs:
          ((json['redaction'] as Map?)?['containsRawEngineLogs'] as bool?) ??
          false,
      memoryFormatVersion:
          (json['memoryFormatVersion'] as int?) ?? kMemoryFormatVersion,
      portableTables: _readPortableTables(json['portableTables']),
      layoutVersion:
          (json['bundleLayoutVersion'] as int?) ?? kBundleLayoutVersion,
      pathManifest: <String>[
        for (final Object? p in (paths as List?) ?? const <Object?>[])
          if (p is String) p,
      ],
      uncarriedSources: <UncarriedSourceEntry>[
        for (final Object? item
            in (json['uncarriedSources'] as List?) ?? const <Object?>[])
          if (item is Map)
            UncarriedSourceEntry.fromJson(item.cast<Object?, Object?>()),
      ],
      knownGaps: <String>[
        for (final Object? g
            in (json['knownGaps'] as List?) ?? const <Object?>[])
          if (g is String) g,
      ],
    );
  }

  /// 读 `portableTables` 块：**缺省返回空表，不抛**。
  ///
  /// 旧包（v2 及更早）没有这个键，读它时抛错会让「读旧包」从「不承诺支持」
  /// 变成「解析崩溃」；而缺键本身是合法状态，交由导入侧按「包内没有可携表」
  /// 处理。
  static Map<String, int> _readPortableTables(Object? raw) {
    if (raw is! Map) return <String, int>{};
    return <String, int>{
      for (final MapEntry<Object?, Object?> e in raw.entries)
        if (e.value is int) '${e.key}': e.value! as int,
    };
  }

  /// 内容 hash（**剔除时间键**后算）。
  ///
  /// 用途：P2 的「两次导出 contentSha256 往返一致」。时间字段按
  /// [BundleManifestTimeKeys] 剔除——它把「剔除规则」变成可执行代码，
  /// 而不是每条测试各自写一遍 `..remove('exportedAt')`。
  String contentHash() {
    final Map<String, Object?> json = Map<String, Object?>.of(toJson());
    final Map<String, Object?> stripped = <String, Object?>{
      for (final MapEntry<String, Object?> e in json.entries)
        if (!BundleManifestTimeKeys.covers(e.key)) e.key: e.value,
    };
    final String canonical = _canonicalJson(stripped);
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  /// 校验 manifest 与 schemaVersion 声明是否与本机一致。
  ///
  /// §10.1.4「不承诺新版读取旧版 bundle」的落点：**布局版本或心智格式版本
  /// 不匹配即拒绝**，不降级、不猜。
  List<String> validateAgainstLocal() {
    final List<String> problems = <String>[];
    if (layoutVersion != kBundleLayoutVersion) {
      problems.add('layoutVersion:$layoutVersion!= $kBundleLayoutVersion');
    }
    if (memoryFormatVersion != kMemoryFormatVersion) {
      problems.add(
        'memoryFormatVersion:$memoryFormatVersion!= $kMemoryFormatVersion',
      );
    }
    for (final PartnerDb db in <PartnerDb>[
      PartnerDb.task,
      PartnerDb.records,
      PartnerDb.partner,
    ]) {
      final int? declared = schemaVersions[db.suffix];
      if (declared == null) {
        problems.add('schemaVersions.missing:${db.suffix}');
      }
    }
    return problems;
  }
}

/// 一个引擎会话条目（§10.2.1 的 `engineSessions`）。
///
/// **它同时承担「会话清单」与「与伙伴会话的对应关系」两件事**：
/// §10.2.1 明令 `引擎/sessions/` 不设独立索引，所以这张表是唯一来源。
class EngineSessionEntry {
  const EngineSessionEntry({
    required this.sessionId,
    required this.partnerSessionId,
    required this.containsSubtree,
    this.zipSha256,
  });

  final String sessionId;

  /// 对应的伙伴会话 id（可为空：有些引擎会话没有伙伴会话）。
  final String? partnerSessionId;

  /// 是否含子树。
  final bool containsSubtree;

  /// ZIP 的 sha256（用于导入侧校验；缺失表示「声明了但没带」）。
  final String? zipSha256;

  Map<String, Object?> toJson() => <String, Object?>{
    'sessionId': sessionId,
    'partnerSessionId': partnerSessionId,
    'containsSubtree': containsSubtree,
    'zipSha256': zipSha256,
  };

  static EngineSessionEntry fromJson(Map<Object?, Object?> json) =>
      EngineSessionEntry(
        sessionId: '${json['sessionId'] ?? ''}',
        partnerSessionId: json['partnerSessionId'] as String?,
        containsSubtree: (json['containsSubtree'] as bool?) ?? false,
        zipSha256: json['zipSha256'] as String?,
      );
}

/// 一条「`sources` 指向包外、本包未携带」的登记（P8 缺陷 10）。
///
/// 三个字段缺一不可：**哪个对象**（`objectId`）、**指向哪**（`source`）、
/// **为什么没带**（`reason`）。只登记路径等于给读者一个无法处理的告警——
/// 他不知道这是「按契约允许的未携带」还是「导出时读不到原件」。
class UncarriedSourceEntry {
  const UncarriedSourceEntry({
    required this.objectId,
    required this.source,
    required this.reason,
  });

  /// 引用它的心智对象 id。
  final String objectId;

  /// 原样的来源串（含 `file:` 前缀）。
  final String source;

  /// 未携带的原因（一句话，不含路径原文之外的信息）。
  final String reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'objectId': objectId,
    'source': source,
    'reason': reason,
  };

  static UncarriedSourceEntry fromJson(Map<Object?, Object?> json) =>
      UncarriedSourceEntry(
        objectId: '${json['objectId'] ?? ''}',
        source: '${json['source'] ?? ''}',
        reason: '${json['reason'] ?? ''}',
      );
}

/// `auditLogs` 块（§10.2.6）。
class AuditLogsBlock {
  const AuditLogsBlock({
    required this.dirName,
    required this.windowStart,
    required this.windowEnd,
    required this.files,
    required this.containsRawEngineLogs,
    this.userContentInLogs = false,
  });

  /// 日志目录名（与 bundle 同级，默认 `日志`）。
  final String dirName;
  final DateTime windowStart;
  final DateTime windowEnd;

  /// 文件名 → sha256。
  final Map<String, String> files;

  final bool containsRawEngineLogs;
  final bool userContentInLogs;

  Map<String, Object?> toJson() => <String, Object?>{
    'dirName': dirName,
    'windowStart': windowStart.toUtc().toIso8601String(),
    'windowEnd': windowEnd.toUtc().toIso8601String(),
    'files': <String, Object?>{...files},
    'containsRawEngineLogs': containsRawEngineLogs,
    'userContentInLogs': userContentInLogs,
  };

  static AuditLogsBlock fromJson(Map<Object?, Object?> json) {
    final Map<String, Object?> files =
        (json['files'] as Map?)?.cast<String, Object?>() ?? <String, Object?>{};
    return AuditLogsBlock(
      dirName: (json['dirName'] as String?) ?? '日志',
      windowStart:
          DateTime.tryParse((json['windowStart'] as String?) ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      windowEnd:
          DateTime.tryParse((json['windowEnd'] as String?) ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      files: <String, String>{
        for (final MapEntry<Object?, Object?> e in files.entries)
          if (e.value is String) '${e.key}': e.value! as String,
      },
      containsRawEngineLogs: (json['containsRawEngineLogs'] as bool?) ?? false,
      userContentInLogs: (json['userContentInLogs'] as bool?) ?? false,
    );
  }
}

/// 受限 YAML 发射器（map / list / 标量，键序即插入序）。
///
/// **为什么手写**：`package:yaml` 只解析不发射（发射在 `yaml_writer`，
/// 本工程未依赖）；而 manifest 的键序必须稳定（P2）。手写的代价是本文件
/// 必须自己处理转义——所以只支持 manifest 需要的四种标量，遇到别的类型
/// 直接抛，而不是悄悄 `toString()`（那会让一个 DateTime 变成不可解析的串）。
class _YamlWriter {
  String write(Object? value) {
    final StringBuffer out = StringBuffer();
    _writeValue(out, value, 0, isRoot: true);
    return out.toString();
  }

  void _writeValue(
    StringBuffer out,
    Object? value,
    int indent, {
    bool isRoot = false,
  }) {
    if (value is Map) {
      if (value.isEmpty) {
        out.writeln('${' ' * indent}{}');
        return;
      }
      for (final MapEntry<Object?, Object?> e in value.entries) {
        final String key = '${e.key}';
        out.write('${' ' * indent}$key:');
        final Object? v = e.value;
        if (v is Map) {
          if (v.isEmpty) {
            out.writeln(' {}');
          } else {
            out.writeln();
            _writeValue(out, v, indent + 2);
          }
        } else if (v is List) {
          if (v.isEmpty) {
            out.writeln(' []');
          } else {
            out.writeln();
            _writeValue(out, v, indent + 2);
          }
        } else {
          out.writeln(' ${_scalar(v)}');
        }
      }
      return;
    }
    if (value is List) {
      if (value.isEmpty) {
        out.writeln('${' ' * indent}[]');
        return;
      }
      for (final Object? item in value) {
        if (item is Map || item is List) {
          out.writeln('${' ' * indent}-');
          _writeValue(out, item, indent + 2);
        } else {
          out.writeln('${' ' * indent}- ${_scalar(item)}');
        }
      }
      return;
    }
    out.writeln('${' ' * indent}${_scalar(value)}');
  }

  String _scalar(Object? value) {
    if (value == null) return 'null';
    if (value is bool) return value ? 'true' : 'false';
    if (value is int) return value.toString();
    if (value is double) return value.toString();
    if (value is String) {
      if (value.isEmpty) return '""';
      if (_needsQuote(value)) return jsonEncode(value);
      return value;
    }
    throw ArgumentError('manifest 不支持的类型 ${value.runtimeType}');
  }

  bool _needsQuote(String text) {
    if (text == 'null' || text == 'true' || text == 'false') return true;
    if (num.tryParse(text) != null) return true;
    // **含 `: ` 必须加引号**：YAML 把 `- key: value` 解析成 mapping，
    // 于是 `knownGaps` 里一条普通说明会变成 `[{provenance: unrecorded…}]`
    // ——列表元素类型从 string 变成 map，读者拿到的形状与声明不符。
    // 这是 P8 缺陷 11 的 `provenance: unrecorded` 说明行首次落盘时暴露的。
    if (text.contains(': ')) return true;
    if (text.endsWith(':')) return true;
    return RegExp(r'''^[\s"'#\-?:,\[\]{}&*!|>%@`]|[\s:]$|[\r\n]''')
        .hasMatch(text);
  }
}

/// 键排序、无空白紧凑 JSON（manifest hash 的编码纪律）。
///
/// 与 `CanonicalJson.encode`（`lib/writechain/payload_hash.dart`）同一纪律，
/// **但不复用它**：那个是写链 payload 的规范化形状（有它自己的覆盖范围），
/// manifest 是另一份载荷，共用会让「改一处的规范化」同时改两处 hash 的含义。
String _canonicalJson(Object? value) {
  final StringBuffer out = StringBuffer();
  void write(Object? v) {
    if (v is Map) {
      final List<String> keys = v.keys.map((Object? k) => '$k').toList()
        ..sort();
      out.write('{');
      for (int i = 0; i < keys.length; i++) {
        if (i > 0) out.write(',');
        out.write(jsonEncode(keys[i]));
        out.write(':');
        write(v[keys[i]]);
      }
      out.write('}');
      return;
    }
    if (v is List) {
      out.write('[');
      for (int i = 0; i < v.length; i++) {
        if (i > 0) out.write(',');
        write(v[i]);
      }
      out.write(']');
      return;
    }
    out.write(jsonEncode(v));
  }

  write(value);
  return out.toString();
}
