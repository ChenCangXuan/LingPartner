/// 伙伴域设置文件的读写（`personas/<personaKey>/reminder_defaults.yaml`）。
///
/// ## 这一层补的是什么
///
/// 契约 `12` §12.4.1 末段把提醒默认值的**物理位置**定在
/// `personas/<personaKey>/reminder_defaults.yaml`，理由写在
/// `memory_path_jail.dart` 的 `kPersonaSettingsFile` 注释里：
/// 它不是心智对象（没有 front-matter、没有 revision 链、不进召回、不进 bundle
/// 的 L3 段），但必须是 persona 目录里**被白名单认可**的顶层单文件。
///
/// 在此之前只有「白名单认可」这一半——`allowedSettingsFiles` 让它
/// 不被当成非法文件，而**没有任何代码读写它**。
/// 表现是 `ReminderPortImpl.updateDefaults` 只能写内存：
/// 用户把默认提前量改成 15 分钟，重启后静默回到准点。
///
/// ## 为什么是 YAML 而不是数据库行
///
/// 契约明写「物理归属定案：默认值归伙伴域 MD 体系，不是任务列、
/// 也不是设置项的数据库行」。用数据库行会让「伙伴域整体可携」
/// （包 10 的 bundle 导出）需要额外一条导出规则，而 MD 体系天然跟着目录走。
///
/// ## 格式与容错
///
/// ```yaml
/// # 伙伴域设置（由 App 维护，手改需保持键名）
/// timedLeadMinutes: 0        # 0 = 准点；正整数 = 提前分钟数
/// alldayTime: "09:00"        # 全天任务的批量时刻
/// logicalDayEnabled: false   # 逻辑日开关
/// logicalDayStartHour: 4     # 逻辑日的换日起点（0-23）
/// ```
///
/// 前两键是提醒默认值（`ReminderDefaults`），后两键是逻辑日设置
/// （`LogicalDaySettings`）。**同一个文件承载两组设置**：它们都是
/// 「伙伴怎么算时间」的一部分，分成两个文件会让用户手改时更容易漏改一处。
/// 代价是写一组时必须**先读回另一组**再一起写（见 `_writeMerged`），
/// 否则写逻辑日会把提醒默认值抹成缺省。
///
/// **读失败一律回落默认值**，但**必须留日志**：静默回落会让
/// 「我的设置怎么没了」永远查不出原因。回落的是值，不是「假装文件不存在」。
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../../business/logical_day.dart';
import '../../business/task_time.dart';
import '../../core/logging/app_logger.dart';
import 'memory_path_jail.dart';

/// partner 域设置的读写器（单一职责：只处理 `reminder_defaults.yaml`）。
class PersonaSettingsStore {
  PersonaSettingsStore({
    required this.personasRoot,
    required this.jail,
  });

  /// `filesDir/personas` 的绝对路径（与 `MemoryPathJail` 同一个根）。
  final String personasRoot;

  /// 路径监狱（**唯一校验点**：写入前必须过它，防路径穿越）。
  final MemoryPathJail jail;

  /// 读提醒默认值。
  ///
  /// 文件不存在 / 解析失败 / 形态非法**都回落 `ReminderDefaults.standard`**，
  /// 但每种情况留不同的日志行——「三者都回落」不等于「三者同因」。
  Future<ReminderDefaults> readReminderDefaults(String personaKey) async {
    final File? file = _fileOf(personaKey);
    if (file == null) {
      AppLogger.instance.w(
        '默认值读取：persona 路径被拒（personaKey 不在白名单）',
        tag: LogTag.ui,
      );
      return ReminderDefaults.standard;
    }
    if (!await file.exists()) {
      // **这不是错误**：新 persona 第一天就是没有这个文件。
      return ReminderDefaults.standard;
    }
    final String raw;
    try {
      raw = await file.readAsString();
    } catch (error) {
      AppLogger.instance.w(
        '默认值读取失败 kind=${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return ReminderDefaults.standard;
    }

    final Object? doc;
    try {
      doc = loadYaml(raw);
    } catch (error) {
      // YAML 语法错误：文件在那但读不懂。**回落 + 明确日志**，
      // 不静默覆盖用户的文件（那是数据丢失）。
      AppLogger.instance.w(
        '默认值 YAML 解析失败 kind=${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return ReminderDefaults.standard;
    }
    if (doc is! Map) {
      AppLogger.instance.w('默认值文件不是映射，已回落', tag: LogTag.ui);
      return ReminderDefaults.standard;
    }

    final Object? leadRaw = doc['timedLeadMinutes'];
    final Object? alldayRaw = doc['alldayTime'];
    final int lead = switch (leadRaw) {
      final int v => v,
      final String v => int.tryParse(v.trim()) ?? 0,
      _ => 0,
    };
    final String allday = alldayRaw is String && alldayRaw.trim().isNotEmpty
        ? alldayRaw.trim()
        : ReminderDefaults.standard.alldayTime;

    final ReminderDefaults parsed = ReminderDefaults(
      timedLeadMinutes: lead,
      alldayTime: allday,
    );
    if (!parsed.isValid) {
      AppLogger.instance.w(
        '默认值形态非法（lead=$lead allday=$allday），已回落',
        tag: LogTag.ui,
      );
      return ReminderDefaults.standard;
    }
    return parsed;
  }


  /// 读逻辑日设置（同文件的另外两键）。
  ///
  /// 与 [readReminderDefaults] 同源同容错：文件不存在 / 解析失败 / 形态非法
  /// **一律回落 `const LogicalDaySettings()`（关闭 + 4 点）**，但每种情况留不同
  /// 的日志行。回落的是值，不是「假装文件不存在」——两者对用户的含义完全不同。
  ///
  /// **键缺失按缺省值读，不报错**：旧版本写下的文件只有两个键，那是历史事实，
  /// 不是坏文件。
  Future<LogicalDaySettings> readLogicalDay(String personaKey) async {
    final File? file = _fileOf(personaKey);
    if (file == null) {
      AppLogger.instance.w(
        '逻辑日读取：persona 路径被拒（personaKey 不在白名单）',
        tag: LogTag.ui,
      );
      return const LogicalDaySettings();
    }
    if (!await file.exists()) return const LogicalDaySettings();
    final String raw;
    try {
      raw = await file.readAsString();
    } catch (error) {
      AppLogger.instance.w(
        '逻辑日读取失败 kind=${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return const LogicalDaySettings();
    }
    final Object? doc;
    try {
      doc = loadYaml(raw);
    } catch (error) {
      AppLogger.instance.w(
        '逻辑日 YAML 解析失败 kind=${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return const LogicalDaySettings();
    }
    if (doc is! Map) {
      AppLogger.instance.w('逻辑日文件不是映射，已回落', tag: LogTag.ui);
      return const LogicalDaySettings();
    }
    final Object? enabledRaw = doc['logicalDayEnabled'];
    final Object? hourRaw = doc['logicalDayStartHour'];
    final bool? explicitEnabled = switch (enabledRaw) {
      final bool v => v,
      final String v => v.trim().toLowerCase() == 'true'
          ? true
          : (v.trim().toLowerCase() == 'false' ? false : null),
      _ => null,
    };
    final int? parsedHour = switch (hourRaw) {
      final int v => v,
      final String v => int.tryParse(v.trim()),
      _ => null,
    };
    if (hourRaw != null && parsedHour == null) {
      AppLogger.instance.w(
        '逻辑日起点无法解析，已回落默认 4 点',
        tag: LogTag.ui,
      );
      return const LogicalDaySettings();
    }
    final int rawHour = parsedHour ?? LogicalDaySettings.defaultStartHour;
    if (rawHour < 0 || rawHour > 23) {
      // **不夹紧**：25 点是用户输入错了，夹成 23 会让他以为设上了。
      AppLogger.instance.w(
        '逻辑日形态非法（hour=$rawHour），已回落',
        tag: LogTag.ui,
      );
      return const LogicalDaySettings();
    }
    // 兼容旧格式：若显式写了 logicalDayEnabled: false，折算为自然日（0 点）。
    final int effectiveHour = explicitEnabled == false ? 0 : rawHour;
    return LogicalDaySettings(dayStartHour: effectiveHour);
  }
  /// 写提醒默认值。
  ///
  /// 返回稳定码：`ok` / `invalid` / `path-denied` / `io-error`。
  ///
  /// **非法形态一律拒写**（不修、不猜）：把 `25:00` 静默改成 `00:00`
  /// 会让用户以为设上了，而实际上他的输入被悄悄改掉。
  Future<String> writeReminderDefaults(
    String personaKey,
    ReminderDefaults defaults,
  ) async {
    if (!defaults.isValid) return 'invalid';
    return _writeMerged(personaKey, defaults: defaults);
  }

  /// 写逻辑日设置。
  ///
  /// 返回稳定码同 [writeReminderDefaults]。
  ///
  /// **非法形态一律拒写**（不夹紧）：`dayStartHour: 25` 是用户输入错了，
  /// 静默改成 23 会让他以为设上了。
  Future<String> writeLogicalDay(
    String personaKey,
    LogicalDaySettings settings,
  ) async {
    if (!settings.isValid) return 'invalid';
    final String result = await _writeMerged(personaKey, logicalDay: settings);
    if (result == 'ok') {
      LogicalDay.setCurrentStartHour(settings.effectiveStartHour);
    }
    return result;
  }

  /// 合并写：只给一组时，**另一组先读回**再一起落盘。
  ///
  /// 为什么不是「写哪组只渲染哪组」：文件只有一个，渲染是整体覆盖写，
  /// 漏掉另一组就等于把它抹成缺省。用户改逻辑日之后发现提醒默认值
  /// 静默回零，比不写更糟。
  ///
  /// 读回失败（文件坏了）会拿到该组的缺省值——**这正是回落语义该有的样子**：
  /// 文件已经坏了，把好的那一组写进去、让另一组回到缺省，好过整个拒写。
  Future<String> _writeMerged(
    String personaKey, {
    ReminderDefaults? defaults,
    LogicalDaySettings? logicalDay,
  }) async {
    final File? file = _fileOf(personaKey);
    if (file == null) return 'path-denied';
    final ReminderDefaults effectiveDefaults =
        defaults ?? await readReminderDefaults(personaKey);
    final LogicalDaySettings effectiveDay =
        logicalDay ?? await readLogicalDay(personaKey);
    if (!effectiveDefaults.isValid || !effectiveDay.isValid) return 'invalid';
    try {
      await file.parent.create(recursive: true);
      // **先写临时文件再 rename**：直接覆盖写在中途崩溃时会留下一个
      // 半截 YAML，而半截 YAML 解析失败 → 回落默认值 → 用户设置全丢。
      // rename 在 POSIX 语义下是原子的（Android 上同一文件系统成立）。
      final File temp = File('${file.path}.tmp');
      await temp.writeAsString(
        _render(effectiveDefaults, effectiveDay),
        flush: true,
      );
      await temp.rename(file.path);
      return 'ok';
    } catch (error) {
      AppLogger.instance.w(
        '伙伴域设置写入失败 kind=${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return 'io-error';
    }
  }

  /// 目标文件（**先过路径监狱**，被拒返回 null）。
  File? _fileOf(String personaKey) {
    final MemoryPathCheck check = jail.check(
      personaKey,
      kPersonaSettingsFile,
    );
    if (!check.ok) return null;
    return File(p.join(personasRoot, personaKey, check.normalized));
  }

  /// 渲染成 YAML。
  ///
  /// **手写而不是 `jsonEncode` 后改扩展名**：YAML 是给人看的，
  /// 用户可能手改这一个文件（默认值是最可能被手调的项）。
  static String _render(
    ReminderDefaults defaults,
    LogicalDaySettings logicalDay,
  ) =>
      <String>[
        '# 伙伴域设置（由 App 维护，手改需保持键名）',
        '# timedLeadMinutes: 0 = 准点；正整数 = 提前多少分钟',
        'timedLeadMinutes: ${defaults.timedLeadMinutes}',
        'alldayTime: "${defaults.alldayTime}"',
        '# logicalDayEnabled / logicalDayStartHour: 逻辑日开关与换日起点',
        'logicalDayEnabled: ${logicalDay.enabled}',
        'logicalDayStartHour: ${logicalDay.dayStartHour}',
        '',
      ].join('\n');
}
