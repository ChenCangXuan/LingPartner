/// 日 / 周 / 月 rollup 的落盘缓存（契约 `04` §4.2.1、§4.4.3）。
///
/// ## 位置与性质
///
/// §4.2.1 的存储位归属表把 `index/rollups.json` 判给
/// `$APP_CACHE/personas/<persona_key>/rollups.json`，**不进心智树**：
/// 它是纯派生缓存，可删可重建。本仓没有取 cache 目录的入口（全仓
/// `getApplicationCacheDirectory` 零命中），故 `rollupsRoot` 由调用方注入——
/// 数据层不依赖平台通道，测试才能用临时目录跑（契约缺口 G4）。
///
/// ## 为什么「数据每日更新、渲染只在代际边界」（§4.4.3）
///
/// rollup 的**数据**跟着日 episode 每天产出；**渲染**只在代际边界做一次。
/// 所以这里只负责存数据，不管文本长什么样。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 一天的 rollup。
///
/// 字段与 episode 的 front-matter 对齐（§4.1.3 / §4.2.2）：`periodStart` 是
/// 幂等键，`episodeId` 是一跳跳回证据的指针，`theme` 是渲染时那句主题。
class DayRollup {
  const DayRollup({
    required this.periodStart,
    required this.periodEnd,
    required this.episodeId,
    required this.theme,
    required this.salience,
    required this.sourceCount,
    required this.revision,
  });

  final String periodStart;
  final String periodEnd;
  final String episodeId;

  /// 一句主题（渲染时直接进日层那一行）。
  final String theme;

  final double salience;
  final int sourceCount;
  final int revision;

  /// 解析带偏移的 ISO 串后统一转本地时区，三层索引的日期一律按本地日期分组。
  ///
  /// `DateTime.tryParse` 遇到带偏移的串（`2026-11-02T00:00:00.000+08:00`）
  /// 返回的是 **UTC 时刻**（东八区即前一日 16:00），直接取 `at.day` / `at.month`
  /// 会得到「前一天／上个月」，日标签与 theme 里的日期自相矛盾，月层分组也会
  /// 落到错误的月份。索引的月 / 周 / 日分层都以**本地日界**为准
  /// （契约 `04` §4.4），故这里统一 `toLocal()`。
  DateTime? get startAt => DateTime.tryParse(periodStart)?.toLocal();

  Map<String, Object?> toJson() => <String, Object?>{
        'period_start': periodStart,
        'period_end': periodEnd,
        'episode_id': episodeId,
        'theme': theme,
        'salience': salience,
        'source_count': sourceCount,
        'revision': revision,
      };

  static DayRollup? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? start = raw['period_start'];
    final Object? end = raw['period_end'];
    final Object? id = raw['episode_id'];
    if (start is! String || end is! String || id is! String) return null;
    if (DateTime.tryParse(start) == null) return null;
    final Object? salience = raw['salience'];
    final Object? theme = raw['theme'];
    final Object? sourceCount = raw['source_count'];
    final Object? revision = raw['revision'];
    return DayRollup(
      periodStart: start,
      periodEnd: end,
      episodeId: id,
      theme: theme is String ? theme : '',
      salience: salience is num ? salience.toDouble() : 0,
      sourceCount: sourceCount is int ? sourceCount : 0,
      revision: revision is int ? revision : 0,
    );
  }
}

/// `rollups.json` 的读写。
class RollupStore {
  RollupStore({required this.rollupsRoot});

  /// `$APP_CACHE` 的等价物，由调用方注入。
  final String rollupsRoot;

  static const int fileVersion = 1;

  String fileFor(String personaKey) =>
      p.join(rollupsRoot, 'personas', personaKey, 'rollups.json');

  /// 读全部日 rollup，按 `period_start` 升序（渲染侧自己决定取最近几条）。
  ///
  /// 读不到、解析失败、版本不符一律返回空表并**不抛**：这是缓存，
  /// 丢了就重建（§4.2.1「可删可重建」）。
  Future<List<DayRollup>> days(String personaKey) async {
    final File file = File(fileFor(personaKey));
    if (!file.existsSync()) return const <DayRollup>[];
    try {
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const <DayRollup>[];
      final Object? version = decoded['version'];
      if (version is! int || version != fileVersion) return const <DayRollup>[];
      final Object? raw = decoded['days'];
      if (raw is! List) return const <DayRollup>[];
      final List<DayRollup> out =
          raw.map(DayRollup.tryParse).whereType<DayRollup>().toList();
      out.sort((DayRollup a, DayRollup b) =>
          a.periodStart.compareTo(b.periodStart));
      return out;
    } on FormatException {
      return const <DayRollup>[];
    } on FileSystemException {
      return const <DayRollup>[];
    }
  }

  /// 写入/覆盖某一天的 rollup（幂等键 = `periodStart`）。
  ///
  /// 与 episode 的幂等键是同一个：一天一条，重跑覆盖不新增。
  Future<void> recordDay(String personaKey, DayRollup day) async {
    final List<DayRollup> existing = await days(personaKey);
    final List<DayRollup> merged = <DayRollup>[
      for (final DayRollup d in existing)
        if (!_sameInstant(d.periodStart, day.periodStart)) d,
      day,
    ]..sort((DayRollup a, DayRollup b) => a.periodStart.compareTo(b.periodStart));
    await _write(personaKey, merged);
  }

  /// 整表替换（IndexRenderer 从 episodes 重建时用）。
  Future<void> replaceDays(String personaKey, List<DayRollup> days) async {
    final List<DayRollup> sorted = <DayRollup>[...days]..sort(
        (DayRollup a, DayRollup b) => a.periodStart.compareTo(b.periodStart),
      );
    await _write(personaKey, sorted);
  }

  Future<void> _write(String personaKey, List<DayRollup> days) async {
    final File file = File(fileFor(personaKey));
    file.parent.createSync(recursive: true);
    final Map<String, Object?> payload = <String, Object?>{
      'version': fileVersion,
      'persona_key': personaKey,
      'days': days.map((DayRollup d) => d.toJson()).toList(growable: false),
    };
    // 原子写（§4.3.3 的同一手法）：临时文件 + rename，避免半截 JSON。
    final String tmp = '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp';
    final File temp = File(tmp);
    await temp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(payload),
      flush: true,
    );
    await temp.rename(file.path);
  }

  static bool _sameInstant(String a, String b) {
    final DateTime? da = DateTime.tryParse(a);
    final DateTime? db = DateTime.tryParse(b);
    if (da == null || db == null) return a == b;
    return da.toUtc() == db.toUtc();
  }
}
