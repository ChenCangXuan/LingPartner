/// 三层索引渲染（契约 `04` §4.4）。
///
/// ## 三层是什么
///
/// | 层 | 行数 | 单行上限 | 一行写什么 |
/// |---|---|---|---|
/// | 月 | 12 | 40 字符 | 月份 + 一句主题 + 1 个 ID |
/// | 周 | 5 | 60 字符 | 周区间 + 一句主题 + 1 个 ID |
/// | 日 | 3 | 120 字符 | 日期 + 一句主题 + 1 个 ID |
///
/// 摊算（§4.4.2）：`12×40 + 5×60 + 3×120 = 1,140`，加三个层标题与计数行
/// 约 60，合计约 1,200，落在 Core Memory 3,000 预算内并留出缓冲。余量不是
/// 自由额度——高 salience 常驻块（第二段）另有 ≤960 的硬上限。
///
/// ## 代际内字节固定（§4.4.3）
///
/// rollup 的**数据**每日更新，**渲染**只在代际边界发生。同一个
/// `(personaKey, generation)` 反复调用必须逐字节相同（判据：`sha256` 相同），
/// 所以第一次渲染的结果按人格与代的复合键缓存下来，之后原样返回，不再读 rollup。
///
/// 这是**必须**的而不是优化：索引进 system prompt，代际内变一个字节，
/// 模型看到的「我记得什么」就变了，而它已经基于旧索引说过话。
///
/// ## 只写「发生过什么」
///
/// L0 锚点、L1 自我叙事、L4 用户画像**永不进索引**（I2，§4.4.5）。本类只读
/// rollup，rollup 只由 episode 产出，而 episode 只装 L3 经历——结构上就到不了
/// 人格层，不靠调用方自觉。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../core/logging/app_logger.dart';
import 'local_day.dart';
import 'memory_document.dart';
import 'memory_errors.dart';
import 'memory_path_jail.dart';
import 'memory_store.dart';
import 'memory_types.dart';
import 'rollup_store.dart';

/// 三层索引渲染器。
///
/// [render] 是同步的：Router 每轮取一次索引，不能等 IO。数据由 [warm] 预先
/// 读进内存——[warm] 只在代际边界（或启动）调，不在热路径。
///
/// 缓存按 (人格, 代) 双键隔离：[releaseBefore] 只在代际跃迁时释放同人格旧代，
/// [invalidatePersona] 用于人格整体失效，两者都不触碰另一人格的缓存。
class IndexRenderer {
  IndexRenderer({required this.rollupStore, this.memoryStore});

  final RollupStore rollupStore;
  final MemoryStore? memoryStore;

  /// `personaKey::generation → 渲染结果`。代际内命中即返回，保证逐字节相同。
  final Map<String, String> _frozen = <String, String>{};

  /// `personaKey::generation → 渲染时用的 rollup 快照`（调试与判读用，不参与渲染）。
  final Map<String, List<DayRollup>> _snapshots = <String, List<DayRollup>>{};

  /// personaKey → 已读进内存的日 rollup。
  final Map<String, List<DayRollup>> _days = <String, List<DayRollup>>{};

  /// personaKey → 高显著常驻条目（V1.3-W5b，最多 12 条，块总长 <= 960）。
  final Map<String, List<String>> _highSalienceLines = <String, List<String>>{};

  /// 内部缓存复合键：调用方永远只传分立的 personaKey 与 generation。
  static String _key(String personaKey, String generation) =>
      '$personaKey::$generation';

  /// 某人格在复合键里的前缀，供按人格清理使用。
  static String _prefix(String personaKey) => '$personaKey::';

  static const int monthLineLimit = 40;
  static const int weekLineLimit = 60;
  static const int dayLineLimit = 120;
  static const int highSalienceLineLimit = 80;
  static const int highSalienceMaxCount = 12;
  static const double highSalienceThreshold = 0.7;
  static const int monthCount = 12;
  static const int weekCount = 5;
  static const int dayCount = 3;

  /// Core Memory 预算（§4.4.2），超出即视为渲染 bug。
  static const int coreMemoryBudget = 3000;

  /// 高 salience 常驻块（常驻段第二段）的硬上限，单位字符（§4.4.2 / §4.10）。
  ///
  /// **为什么必须是一条真常量而不是注释里的数字**：§4.4.2 的余量表把
  /// 三层索引 1,140 + 层标题约 60 + 高 salience 常驻块 960 摊成约 2,160，
  /// 落在 Core Memory 3,000 内、留约 840 缓冲。缓冲**不是余量**——索引自己
  /// 涨到 3,000，常驻块就被挤出预算，等于把时间轴换成若干条孤立印象。
  /// 所以 960 必须参与预算判定（见 [fitsCoreMemoryBudget]），否则预算超了
  /// 没有任何东西会红。
  static const int kHighSalienceBlockMaxChars = 960;

  /// 三层索引自身可用的字符上界（= [coreMemoryBudget] − 常驻块额度）。
  static int get indexCharBudget =>
      coreMemoryBudget - kHighSalienceBlockMaxChars;

  /// 给定三层索引文本长度，判断「索引 + 常驻块」是否仍落在 Core Memory 预算内。
  ///
  /// 判据的真源是 §4.10 的引用块：「不许突破『索引 + 常驻块 ≤ Core Memory
  /// 的 3,000』」。索引侧只知道自己有多长，常驻块额度是常量，所以这一层
  /// 就是两条约束唯一的交汇点。
  static bool fitsCoreMemoryBudget(int indexChars) =>
      indexChars + kHighSalienceBlockMaxChars <= coreMemoryBudget;

  /// 读入某 persona 的日 rollup。
  ///
  /// 在代际边界（新代际开始 / 用户显式要求重载人格）调用；读失败不清空旧快照，
  /// 因为「渲染失败就留空并记审计」（§4.5.5）比「拿半份数据渲染」诚实。
  Future<void> warm(String personaKey) async {
    try {
      _days[personaKey] = await rollupStore.days(personaKey);
    } catch (error) {
      AppLogger.instance.w(
        '三层索引·rollup 读取失败 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
    final MemoryStore? store = memoryStore;
    if (store == null) return;
    try {
      _highSalienceLines[personaKey] = await _loadHighSalienceLines(
        store,
        personaKey,
      );
    } catch (error) {
      AppLogger.instance.w(
        '三层索引·高显著常驻块读取失败 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
  }

  /// 渲染三层索引文本。同一 [generation] 反复调用逐字节相同。
  ///
  /// 未 [warm] 就渲染时给出空索引（只有层标题与「无」），并记一条告警——
  /// 不编造内容，也不假装有数据。
  String render(String personaKey, String generation) {
    final String key = _key(personaKey, generation);
    final String? cached = _frozen[key];
    if (cached != null) return cached;

    final List<DayRollup> days = _days[personaKey] ?? const <DayRollup>[];
    final List<String> highSalience =
        _highSalienceLines[personaKey] ?? const <String>[];
    if (days.isEmpty && highSalience.isEmpty) {
      AppLogger.instance.w(
        '三层索引渲染时无 rollup persona=$personaKey generation=$generation',
        tag: LogTag.db,
      );
    }
    final String text = _compose(days, highSalience: highSalience);
    _frozen[key] = text;
    _snapshots[key] = days;
    return text;
  }

  /// 该代际是否已渲染过。调用方据此决定「要不要先 [warm] 再 [render]」。
  bool hasGeneration(String personaKey, String generation) =>
      _frozen.containsKey(_key(personaKey, generation));

  /// 该 (人格, 代际) 渲染时用的 rollup 快照（判读用）。
  List<DayRollup> snapshotOf(String personaKey, String generation) =>
      _snapshots[_key(personaKey, generation)] ?? const <DayRollup>[];

  /// 已冻结的文本的 sha256（判据「代际内 sha256 恒定」的取证入口）。
  String? digestOf(String personaKey, String generation) {
    final String? text = _frozen[_key(personaKey, generation)];
    return text == null ? null : sha256.convert(utf8.encode(text)).toString();
  }

  /// 把三层索引**落盘**成 `MEMORY.md`（D41，契约 `04` §4.4.1）。
  ///
  /// ## 为什么这件事必须在本类里
  ///
  /// 盘上那份 `MEMORY.md` 由 `MemoryPortImpl.readResidentIndex` 读给「常驻索引」
  /// 用，prompt 里的那份由 [render] 给——同一份「我记得什么」有两个人读。
  /// 修前盘上那份由一个独立的扁平渲染器产出（按 kind 分组的
  /// `- [episode] 标题（id）`），跟三层时间轴是两套内容：用户在看时间轴，
  /// 模型在看分类清单。两套渲染器就是两套真源，迟早不一致（I5）。
  ///
  /// 现在只有一个产出口：盘上文本 = [render] 的冻结文本。
  ///
  /// ## 代际口径
  ///
  /// [generation] 已渲染过 → 原样用冻结文本（§4.4.3 代际内逐字节固定，
  /// 盘上与 prompt 里一个字都不差）；未渲染过 → 按已 [warm] 的 rollup 现算。
  /// 两种情况都由本类产出，所以「同源」不是靠调用方自觉。
  ///
  /// 返回是否真的写成功。写失败只记日志返回 `false`：索引是派生量，
  /// 写不进去不该让调用它的启动链断掉（下次重建再写）。
  Future<bool> persist({
    required MemoryStore store,
    required String personaKey,
    String generation = 'disk',
    DateTime Function()? clock,
  }) async {
    final List<DayRollup> days = _days[personaKey] ?? const <DayRollup>[];
    final List<String> highSalience =
        _highSalienceLines[personaKey] ?? const <String>[];
    final String body = hasGeneration(personaKey, generation)
        ? render(personaKey, generation)
        : _compose(days, highSalience: highSalience);

    final String relativePath = MemoryArea.memoryIndex.segment;
    int diskRevision = 0;
    try {
      final String? raw = await store.readRaw(personaKey, relativePath);
      if (raw != null) {
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        final Object? revision = doc?.frontMatter['revision'];
        diskRevision = revision is int ? revision : 0;
      }
    } on MemoryWriteException {
      diskRevision = 0;
    }

    final DateTime now = (clock ?? DateTime.now)();
    final Map<String, Object?> frontMatter = <String, Object?>{
      'id': 'index-$personaKey',
      'persona_key': personaKey,
      'type': 'index',
      'revision': diskRevision + 1,
      'summary': 'L3 经历索引（派生量，真源在 episodes/beliefs/impressions）',
      'updated_at': now.toUtc().toIso8601String(),
      // 派生源是 rollup 文件本身：三层索引只由 rollup 产出（见文件头）。
      'sources': <String>['file:rollups.json'],
      'status': 'active',
      'backing_mode': 'retiring',
    };

    try {
      await store.write(
        personaKey: personaKey,
        relativePath: relativePath,
        frontMatter: frontMatter,
        body: body,
        existingRevision: diskRevision,
        // `file:` 前缀的来源要能在「已知文件」里查到，否则判 `source_unresolved`。
        extra: const MemoryValidationContextExtra(
          knownFilePaths: <String>{'rollups.json'},
        ),
        actorKind: 'consolidation',
        note: '三层索引重建（契约 04 §4.4.1）',
      );
      AppLogger.instance.i(
        'MEMORY 索引写入 persona=$personaKey rev=${diskRevision + 1} '
        'days=${days.length} bytes=${body.length}',
        tag: LogTag.db,
      );
      return true;
    } on MemoryWriteException catch (error) {
      AppLogger.instance.w(
        'MEMORY 索引写入失败 code=${error.code.name} detail=${error.detail}',
        tag: LogTag.db,
      );
      return false;
    } catch (error) {
      AppLogger.instance.w(
        'MEMORY 索引写入失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
      return false;
    }
  }

  /// 丢弃本人格旧代际的冻结结果。换代际时调，避免无限增长；
  /// 只作用于 [personaKey]，另一人格的同代与旧代缓存一律不动。
  void releaseBefore(String personaKey, String generation) {
    final String prefix = _prefix(personaKey);
    final String keep = _key(personaKey, generation);
    _frozen.removeWhere(
      (String key, _) => key.startsWith(prefix) && key != keep,
    );
    _snapshots.removeWhere(
      (String key, _) => key.startsWith(prefix) && key != keep,
    );
  }

  /// 仅清空该人格已冻结的代际渲染缓存（保留已重新预热的 `_days`/`_highSalienceLines`），
  /// 供清晨补跑落地后在同一代际内静默刷新一次最新昨日摘要。
  void invalidateFrozenCaches(String personaKey) {
    final String prefix = _prefix(personaKey);
    _frozen.removeWhere((String key, _) => key.startsWith(prefix));
    _snapshots.removeWhere((String key, _) => key.startsWith(prefix));
  }

  /// 人格整体失效：清掉该人格的冻结文本、快照与已预热数据，
  /// 另一人格不受影响。
  void invalidatePersona(String personaKey) {
    final String prefix = _prefix(personaKey);
    _frozen.removeWhere((String key, _) => key.startsWith(prefix));
    _snapshots.removeWhere((String key, _) => key.startsWith(prefix));
    _days.remove(personaKey);
    _highSalienceLines.remove(personaKey);
  }

  // ---------------------------------------------------------------------------
  // 组装
  // ---------------------------------------------------------------------------

  String _compose(
    List<DayRollup> days, {
    List<String> highSalience = const <String>[],
  }) {
    final List<DayRollup> sorted = List<DayRollup>.of(days)
      ..sort((DayRollup a, DayRollup b) => a.periodStart.compareTo(b.periodStart));

    final List<String> months = _monthLines(sorted);
    final List<String> weeks = _weekLines(sorted);
    final List<String> recent = _dayLines(sorted);

    final StringBuffer buffer = StringBuffer();
    buffer.writeln('## 12 个月 · 已覆盖 ${months.length} 个月');
    _writeLines(buffer, months);
    buffer.writeln();
    buffer.writeln('## 最近 5 周 · 已覆盖 ${weeks.length} 周');
    _writeLines(buffer, weeks);
    buffer.writeln();
    buffer.writeln('## 最近 3 天');
    _writeLines(buffer, recent);

    if (highSalience.isNotEmpty) {
      const String heading = '## 高显著常驻';
      final StringBuffer hsBuffer = StringBuffer()..writeln(heading);
      int blockChars = heading.runes.length + 1;
      final int baseChars = buffer.toString().runes.length + 1;
      for (final String line in highSalience) {
        final int lineCost = line.runes.length + 1;
        if (blockChars + lineCost > kHighSalienceBlockMaxChars) break;
        if (baseChars + blockChars + lineCost > coreMemoryBudget) break;
        hsBuffer.writeln(line);
        blockChars += lineCost;
      }
      if (blockChars > heading.runes.length + 1) {
        buffer.writeln();
        buffer.write(hsBuffer.toString());
      }
    }

    final String text = buffer.toString();
    // 预算守门（§4.4.2 纪律二）：960 在这里**真的参与计算**。三层索引涨到
    // 3,000 时不会自己变红，只有把它和常驻块额度加在一起跟预算比，才会。
    // 记告警而不截断：截断哪一层都是悄悄丢用户记忆（§4.5.5「渲染失败就留空
    // 并记审计」，比拿半份数据装作完整诚实）。
    if (highSalience.isEmpty
        ? !fitsCoreMemoryBudget(text.runes.length)
        : text.runes.length > coreMemoryBudget) {
      AppLogger.instance.w(
        '三层索引超出 Core Memory 预算：indexChars=${text.runes.length} '
        '+ 高显著常驻上限 $kHighSalienceBlockMaxChars '
        '> $coreMemoryBudget',
        tag: LogTag.db,
      );
    }
    return text;
  }

  static Future<List<String>> _loadHighSalienceLines(
    MemoryStore store,
    String personaKey,
  ) async {
    final List<({double score, String updatedAt, String id, String summary})>
    candidates =
        <({double score, String updatedAt, String id, String summary})>[];
    for (final MemoryArea area in const <MemoryArea>[
      MemoryArea.impressions,
      MemoryArea.beliefs,
    ]) {
      final List<String> paths = await store.listArea(personaKey, area);
      for (final String rel in paths) {
        final String? raw = await store.readRaw(personaKey, rel);
        if (raw == null || raw.isEmpty) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        if (doc == null) continue;
        if (doc.status != MemoryStatus.active) continue;
        final MemoryType? type = doc.type;
        if (type != MemoryType.impressionRelation &&
            type != MemoryType.belief) {
          continue;
        }
        final String? id = doc.id;
        final String? summary = doc.summary?.trim();
        if (id == null || id.isEmpty || id.startsWith('ss-')) continue;
        if (summary == null || summary.isEmpty) continue;
        final double score = doc.salience ?? doc.confidence ?? 0.0;
        if (score < highSalienceThreshold) continue;
        candidates.add((
          score: score,
          updatedAt: doc.updatedAt ?? '',
          id: id,
          summary: summary,
        ));
      }
    }
    candidates.sort((a, b) {
      final int byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      final int byTime = b.updatedAt.compareTo(a.updatedAt);
      if (byTime != 0) return byTime;
      return a.id.compareTo(b.id);
    });
    final List<String> lines = <String>[];
    int usedChars = '## 高显著常驻\n'.runes.length;
    for (final item in candidates) {
      if (lines.length >= highSalienceMaxCount) break;
      final String line = _fit(
        item.summary,
        item.id,
        highSalienceLineLimit,
      );
      final int cost = line.runes.length + 1;
      if (usedChars + cost > kHighSalienceBlockMaxChars) break;
      usedChars += cost;
      lines.add(line);
    }
    return List<String>.unmodifiable(lines);
  }

  static void _writeLines(StringBuffer buffer, List<String> lines) {
    if (lines.isEmpty) {
      buffer.writeln('- 暂无');
      return;
    }
    for (final String line in lines) {
      buffer.writeln(line);
    }
  }

  /// 月层：近 12 个月，一个月一行。
  List<String> _monthLines(List<DayRollup> days) {
    final Map<String, List<DayRollup>> grouped = <String, List<DayRollup>>{};
    for (final DayRollup day in days) {
      final DateTime? at = day.startAt;
      if (at == null) continue;
      final String key = '${at.year.toString().padLeft(4, '0')}-'
          '${at.month.toString().padLeft(2, '0')}';
      grouped.putIfAbsent(key, () => <DayRollup>[]).add(day);
    }
    final List<String> keys = grouped.keys.toList()..sort();
    final List<String> recent = keys.length <= monthCount
        ? keys
        : keys.sublist(keys.length - monthCount);

    final List<String> lines = <String>[];
    for (final String key in recent) {
      final List<DayRollup> bucket = grouped[key]!;
      final DayRollup last = bucket.last;
      final int totalSources = bucket.fold<int>(
        0,
        (int sum, DayRollup day) => sum + day.sourceCount,
      );
      final String head = '$key 月：${bucket.length} 天有记录、'
          '$totalSources 项变化';
      lines.add(_fit(head, last.episodeId, monthLineLimit));
    }
    return lines;
  }

  /// 周层：近 5 周，一周一行。
  List<String> _weekLines(List<DayRollup> days) {
    final Map<DateTime, List<DayRollup>> grouped = <DateTime, List<DayRollup>>{};
    for (final DayRollup day in days) {
      final DateTime? at = day.startAt;
      if (at == null) continue;
      final DateTime weekStart = LocalDay.weekOf(at).weekStart;
      grouped.putIfAbsent(weekStart, () => <DayRollup>[]).add(day);
    }
    final List<DateTime> keys = grouped.keys.toList()..sort();
    final List<DateTime> recent = keys.length <= weekCount
        ? keys
        : keys.sublist(keys.length - weekCount);

    final List<String> lines = <String>[];
    for (final DateTime weekStart in recent) {
      final List<DayRollup> bucket = grouped[weekStart]!;
      final DayRollup last = bucket.last;
      final DateTime weekEnd =
          LocalDay.weekOf(weekStart).weekEnd.subtract(const Duration(days: 1));
      final String range = '${_md(weekStart)}→${_md(weekEnd)}';
      final String head = '$range 周：${bucket.length} 天、'
          '${_truncate(last.theme, 20)}';
      lines.add(_fit(head, last.episodeId, weekLineLimit));
    }
    return lines;
  }

  /// 日层：最近 3 天，一天一行。
  List<String> _dayLines(List<DayRollup> days) {
    final List<DayRollup> recent = days.length <= dayCount
        ? days
        : days.sublist(days.length - dayCount);
    final List<String> lines = <String>[];
    for (final DayRollup day in recent) {
      final DateTime? at = day.startAt;
      final String label = at == null ? day.periodStart : _md(at);
      final String head = '$label ${_truncate(day.theme, 60)}';
      lines.add(_fit(head, day.episodeId, dayLineLimit));
    }
    return lines;
  }

  /// `MM-DD` 日期标签。
  ///
  /// 入参必须是**本地时刻**：月 / 周 / 日三层的日期一律按本地日界取值
  /// （契约 `04` §4.4）。`DayRollup.startAt` 已把带偏移的 ISO 串统一
  /// `toLocal()`，这里的入参要么来自它、要么是本地构造的日界，
  /// 因此本方法**不再做时区换算**——换算只允许在那一处发生。
  static String _md(DateTime at) =>
      '${at.month.toString().padLeft(2, '0')}-'
      '${at.day.toString().padLeft(2, '0')}';

  /// 拼成 `- [head]（id）` 并压到单行上限内。
  ///
  /// 行首必须是 `- [`、行尾必须带全角括号 ID：`AssemblyInputsSource` 的
  /// indexIds 解析只认这种行（正则取行内**最后**一个括号内容当 ID）。
  /// 压缩时**只压 head，不压 ID**——ID 被截断就跳不回去了。
  static String _fit(String head, String id, int limit) {
    final String tail = '（$id）';
    final String prefix = '- [';
    final String suffix = ']';
    final int fixed = prefix.length + suffix.length + tail.length;
    final int room = limit - fixed;
    final String body = room <= 0 ? '' : _truncate(head, room);
    return '$prefix$body$suffix$tail';
  }

  static String _truncate(String raw, int limit) {
    final String trimmed = raw.trim();
    if (trimmed.length <= limit) return trimmed;
    if (limit <= 1) return '…';
    return '${trimmed.substring(0, limit - 1)}…';
  }
}
