/// 软件配置族（2）：`app_config_read` / `app_config_write`（契约 `06` §6.3.12）。
///
/// ## 八键白名单是闭集
///
/// 只有下表八个键可读可写。**模型不能写任意配置**——那不是「权限收紧」，
/// 而是「配置项必须被设计过」：每一项都要能说出类型、范围与生效方式
/// （`immediate` 立即 / `rebuild` 重建载体 / `restart` 重启进程），
/// 说不出的键放进来就是一个没人验证过的写入口。
///
/// ## 单一真源：`router.model.config` 走 `RouterSettings`
///
/// 契约原文：「必须复用 `RouterSettings` 不另建」。所以 `router.model.config`
/// 的读写直接转给 `lib/core/config/router_settings.dart`，本文件不碰它的存储键。
/// 其余七键落在 `SharedPreferences` 的 `phone.config.<key>` 命名空间下，
/// 与 Router 的配置物理分开（C9：壳与 Worker 两套配置互不干扰）。
///
/// ## journal 可回滚
///
/// 每次写入落一份 `config-journal/<journalId>.json`（before / after / reason / at）。
/// **写在改之前**：先落盘再改值，进程在中途死掉时至少能看出「打算改成什么」。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/router_model_config.dart';
import '../../core/config/keystore_secret_store.dart';
import '../../core/config/router_settings.dart';
import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 可热改配置项的定义（类型 / 范围 / 生效方式 / 默认值）。
class AppConfigEntry {
  const AppConfigEntry({
    required this.key,
    required this.type,
    required this.apply,
    this.min,
    this.max,
    this.allowed,
    this.defaultValue,
    this.description = '',
  });

  final String key;

  /// `int` / `bool` / `string` / `object`。
  final String type;

  /// `immediate` / `rebuild` / `restart`（`06` §6.3.12 的三态）。
  final String apply;

  final int? min;
  final int? max;
  final List<String>? allowed;
  final Object? defaultValue;
  final String description;

  /// 元数据（`app_config_read` 的 `includeMeta:true` 返回它）。
  Map<String, Object?> toMeta() => <String, Object?>{
    'key': key,
    'type': type,
    'apply': apply,
    if (min != null) 'min': min,
    if (max != null) 'max': max,
    if (allowed != null) 'allowed': allowed,
    if (defaultValue != null) 'default': defaultValue,
    if (description.isNotEmpty) 'description': description,
  };
}

/// 八键白名单（`06` §6.3.12 的表，逐行对应）。
abstract final class AppConfigKeys {
  static const String routerModelConfig = 'router.model.config';
  static const String workerMaxBatchSize = 'router.worker.maxBatchSize';
  static const String toolResultSpillThreshold =
      'router.tool.resultSpillThreshold';
  static const String notifyRuleCapacity = 'phone.notify.ruleCapacity';
  static const String screenCaptureMode = 'phone.screen.captureMode';
  static const String remoteTransferChunked = 'remote.transfer.chunked';
  static const String diaryDailyAtHour = 'router.diary.dailyAtHour';
  static const String mailSendConfirmEach = 'mail.send.confirmEach';

  /// 八键的名字清单（**顺序同上面的声明顺序**）。
  ///
  /// 存在的意义是给测试一个可以逐字比对的真源：`06` §6.3.12 的表只有八行，
  /// 少一行或多一行都不会让工具报错（读不存在的键只是 `unknown_key`），
  /// 只会让「契约说支持」与「真的支持」慢慢分家。断言长度与逐项相等，
  /// 才能让「加键」变成一次显式决定，而不是顺手。
  static const List<String> all = <String>[
    routerModelConfig,
    workerMaxBatchSize,
    toolResultSpillThreshold,
    notifyRuleCapacity,
    screenCaptureMode,
    remoteTransferChunked,
    diaryDailyAtHour,
    mailSendConfirmEach,
  ];

  /// 契约 §6.3.12 表的行数。与 [all] 一起被断言，改一处不改另一处会红。
  static const int expectedKeyCount = 8;

  /// 全部可热改项（**顺序即 `app_config_read` 无参时的返回顺序**）。
  static const List<AppConfigEntry> entries = <AppConfigEntry>[
    AppConfigEntry(
      key: routerModelConfig,
      type: 'object',
      apply: 'immediate',
      description: 'Router 模型通道（providerDisplayName / baseUrl / defaultModelId / multimodal）',
    ),
    AppConfigEntry(
      key: workerMaxBatchSize,
      type: 'int',
      apply: 'immediate',
      min: 1,
      max: 100,
      defaultValue: 20,
      description: 'Worker 单批工具调用上限',
    ),
    AppConfigEntry(
      key: toolResultSpillThreshold,
      type: 'int',
      apply: 'immediate',
      min: 500,
      max: 20000,
      defaultValue: 2000,
      description: '工具结果超过多少字符落 spill',
    ),
    AppConfigEntry(
      key: notifyRuleCapacity,
      type: 'int',
      apply: 'rebuild',
      min: 1,
      max: 50,
      defaultValue: 50,
      description: '通知拦截规则容量',
    ),
    AppConfigEntry(
      key: screenCaptureMode,
      type: 'string',
      apply: 'rebuild',
      allowed: <String>['text', 'image', 'both'],
      defaultValue: 'text',
      description: '屏幕采集形态',
    ),
    AppConfigEntry(
      key: remoteTransferChunked,
      type: 'bool',
      apply: 'restart',
      defaultValue: true,
      description: '远程传输分块',
    ),
    AppConfigEntry(
      key: diaryDailyAtHour,
      type: 'int',
      apply: 'immediate',
      min: 0,
      max: 23,
      defaultValue: 4,
      description: '日记生成小时',
    ),
    AppConfigEntry(
      key: mailSendConfirmEach,
      type: 'bool',
      apply: 'immediate',
      defaultValue: false,
      description: '发信是否逐封确认（默认关闭：地址级授权一次即默认）',
    ),
  ];

  static AppConfigEntry? lookup(String key) {
    for (final AppConfigEntry entry in entries) {
      if (entry.key == key) return entry;
    }
    return null;
  }
}

/// 配置读写端口（测试注入内存实现，生产注入 [PrefsAppConfigStore]）。
abstract class AppConfigStore {
  /// 读一个键的当前值（未写过返回默认值；`router.model.config` 未配置返回 null）。
  Future<Object?> read(String key);

  /// 读一个键的 revision（乐观锁用；每次写入 +1）。
  Future<int> revision(String key);

  /// 写一个键。**先落 journal 再改值**。
  Future<void> write(String key, Object? value, {required String reason});

  /// 最近一次写入的 journal id（`06` §6.3.12 的返回体要它）。
  String get lastJournalId;
}

/// 生产实现：`router.model.config` 走 `RouterSettings`，其余走 `SharedPreferences`。
class PrefsAppConfigStore implements AppConfigStore {
  PrefsAppConfigStore({RouterSettings? settings, Future<Directory>? journalRoot})
    : _settings = settings ?? RouterSettings(secrets: KeystoreSecretStore()),
      _journalRoot = journalRoot;

  final RouterSettings _settings;

  /// journal 目录（默认 `<support>/config-journal`）。
  final Future<Directory>? _journalRoot;

  String _lastJournalId = '';

  @override
  String get lastJournalId => _lastJournalId;

  static const String _prefix = 'phone.config.';
  static const String _revisionPrefix = 'phone.config.rev.';

  Future<SharedPreferences> get _prefs => SharedPreferences.getInstance();

  @override
  Future<Object?> read(String key) async {
    if (key == AppConfigKeys.routerModelConfig) {
      final RouterModelConfig? config = await _settings.readConfig();
      return config?.toJson();
    }
    final SharedPreferences prefs = await _prefs;
    final AppConfigEntry? entry = AppConfigKeys.lookup(key);
    if (prefs.containsKey('$_prefix$key')) {
      final String raw = prefs.getString('$_prefix$key') ?? '';
      return _decode(raw);
    }
    return entry?.defaultValue;
  }

  @override
  Future<int> revision(String key) async {
    if (key == AppConfigKeys.routerModelConfig) {
      // Router 的配置没有 revision 概念；用「是否已配置」当作 0/1，
      // 让乐观锁至少能拦住「以为没配过其实配过」这一类误判。
      final RouterModelConfig? config = await _settings.readConfig();
      return config == null ? 0 : 1;
    }
    final SharedPreferences prefs = await _prefs;
    return prefs.getInt('$_revisionPrefix$key') ?? 0;
  }

  @override
  Future<void> write(
    String key,
    Object? value, {
    required String reason,
  }) async {
    final Object? before = await read(key);
    final int nextRevision = await revision(key) + 1;
    // **先落 journal**：进程在改值中途死掉时，盘上至少留下「打算改成什么」。
    _lastJournalId = await _appendJournal(<String, Object?>{
      'journalId': '',
      'key': key,
      'before': before,
      'after': value,
      'reason': reason,
      'at': DateTime.now().toUtc().toIso8601String(),
      'revision': nextRevision,
    });
    if (key == AppConfigKeys.routerModelConfig) {
      final RouterModelConfig? parsed = RouterModelConfig.tryParse(value);
      if (parsed == null) {
        throw const FormatException('router.model.config 解析失败');
      }
      await _settings.writeConfig(parsed);
      return;
    }
    final SharedPreferences prefs = await _prefs;
    await prefs.setString('$_prefix$key', jsonEncode(value));
    await prefs.setInt('$_revisionPrefix$key', nextRevision);
  }

  Object? _decode(String raw) {
    try {
      return jsonDecode(raw);
    } on FormatException {
      return raw;
    }
  }

  /// 落一份 journal，返回 journalId。
  Future<String> _appendJournal(Map<String, Object?> body) async {
    final String id =
        'cfg_${DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(36)}';
    final Map<String, Object?> payload = <String, Object?>{
      ...body,
      'journalId': id,
    };
    try {
      final Directory root = await (_journalRoot ??
          () async {
            final Directory support = await getApplicationSupportDirectory();
            return Directory(p.join(support.path, 'config-journal'));
          }());
      if (!root.existsSync()) root.createSync(recursive: true);
      final File file = File(p.join(root.path, '$id.json'));
      file.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(payload),
        flush: true,
      );
    } on Object {
      // journal 写不出来不该阻断配置写入（那是审计面，不是正确性面），
      // 但 id 仍然返回，调用方据此知道「这条没有可回滚记录」。
    }
    return id;
  }
}

/// 构建软件配置族。
List<LocalTool> buildAppConfigTools({AppConfigStore? store}) {
  final AppConfigStore config = store ?? PrefsAppConfigStore();
  // 本会话已读过的键（`must-read-first` 的判据，与 Router 侧 W1 同一条纪律）。
  final Set<String> readKeys = <String>{};

  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.appConfigRead,
        family: PhoneToolFamilies.appConfig,
        description: '读可热改配置。省略 keys 时返回全部八项。'
            'includeMeta 给出每项的类型、范围与生效方式（immediate/rebuild/restart）。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'keys': <String, Object?>{
              'type': 'array',
              'description': '要读的键（≤20 个）；省略则返回全部',
              'items': <String, Object?>{'type': 'string'},
            },
            'includeMeta': param('boolean', '是否附带类型/范围/生效方式，默认 true'),
          },
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final List<String> keys = ToolArgs.optIds(args, 'keys');
        final bool includeMeta =
            ToolArgs.optBool(args, 'includeMeta', true);
        final List<String> targets = keys.isEmpty
            ? <String>[for (final AppConfigEntry e in AppConfigKeys.entries) e.key]
            : keys;
        if (targets.length > 20) {
          return const ToolResult.fail('bad_argument:keys(超过 20 个)');
        }
        final List<Map<String, Object?>> items = <Map<String, Object?>>[];
        for (final String key in targets) {
          final AppConfigEntry? entry = AppConfigKeys.lookup(key);
          if (entry == null) {
            return ToolResult.fail('bad_argument:keys(未知配置键「$key」)');
          }
          readKeys.add(key);
          items.add(<String, Object?>{
            'key': key,
            'value': await config.read(key),
            'revision': await config.revision(key),
            if (includeMeta) 'meta': entry.toMeta(),
          });
        }
        return ToolResult.ok(<String, Object?>{'items': items});
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.appConfigWrite,
        family: PhoneToolFamilies.appConfig,
        description: '写可热改配置（仅八键白名单）。每项要带 expectedRevision 做乐观锁；'
            '写前必须先 app_config_read 过该键，否则 must-read-first。'
            '非 immediate 的键进 pending[]，返回触发条件。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'changes': <String, Object?>{
              'type': 'array',
              'description': '改动列表（1–20 项），每项 {key, value, expectedRevision}',
              'items': <String, Object?>{'type': 'object'},
            },
            'dryRun': param('boolean', '只校验不写，默认 false'),
            'reason': param('string', '改动原因，≤200 字符（写进 journal）'),
          },
          required: const <String>['changes'],
        ),
      ),
      executionMode: ToolExecutionMode.sequential,
      handler: (Map<String, Object?> args) async {
        final List<Map<String, Object?>> changes = ToolArgs.needMapList(
          args,
          'changes',
        );
        if (changes.isEmpty || changes.length > 20) {
          return const ToolResult.fail('bad_argument:changes(需 1–20 项)');
        }
        final bool dryRun = ToolArgs.optBool(args, 'dryRun', false);
        final String reason = (ToolArgs.optString(args, 'reason') ?? '').trim();
        if (reason.length > 200) {
          return const ToolResult.fail('bad_argument:reason(超过 200 字符)');
        }

        // 先全量校验，再执行：**不部分执行**（与 `06` §6.3.12 的批量纪律一致）。
        final List<String> unread = <String>[];
        final List<_Change> planned = <_Change>[];
        for (final Map<String, Object?> raw in changes) {
          final Object? keyValue = raw['key'];
          if (keyValue is! String || keyValue.isEmpty) {
            return const ToolResult.fail('missing_argument:changes[].key');
          }
          final AppConfigEntry? entry = AppConfigKeys.lookup(keyValue);
          if (entry == null) {
            return ToolResult.fail('not_writable:$keyValue(不在可热改白名单内)');
          }
          if (!readKeys.contains(keyValue)) unread.add(keyValue);
          final Object? expected = raw['expectedRevision'];
          if (expected is! int) {
            return ToolResult.fail(
              'missing_argument:changes[].expectedRevision($keyValue)',
            );
          }
          final int current = await config.revision(keyValue);
          if (current != expected) {
            return ToolResult.fail(
              'bad_argument:$keyValue(expectedRevision 不匹配：当前 $current，'
              '传入 $expected)',
            );
          }
          final String? error = _validate(entry, raw['value']);
          if (error != null) return ToolResult.fail(error);
          planned.add(
            _Change(entry: entry, value: raw['value'], revision: current + 1),
          );
        }
        if (unread.isNotEmpty) {
          return ToolResult.fail(
            'must-read-first(未读：${unread.toSet().join(',')}；'
            '先 app_config_read 再写)',
          );
        }
        if (dryRun) {
          return ToolResult.ok(<String, Object?>{
            'applied': const <Object?>[],
            'pending': const <Object?>[],
            'journalId': '',
            'apply': 'dry-run',
            'validated': <Object?>[
              for (final _Change change in planned)
                <String, Object?>{'key': change.entry.key, 'value': change.value},
            ],
          });
        }

        final List<Object?> applied = <Object?>[];
        final List<Object?> pending = <Object?>[];
        for (final _Change change in planned) {
          await config.write(
            change.entry.key,
            change.value,
            reason: reason,
          );
          final Map<String, Object?> record = <String, Object?>{
            'key': change.entry.key,
            'value': change.value,
            'revision': change.revision,
            'apply': change.entry.apply,
          };
          if (change.entry.apply == 'immediate') {
            applied.add(record);
          } else {
            pending.add(<String, Object?>{
              ...record,
              'trigger': change.entry.apply == 'rebuild'
                  ? '下次重建载体时生效'
                  : '重启进程后生效',
            });
          }
        }
        // 三态取「最重」的那一个：一批里既有 immediate 又有 restart 时，
        // 说 immediate 就是撒谎（`00` §0.5 I8 降级要如实）。
        final String apply = pending.any(
          (Object? item) =>
              (item as Map<String, Object?>)['apply'] == 'restart',
        )
            ? 'restart'
            : (pending.isEmpty ? 'immediate' : 'rebuild');
        return ToolResult.ok(<String, Object?>{
          'applied': applied,
          'pending': pending,
          'journalId': config.lastJournalId,
          'apply': apply,
        });
      },
    ),
  ];
}

class _Change {
  const _Change({
    required this.entry,
    required this.value,
    required this.revision,
  });

  final AppConfigEntry entry;
  final Object? value;
  final int revision;
}

/// 值校验：类型 / 范围 / 枚举三件事，返回稳定码或 null。
String? _validate(AppConfigEntry entry, Object? value) {
  switch (entry.type) {
    case 'int':
      if (value is! int) return 'bad_argument:${entry.key}(需要整数)';
      if (entry.min != null && value < entry.min!) {
        return 'bad_argument:${entry.key}(需 ≥ ${entry.min})';
      }
      if (entry.max != null && value > entry.max!) {
        return 'bad_argument:${entry.key}(需 ≤ ${entry.max})';
      }
      return null;
    case 'bool':
      if (value is! bool) return 'bad_argument:${entry.key}(需要布尔)';
      return null;
    case 'string':
      if (value is! String) return 'bad_argument:${entry.key}(需要字符串)';
      if (entry.allowed != null && !entry.allowed!.contains(value)) {
        return 'bad_argument:${entry.key}(需为 ${entry.allowed!.join('/')})';
      }
      return null;
    case 'object':
      if (value is! Map) return 'bad_argument:${entry.key}(需要对象)';
      return null;
    default:
      return 'bad_argument:${entry.key}(未知类型 ${entry.type})';
  }
}
