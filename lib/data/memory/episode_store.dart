/// 每日 Episode 汇总（契约 `04` §4.1.3）——一天一条。
///
/// ## 三个时间字段必须分开
///
/// | 字段 | 含义 | 重跑时 |
/// |---|---|---|
/// | `period.start` / `period.end` | 这条 episode **覆盖**的区间 | 不变 |
/// | `occurred_at` | **生成**时刻（触发时刻） | 保留首次的值 |
/// | `updated_at` | 内容**最后改写**时刻 | 每次刷新 |
///
/// 三者分开不是为了好看：`period` 是幂等键的一半，重跑必须保持不变；
/// `occurred_at` 是「这条是什么时候生成的」锚点，被重跑改写会让「昨天的日记」
/// 变成「今天的日记」；`updated_at` 才是「我什么时候改的」。
///
/// ## 幂等键 `(personaKey, period.start)`
///
/// episode ID 由 `period.start` **确定性**推导（同一日 → 同一 ID → 同一路径），
/// 所以同日重跑走 `revision + 1` 覆盖同一个文件，不新建第二条，也不靠扫盘比对。
///
/// ## 没有新内容的日子也要有一条
///
/// §4.1.3 的触发是每天 00:00，不是「有新东西才写」。空白的日子同样留一条，
/// 正文写明「本日无新观察」——留空文件与「这天不存在」在读取侧无法区分，
/// 而「那天什么都没发生」本身是信息（它解释了为什么周 rollup 那一行很短）。
library;

import 'package:drift/drift.dart';

import '../../core/logging/app_logger.dart';
import '../db/databases.dart';
import 'date_range.dart';
import 'local_day.dart';
import 'memory_document.dart';
import 'memory_errors.dart';
import 'memory_path_jail.dart';
import 'memory_store.dart';
import 'rollup_store.dart';
import 'stamped_ids.dart';

/// 一次日汇总的产物描述。
///
/// [periodStart] / [periodEnd] 回的是**实际使用**的区间（调用方传了更宽的区间时
/// 会被规范化为 `start` 所在的那个本地日），不是入参原样。
class EpisodeRef {
  const EpisodeRef({
    required this.id,
    required this.revision,
    required this.path,
    required this.contentHash,
    required this.periodStart,
    required this.periodEnd,
    required this.occurredAt,
    required this.updatedAt,
    required this.salience,
    required this.sourceCount,
  });

  final String id;
  final int revision;
  final String path;
  final String contentHash;
  final DateTime periodStart;
  final DateTime periodEnd;
  final DateTime occurredAt;
  final DateTime updatedAt;
  final double salience;
  final int sourceCount;

  /// 这一天没有任何可汇总的源。
  bool get isEmpty => sourceCount == 0;

  @override
  String toString() =>
      'EpisodeRef($id rev=$revision sources=$sourceCount empty=$isEmpty '
      '${periodStart.toIso8601String()} → ${periodEnd.toIso8601String()})';
}

/// 当日各源的收集结果。
class _DaySources {
  _DaySources();

  final List<String> refs = <String>[];
  final List<String> lines = <String>[];
  int taskCount = 0;
  int recordCount = 0;
  int segmentCount = 0;
  int episodeCount = 0;

  bool get isEmpty => refs.isEmpty;

  void add({
    required String ref,
    required String line,
    required _SourceKind kind,
  }) {
    refs.add(ref);
    lines.add(line);
    switch (kind) {
      case _SourceKind.task:
        taskCount++;
      case _SourceKind.record:
        recordCount++;
      case _SourceKind.segment:
        segmentCount++;
      case _SourceKind.episode:
        episodeCount++;
    }
  }
}

enum _SourceKind { task, record, segment, episode }

/// 每日 Episode 汇总器。
///
/// 只做「把一天里发生过的 L3 变化压成一条 episode」，不做调度——00:00 的触发点
/// 在调用方（本仓当前没有定时器，见 M3 报告「未验证段」）。
class EpisodeStore {
  EpisodeStore({
    required this.store,
    this.taskDatabase,
    this.recordsDatabase,
    this.obsDatabase,
    this.rollupStore,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final MemoryStore store;
  final TaskDatabase? taskDatabase;
  final RecordsDatabase? recordsDatabase;
  final ObsDatabase? obsDatabase;

  /// 可选：汇总成功后把这一天的 rollup 记进 `rollups.json`，供三层索引渲染。
  final RollupStore? rollupStore;

  final DateTime Function() _clock;

  /// 每类源最多取多少条，防止一天几千条变更把正文顶过 64 KiB。
  static const int perKindLimit = 40;

  /// 汇总 `period.start` 所在的那一天，返回落盘结果。
  ///
  /// [period] 左闭右开；传进来的区间比一天宽时按 `start` 所在的本地日汇总
  /// （[EpisodeRef.periodStart] / [EpisodeRef.periodEnd] 会回实际区间）。
  Future<EpisodeRef> rollupDaily(String personaKey, DateRange period) async {
    if (personaKey.isEmpty) {
      throw const MemoryWriteException(
        MemoryErrorCode.unavailable,
        detail: 'persona_missing',
      );
    }
    final DateTime dayStart = LocalDay.boundary(period.start).dayStart;
    final DateTime dayEnd = LocalDay.boundary(period.start).dayEnd;
    final DateTime now = _clock();

    final String episodeId = _episodeIdFor(personaKey, dayStart);
    final String relativePath = 'episodes/$episodeId.md';

    // 先读盘拿真 revision：MemoryStore.write 内部还会再核一次，
    // 这里读是为了让 frontMatter.revision 与 existingRevision 同时正确。
    final String? existingRaw = await store.readRaw(personaKey, relativePath);
    final MemoryDocument? existing = existingRaw == null
        ? null
        : MemoryDocument.tryParse(existingRaw);
    final int diskRevision = existing?.revision ?? 0;

    final _DaySources sources = await _collectSources(
      personaKey: personaKey,
      dayStart: dayStart,
      dayEnd: dayEnd,
      selfEpisodeId: episodeId,
    );

    // occurred_at 保留首次生成时刻：重跑不改写「这条是什么时候生成的」。
    final String occurredAt = existing?.occurredAt ??
        IsoTime.local(dayStart.add(const Duration(days: 1)));
    final double salience = _salienceOf(sources);
    final String summary = _summaryOf(dayStart, sources);

    final Map<String, Object?> frontMatter = <String, Object?>{
      'id': episodeId,
      'persona_key': personaKey,
      'type': 'episode',
      'revision': diskRevision + 1,
      'summary': summary,
      'updated_at': IsoTime.local(now),
      'sources': sources.isEmpty
          // 空日也必须给一个可解析的来源：契约 §4.2.2 要求 sources 非空，
          // 而「这天什么都没发生」的权威来源只能是日界本身。`day:` 是契约
          // 注册的来源种类，按日历日形态解析（见 `04` §4.2.2），不靠集合成员。
          ? <String>[_emptyDaySource(dayStart)]
          : List<String>.unmodifiable(sources.refs),
      'confidence': null,
      'status': 'active',
      'backing_mode': 'retiring',
      'occurred_at': occurredAt,
      'salience': salience,
      'period': <String, Object?>{
        'start': IsoTime.local(dayStart),
        'end': IsoTime.local(dayEnd),
      },
    };

    final MemoryValidationContextExtra extra = MemoryValidationContextExtra(
      // 这里**不再**把 `day:` 塞进 knownObjectIds。校验器现在按形态判定它，
      // 塞进去等于让写链自证通过：文件里写着 day:、上下文里又有 day:，
      // 而离开这条路径的复检（导入检查、巡检）永远拿不到这份上下文，
      // 于是同一份数据在写时合法、在导入时判成孤儿（M7 判据 11 被这一条卡住）。
      knownObjectIds: <String>{
        ...sources.refs.where((String ref) => !ref.contains(':')),
      },
      knownTaskIds: sources.refs
          .where((String ref) => ref.startsWith('task:'))
          .map((String ref) => ref.substring(5))
          .toSet(),
      knownRecordIds: sources.refs
          .where((String ref) => ref.startsWith('record:'))
          .map((String ref) => ref.substring(7))
          .toSet(),
      knownCauseIds: sources.refs
          .where((String ref) => ref.startsWith('event:'))
          .map((String ref) => ref.substring(6))
          .toSet(),
    );

    final String body = _renderBody(
      dayStart: dayStart,
      dayEnd: dayEnd,
      sources: sources,
      salience: salience,
    );

    MemoryWriteResult result;
    try {
      result = await store.write(
        personaKey: personaKey,
        relativePath: relativePath,
        frontMatter: frontMatter,
        body: body,
        existingRevision: diskRevision,
        extra: extra,
        actorKind: 'system',
        note: 'daily_rollup',
      );
    } on MemoryWriteException catch (error) {
      AppLogger.instance.w(
        '日 episode 写入被拒 path=$relativePath reason=${error.code.name}:${error.detail}',
        tag: LogTag.db,
      );
      rethrow;
    }

    final RollupStore? rollups = rollupStore;
    if (rollups != null) {
      await rollups.recordDay(
        personaKey,
        DayRollup(
          periodStart: IsoTime.local(dayStart),
          periodEnd: IsoTime.local(dayEnd),
          episodeId: episodeId,
          theme: summary,
          salience: salience,
          sourceCount: sources.refs.length,
          revision: result.revision,
        ),
      );
    }

    AppLogger.instance.i(
      '日 episode 落盘 id=$episodeId rev=${result.revision} sources=${sources.refs.length}',
      tag: LogTag.db,
    );

    return EpisodeRef(
      id: episodeId,
      revision: result.revision,
      path: relativePath,
      contentHash: result.contentHash,
      periodStart: dayStart,
      periodEnd: dayEnd,
      occurredAt: IsoTime.tryParse(occurredAt) ?? dayStart,
      updatedAt: now,
      salience: salience,
      sourceCount: sources.refs.length,
    );
  }

  /// 该日是否已经汇总过（同一天是否已有 episode 落盘）。
  ///
  /// 启动补跑用它挡掉重复：契约允许「重启补跑走 revision + 1」，但每次启动都
  /// 重写同一天只会让 revision 虚增，而内容一字不变。
  Future<bool> hasDaily(String personaKey, DateTime at) async {
    final DateTime dayStart = LocalDay.boundary(at).dayStart;
    final String path = 'episodes/${_episodeIdFor(personaKey, dayStart)}.md';
    final String? raw = await store.readRaw(personaKey, path);
    return raw != null && raw.isNotEmpty;
  }

  /// 由 `period.start` 确定性推导 episode ID。
  ///
  /// salt 取 personaKey 的稳定散列：同一个 persona 的同一天永远得到同一个 ID，
  /// 重启进程也不会变（StampedIds 的默认 salt 是进程随机的，这里必须显式给）。
  /// 散列算法与拼装都收在 `StampedIds`：本类只转发，避免第二份实现漂移。
  String _episodeIdFor(String personaKey, DateTime dayStart) =>
      StampedIds.episodeForPersona(personaKey, dayStart);

  static String _emptyDaySource(DateTime dayStart) =>
      'day:${dayStart.year.toString().padLeft(4, '0')}-'
      '${dayStart.month.toString().padLeft(2, '0')}-'
      '${dayStart.day.toString().padLeft(2, '0')}';

  Future<_DaySources> _collectSources({
    required String personaKey,
    required DateTime dayStart,
    required DateTime dayEnd,
    required String selfEpisodeId,
  }) async {
    final _DaySources sources = _DaySources();
    await _collectEpisodes(sources, personaKey, dayStart, dayEnd, selfEpisodeId);
    await _collectTasks(sources, dayStart, dayEnd);
    await _collectRecords(sources, dayStart, dayEnd);
    await _collectSegments(sources, dayStart, dayEnd);
    return sources;
  }

  /// 当日已有的其它 episode（会话归档、事件片段）——它们是「经历」这一类的源。
  Future<void> _collectEpisodes(
    _DaySources sources,
    String personaKey,
    DateTime dayStart,
    DateTime dayEnd,
    String selfEpisodeId,
  ) async {
    List<String> paths;
    try {
      paths = await store.listArea(personaKey, MemoryArea.episodes);
    } on MemoryWriteException catch (error) {
      AppLogger.instance.w(
        '日 episode·既有经历扫描失败 type=${error.code.name}',
        tag: LogTag.db,
      );
      return;
    }
    int taken = 0;
    for (final String path in paths) {
      if (taken >= perKindLimit) break;
      final String? raw = await store.readRaw(personaKey, path);
      if (raw == null) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) continue;
      final String? id = doc.id;
      if (id == null || id == selfEpisodeId) continue;
      if (doc.status?.wire != 'active') continue;
      final DateTime? at = IsoTime.tryParse(doc.occurredAt);
      if (at == null) continue;
      final DateTime local = at.toLocal();
      if (local.isBefore(dayStart) || !local.isBefore(dayEnd)) continue;
      sources.add(
        ref: id,
        line: '- 经历：${_truncate(doc.summary ?? id, 80)}（$id）',
        kind: _SourceKind.episode,
      );
      taken++;
    }
  }

  Future<void> _collectTasks(
    _DaySources sources,
    DateTime dayStart,
    DateTime dayEnd,
  ) async {
    final TaskDatabase? db = taskDatabase;
    if (db == null) return;
    try {
      final List<TaskRow> rows = await (db.select(db.tasks)
            ..where(($TasksTable t) =>
                t.deletedAt.isNull() &
                t.updatedAt.isBiggerOrEqualValue(dayStart) &
                t.updatedAt.isSmallerThanValue(dayEnd))
            ..orderBy(<OrderClauseGenerator<$TasksTable>>[
              ($TasksTable t) => OrderingTerm.desc(t.updatedAt),
            ])
            ..limit(perKindLimit))
          .get();
      for (final row in rows) {
        final String state = row.status == 'completed' ? '完成' : '更新';
        sources.add(
          ref: 'task:${row.id}',
          line: '- 任务：$state「${_truncate(row.title, 60)}」（task:${row.id}）',
          kind: _SourceKind.task,
        );
      }
    } catch (error) {
      AppLogger.instance.w(
        '日 episode·任务失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
  }

  Future<void> _collectRecords(
    _DaySources sources,
    DateTime dayStart,
    DateTime dayEnd,
  ) async {
    final RecordsDatabase? db = recordsDatabase;
    if (db == null) return;
    try {
      final List<RecordV2Row> rows = await (db.select(db.recordsV2)
            ..where(($RecordsV2Table r) =>
                r.deletedAt.isNull() &
                r.updatedAt.isBiggerOrEqualValue(dayStart) &
                r.updatedAt.isSmallerThanValue(dayEnd))
            ..orderBy(<OrderClauseGenerator<$RecordsV2Table>>[
              ($RecordsV2Table r) => OrderingTerm.desc(r.updatedAt),
            ])
            ..limit(perKindLimit))
          .get();
      for (final RecordV2Row row in rows) {
        sources.add(
          ref: 'record:${row.id}',
          line: '- 记录：${_truncate(row.title, 60)}（record:${row.id}）',
          kind: _SourceKind.record,
        );
      }
    } catch (error) {
      AppLogger.instance.w(
        '日 episode·记录失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
  }

  Future<void> _collectSegments(
    _DaySources sources,
    DateTime dayStart,
    DateTime dayEnd,
  ) async {
    final ObsDatabase? db = obsDatabase;
    if (db == null) return;
    try {
      final int startMs = dayStart.millisecondsSinceEpoch;
      final int endMs = dayEnd.millisecondsSinceEpoch;
      final List<ActivitySegment> rows =
          await (db.select(db.activitySegments)
                ..where(($ActivitySegmentsTable s) =>
                    s.interleaved.equals(0) &
                    s.endAt.isBiggerOrEqualValue(startMs) &
                    s.endAt.isSmallerThanValue(endMs))
                ..orderBy(<OrderClauseGenerator<$ActivitySegmentsTable>>[
                  ($ActivitySegmentsTable s) => OrderingTerm.desc(s.endAt),
                ])
                ..limit(perKindLimit))
              .get();
      for (final ActivitySegment row in rows) {
        final String label = row.primaryLabel.isEmpty ? '未标注活动' : row.primaryLabel;
        sources.add(
          ref: 'event:${row.id}',
          line: '- 活动：${_truncate(label, 60)}（event:${row.id}）',
          kind: _SourceKind.segment,
        );
      }
    } catch (error) {
      AppLogger.instance.w(
        '日 episode·观察段失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
  }

  /// salience 现算不落表：按「这一天有多少种源、多少条变更」定。
  ///
  /// 纯函数，同样的源永远得到同样的值——重跑不会因为时钟变了而改 salience，
  /// 否则同日两次汇总会产出不同的 front-matter，revision 递增就失去意义。
  static double _salienceOf(_DaySources sources) {
    if (sources.isEmpty) return 0.1;
    int kinds = 0;
    if (sources.taskCount > 0) kinds++;
    if (sources.recordCount > 0) kinds++;
    if (sources.segmentCount > 0) kinds++;
    if (sources.episodeCount > 0) kinds++;
    final int total = sources.refs.length;
    final double value = 0.25 +
        kinds * 0.1 +
        (total >= 10 ? 0.15 : total >= 3 ? 0.08 : 0.02);
    return double.parse(value.clamp(0.0, 0.95).toStringAsFixed(2));
  }

  static String _summaryOf(DateTime dayStart, _DaySources sources) {
    final String day = '${dayStart.month} 月 ${dayStart.day} 日';
    if (sources.isEmpty) return '$day：本日无新观察';
    final List<String> parts = <String>[];
    if (sources.taskCount > 0) parts.add('任务 ${sources.taskCount} 项');
    if (sources.recordCount > 0) parts.add('记录 ${sources.recordCount} 条');
    if (sources.segmentCount > 0) parts.add('活动 ${sources.segmentCount} 段');
    if (sources.episodeCount > 0) parts.add('经历 ${sources.episodeCount} 条');
    final String summary = '$day：${parts.join('、')}';
    return summary.length <= 200 ? summary : _truncate(summary, 200);
  }

  /// 正文按 §4.2.4 的纪律：第一段写「做了什么 + 结论」，产物引用是可解析 ID，
  /// 时间一律 ISO 8601 带时区；不存对话原文。
  static String _renderBody({
    required DateTime dayStart,
    required DateTime dayEnd,
    required _DaySources sources,
    required double salience,
  }) {
    final StringBuffer buffer = StringBuffer();
    buffer.writeln('# ${dayStart.year} 年 ${dayStart.month} 月 ${dayStart.day} 日');
    buffer.writeln();
    if (sources.isEmpty) {
      buffer.writeln('本日无新观察。');
      buffer.writeln();
      buffer.writeln('- 覆盖区间：${IsoTime.local(dayStart)} → ${IsoTime.local(dayEnd)}');
      buffer.writeln('- 显著性：$salience');
      return buffer.toString();
    }
    buffer.writeln(
      '本日共 ${sources.refs.length} 项变化，压成一条日记：'
      '任务 ${sources.taskCount}、记录 ${sources.recordCount}、'
      '活动 ${sources.segmentCount}、经历 ${sources.episodeCount}。',
    );
    buffer.writeln();
    for (final String line in sources.lines) {
      buffer.writeln(line);
    }
    buffer.writeln();
    buffer.writeln('- 覆盖区间：${IsoTime.local(dayStart)} → ${IsoTime.local(dayEnd)}');
    buffer.writeln('- 显著性：$salience');
    return buffer.toString();
  }

  static String _truncate(String raw, int limit) {
    final String trimmed = raw.trim();
    if (trimmed.length <= limit) return trimmed;
    return '${trimmed.substring(0, limit)}…';
  }
}
