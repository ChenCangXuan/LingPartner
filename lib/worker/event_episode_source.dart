/// 事件型 episode 的**生产端**（W1-1a2）。
///
/// ## 这个文件补的是什么
///
/// 巩固的证据只能来自**心智对象**（`MemoryArea` 下的 7 个目录）——
/// 任务、观察段、触达效果这些库表**不在其中**，所以它们无法直接进巩固。
///
/// `Archiver`（`router/archive.dart`）负责把**会话归档**写成 episode，
/// 但它只接受 `SessionArchive`（一次会话的完整归档），不适合承载
/// 「一条任务做完了」这种细粒度事件。
///
/// 本文件补的就是这条：把三类**确定性事件**写成最小 episode 文档，
/// 于是它们成为巩固可读的心智对象。
///
/// ## 三条纪律
///
/// 1. **不自己落盘**：一律经 `MemoryStore.write`（唯一心智写入口）。
///    它内部跑 `MemoryWriteValidator`，并负责 revision 递增。
/// 2. **`revision` 取真值**，绝不用毫秒时间戳冒充。
///    `Consolidator` 用全部证据项推进水位，`advance` 只升不降——
///    拿时间戳当 revision，推一次之后该对象永远 ≥ 水位，
///    巩固从第二轮起静默不再跑。这是最难查的一类缺陷。
/// 3. **幂等按 `sources` 反查**，不靠时间窗：
///    同一件已完成的事跑两轮，只能有一份 episode。
///
/// ## 为什么用 `task-` / `seg-` / `outreach-` 三个前缀
///
/// `arch-` 是 `Archiver` 的会话归档编号（`SessionArchive.makeId`），
/// 两者混用会让 `episodes/` 下出现两种语义的 ID，回溯时分不清
/// 「这是哪一次会话」还是「这是哪一件任务」。
library;

import 'dart:async';

import 'package:drift/drift.dart';

import '../core/logging/app_logger.dart';
import '../core/utils/task_date_utils.dart';
import '../data/db/databases.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/person_table.dart';
import 'person_mention_extractor.dart';

/// 一轮生产的结果。
class EventEpisodeReport {
  const EventEpisodeReport({
    this.taskEpisodes = 0,
    this.segmentEpisodes = 0,
    this.outreachEpisodes = 0,
    this.skipped = 0,
    this.personMentions = 0,
  });

  final int taskEpisodes;
  final int segmentEpisodes;
  final int outreachEpisodes;

  /// 已存在而跳过（幂等命中）的条数。
  final int skipped;

  /// 本轮从 episode 文本里抽到并写进人物表的「提及」条数（D39）。
  ///
  /// 计数是**提及次数**而不是新增行数：已有名字再被提到一次也计 1
  /// （`04` §4.6.6 的 `mention_count` 就是这个口径）。
  final int personMentions;

  int get written => taskEpisodes + segmentEpisodes + outreachEpisodes;

  Map<String, Object?> toJson() => <String, Object?>{
    'taskEpisodes': taskEpisodes,
    'segmentEpisodes': segmentEpisodes,
    'outreachEpisodes': outreachEpisodes,
    'skipped': skipped,
    'personMentions': personMentions,
  };

  @override
  String toString() =>
      'episodes task=$taskEpisodes seg=$segmentEpisodes outreach=$outreachEpisodes '
      'skipped=$skipped persons=$personMentions';
}

/// 把「任务完成 / 观察段 / 触达效果」写成 episode。
class EventEpisodeSource {
  EventEpisodeSource({
    required this.store,
    required this.taskDatabase,
    required this.partnerDatabase,
    this.obsDatabase,
    this.personTable,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final MemoryStore store;
  final TaskDatabase taskDatabase;
  final PartnerDatabase partnerDatabase;

  /// 人物表（D39）。可空：单元测试与未装配人物表的宿主可以只产 episode。
  ///
  /// **为什么写在这里**：`04` §4.6.6 规定「新名字首次出现 → `person_upsert`
  /// 新建一行，`first_seen` 填当前 episode ID」。episode 就是「首次出现」那一刻
  /// 的载体，所以写入点只能在 episode 落盘之后——早于它，`first_seen`
  /// 会指向一个还不存在的对象。
  final PersonTable? personTable;

  /// 观察库（`activity_segments` 在它里面）。可空：观察未启用时只产另两类。
  final ObsDatabase? obsDatabase;

  final DateTime Function() _clock;

  /// 观察段的最短时长：短于它的碎片不进 episode。
  ///
  /// 理由：5 分钟以下的段多半是「切了个 App 又切回来」，写成经历是噪声。
  static const Duration minSegmentDuration = Duration(minutes: 5);

  /// 单轮单类上限（防一次补齐把心智目录灌爆）。
  static const int perKindLimit = 20;

  /// 跑一轮。
  Future<EventEpisodeReport> writeFromSources({
    required String personaKey,
    required DateTime since,
    int maxItems = perKindLimit,
  }) async {
    int tasks = 0;
    int segments = 0;
    int outreach = 0;
    int skipped = 0;

    final _Existing existing = await _loadExisting(personaKey);
    // 本轮真的写出去的 episode 的「文本 + 身份」，供人物表抽取（D39）。
    final List<_MentionSource> mentions = <_MentionSource>[];

    try {
      final _Counted counted = await _writeTaskEpisodes(
        personaKey: personaKey,
        since: since,
        maxItems: maxItems,
        existing: existing,
        mentions: mentions,
      );
      tasks = counted.written;
      skipped += counted.skipped;
    } catch (error) {
      AppLogger.instance.w(
        '事件 episode·任务失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }

    try {
      final _Counted counted = await _writeSegmentEpisodes(
        personaKey: personaKey,
        since: since,
        maxItems: maxItems,
        existing: existing,
      );
      segments = counted.written;
      skipped += counted.skipped;
    } catch (error) {
      AppLogger.instance.w(
        '事件 episode·观察段失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }

    try {
      final _Counted counted = await _writeOutreachEpisodes(
        personaKey: personaKey,
        since: since,
        maxItems: maxItems,
        existing: existing,
        mentions: mentions,
      );
      outreach = counted.written;
      skipped += counted.skipped;
    } catch (error) {
      AppLogger.instance.w(
        '事件 episode·触达失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }

    final int personMentions = await _writePersonMentions(
      personaKey: personaKey,
      mentions: mentions,
    );

    final EventEpisodeReport report = EventEpisodeReport(
      taskEpisodes: tasks,
      segmentEpisodes: segments,
      outreachEpisodes: outreach,
      skipped: skipped,
      personMentions: personMentions,
    );
    if (report.written > 0) {
      AppLogger.instance.i('事件 episode 一轮 $report', tag: LogTag.db);
    }
    return report;
  }

  // ---------------------------------------------------------------------------
  // 三类源
  // ---------------------------------------------------------------------------

  Future<_Counted> _writeTaskEpisodes({
    required String personaKey,
    required DateTime since,
    required int maxItems,
    required _Existing existing,
    required List<_MentionSource> mentions,
  }) async {
    final List<TaskRow> rows = await (taskDatabase.select(taskDatabase.tasks)
          ..where(
            (t) =>
                t.status.equals('completed') &
                t.deletedAt.isNull() &
                t.completedAt.isBiggerOrEqualValue(since),
          )
          ..limit(maxItems))
        .get();

    int written = 0;
    int skipped = 0;
    for (final TaskRow task in rows) {
      final String source = 'task:${task.id}';
      if (existing.hasSource(source)) {
        skipped += 1;
        continue;
      }
      final DateTime occurredAt = task.completedAt ?? _clock();
      final bool ok = await _writeOne(
        personaKey: personaKey,
        episodeId: 'task-${task.id}',
        source: source,
        summary: _truncate(task.title, 200),
        body: _taskBody(task),
        occurredAt: occurredAt,
        salience: 0.6,
        extra: MemoryValidationContextExtra(
          knownTaskIds: <String>{'${task.id}'},
        ),
      );
      if (ok) {
        written += 1;
        // 人物表只在 episode **真写出去**之后更新：写失败却记了 first_seen，
        // 那个 ID 就指向一个不存在的对象（I3 断链）。
        mentions.add(
          _MentionSource(
            text: '${task.title}\n${task.content}',
            episodeId: 'task-${task.id}',
            at: occurredAt,
          ),
        );
      }
    }
    return _Counted(written: written, skipped: skipped);
  }

  Future<_Counted> _writeSegmentEpisodes({
    required String personaKey,
    required DateTime since,
    required int maxItems,
    required _Existing existing,
  }) async {
    final ObsDatabase? obs = obsDatabase;
    if (obs == null) return const _Counted(written: 0, skipped: 0);

    final int sinceMs = since.millisecondsSinceEpoch;
    final int minEndMs = _clock()
        .subtract(minSegmentDuration)
        .millisecondsSinceEpoch;

    final List<ActivitySegment> rows =
        await (obs.select(obs.activitySegments)
              ..where(
                (s) =>
                    s.interleaved.equals(0) &
                    s.endAt.isBiggerOrEqualValue(sinceMs) &
                    s.endAt.isSmallerOrEqualValue(_clock().millisecondsSinceEpoch),
              )
              ..limit(maxItems))
            .get();

    int written = 0;
    int skipped = 0;
    for (final ActivitySegment seg in rows) {
      final int durationMs = seg.endAt - seg.startAt;
      if (durationMs < minSegmentDuration.inMilliseconds) continue;
      // **`sources` 只认 `task:` / `record:` / `event:` 三前缀**
      // （`BusinessDomainPointer.prefixes`，校验器第 5 项）。
      // 观察段属于「可回查的观察事件」，用 `event:`；
      // 用 `seg:` 会被判 `source_unresolved` 直接拒写。
      final String source = 'event:${seg.id}';
      if (existing.hasSource(source)) {
        skipped += 1;
        continue;
      }
      final DateTime startAt = DateTime.fromMillisecondsSinceEpoch(
        seg.startAt,
        isUtc: true,
      );
      final DateTime endAt = DateTime.fromMillisecondsSinceEpoch(
        seg.endAt,
        isUtc: true,
      );
      final bool ok = await _writeOne(
        personaKey: personaKey,
        episodeId: 'seg-${seg.id}',
        source: source,
        summary: _truncate('${seg.primaryLabel} · ${_durationLabel(durationMs)}', 200),
        body: _segmentBody(seg, startAt, endAt),
        occurredAt: endAt,
        salience: 0.4,
        extra: MemoryValidationContextExtra(
          knownCauseIds: <String>{seg.id},
        ),
      );
      if (ok) written += 1;
    }
    // 记录最短门槛，避免未使用告警（同时是文档化的取值点）。
    if (minEndMs < 0) return _Counted(written: written, skipped: skipped);
    return _Counted(written: written, skipped: skipped);
  }

  Future<_Counted> _writeOutreachEpisodes({
    required String personaKey,
    required DateTime since,
    required int maxItems,
    required _Existing existing,
    required List<_MentionSource> mentions,
  }) async {
    // **回应在 `outreach_effects` 表，不在 `outreach` 表**：
    // `outreach` 是待决项（state/occurrenceAt），`outreach_effects` 才是
    // 「展示过没有、用户回应了什么、业务变没变」（一行 = 一次触达的完整效果）。
    // 两张表按 `id` 一一对应（effects.id 就是 outreachId）。
    final List<OutreachEffect> effects =
        await (partnerDatabase.select(partnerDatabase.outreachEffects)
              ..where(
                (e) =>
                    e.userResponse.isNotValue('none') &
                    // `outreach_effects` 没有 `updated_at`：它是一次触达的
                    // 完整效果记录，时间口径是 `respondedAt`（用户回应时刻）
                    // 与 `observedAt`（效果观测时刻）。这里按回应时刻筛。
                    e.respondedAt.isBiggerOrEqualValue(
                      since.millisecondsSinceEpoch,
                    ),
              )
              ..limit(maxItems))
            .get();

    int written = 0;
    int skipped = 0;
    for (final OutreachEffect effect in effects) {
      // 触达是**任务提醒**驱动的，业务域指针用 `task:<sourceId>`；
      // `outreach:` 不在三前缀闭集里，会被校验器拒。
      final String source = 'task:${effect.id}';
      if (existing.hasSource(source)) {
        skipped += 1;
        continue;
      }

      final OutreachData? pending = await (partnerDatabase.select(
        partnerDatabase.outreach,
      )..where((o) => o.id.equals(effect.id))).getSingleOrNull();

      final DateTime occurrenceAt = pending == null
          ? DateTime.fromMillisecondsSinceEpoch(
              effect.respondedAt ?? since.millisecondsSinceEpoch,
              isUtc: true,
            )
          : DateTime.fromMillisecondsSinceEpoch(
              pending.occurrenceAt,
              isUtc: true,
            );

      final bool ok = await _writeOne(
        personaKey: personaKey,
        episodeId: 'outreach-${effect.id}',
        source: source,
        summary: _truncate(
          '${pending?.kind ?? "outreach"} · 用户回应 ${effect.userResponse}',
          200,
        ),
        body: _outreachBody(
          kind: pending?.kind ?? 'outreach',
          response: effect.userResponse,
          surface: effect.shownSurface ?? '',
        ),
        occurredAt: occurrenceAt,
        salience: 0.5,
        extra: MemoryValidationContextExtra(
          knownTaskIds: <String>{effect.id},
        ),
      );
      if (ok) {
        written += 1;
        mentions.add(
          _MentionSource(
            text: effect.userResponse,
            episodeId: 'outreach-${effect.id}',
            at: occurrenceAt,
          ),
        );
      }
    }
    return _Counted(written: written, skipped: skipped);
  }

  // ---------------------------------------------------------------------------
  // 写入
  // ---------------------------------------------------------------------------

  /// 写一条 episode。返回是否真的写了（幂等命中或校验失败都返回 false）。
  Future<bool> _writeOne({
    required String personaKey,
    required String episodeId,
    required String source,
    required String summary,
    required String body,
    required DateTime occurredAt,
    required double salience,
    required MemoryValidationContextExtra extra,
  }) async {
    final String relativePath = 'episodes/$episodeId.md';
    final DateTime now = _clock();

    // 已存在就按「补记」处理：revision 前进一格，让巩固重新看到它。
    final String? existingRaw = await store.readRaw(personaKey, relativePath);
    int diskRevision = 0;
    if (existingRaw != null) {
      final MemoryDocument? doc = MemoryDocument.tryParse(existingRaw);
      final Object? rev = doc?.frontMatter['revision'];
      diskRevision = rev is int ? rev : 0;
    }

    final Map<String, Object?> frontMatter = <String, Object?>{
      'id': episodeId,
      'type': 'episode',
      'summary': summary,
      'sources': <String>[source],
      'confidence': null,
      'status': 'active',
      'backing_mode': 'retiring',
      'occurred_at': occurredAt.toUtc().toIso8601String(),
      'salience': salience,
      'persona_key': personaKey,
      'revision': diskRevision + 1,
      'updated_at': now.toUtc().toIso8601String(),
    };

    try {
      await store.write(
        personaKey: personaKey,
        relativePath: relativePath,
        frontMatter: frontMatter,
        body: body,
        existingRevision: diskRevision,
        // **必须注入 `sources` 的解析上下文**：校验器第 5 项要求
        // `task:<id>` / `event:<id>` 能在「已知 ID 集合」里查到，
        // 否则判 `source_unresolved` 直接拒写。
        // 这些集合由本文件的调用方按「本轮真的读了哪些行」构造——
        // 不是全库 dump，也不是空集（空集等于所有指针都解析不了）。
        extra: extra,
        // 事件型 episode 的来源是「系统观测到的确定性事实」。
        actorKind: 'system',
        note: 'event_episode',
      );
      return true;
    } catch (error) {
      // **不抛**：一条写不进去不该让整轮停下。只记类型，不记正文。
      // 只记稳定码与 detail（detail 是校验器给的稳定原因串，不含用户正文）。
      final String detail = error is MemoryWriteException
          ? '${error.code.name}:${error.detail}'
          : error.runtimeType.toString();
      AppLogger.instance.w(
        '事件 episode 写入被拒 path=$relativePath reason=$detail',
        tag: LogTag.db,
      );
      return false;
    }
  }

  /// 把本轮 episode 文本里抽到的人写进人物表（D39，契约 `04` §4.6.6）。
  ///
  /// **为什么在 episode 之后**：`first_seen` 要填 episode ID。
  /// **为什么整段包 try**：人物表是独立库，它写不进去不该让 episode 回滚
  /// ——episode 已经落盘且是巩固的证据源，退回去代价更大。
  /// **为什么按「文本 + episode」而不是按行**：同一个名字在一轮里被两条
  /// episode 提到，就是两次提及（`mention_count` +2），这是契约要的语义。
  Future<int> _writePersonMentions({
    required String personaKey,
    required List<_MentionSource> mentions,
  }) async {
    final PersonTable? table = personTable;
    if (table == null || mentions.isEmpty) return 0;
    int written = 0;
    for (final _MentionSource source in mentions) {
      final List<PersonDraft> drafts = PersonMentionExtractor.extract(
        text: source.text,
        episodeId: source.episodeId,
        mentionedAt: source.at,
      );
      for (final PersonDraft draft in drafts) {
        try {
          final PersonWriteResult result = await table.upsert(personaKey, draft);
          // 歧义命中不写（`ambiguous-candidates`）：让上层决定合并哪个，
          // 猜一个就是把人合并错。
          if (result.ok) written += 1;
        } catch (error) {
          AppLogger.instance.w(
            '人物提及写入失败 type=${error.runtimeType}',
            tag: LogTag.db,
          );
        }
      }
    }
    return written;
  }

  /// 已存在的 episode 按 `sources` 建索引，供幂等判定。
  Future<_Existing> _loadExisting(String personaKey) async {
    final List<String> paths =
        await store.listArea(personaKey, MemoryArea.episodes);
    final Set<String> sources = <String>{};
    for (final String path in paths) {
      final String? raw = await store.readRaw(personaKey, path);
      if (raw == null) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      final Object? list = doc?.frontMatter['sources'];
      if (list is! List) continue;
      for (final Object? item in list) {
        if (item is String && item.isNotEmpty) sources.add(item);
      }
    }
    return _Existing(sources);
  }

  // ---------------------------------------------------------------------------
  // 正文渲染（纯确定性，不含模型输出）
  // ---------------------------------------------------------------------------

  static String _taskBody(TaskRow task) {
    final StringBuffer out = StringBuffer()
      ..writeln('# 完成了一件任务')
      ..writeln()
      ..writeln('- 标题：${task.title}');
    if (task.priority.isNotEmpty) out.writeln('- 优先级：${task.priority}');
    if (task.completedAt != null) {
      // 这段正文会进记忆详情弹窗上屏，日期走界面唯一入口（契约 08 §8.12a.5），
      // 不把 ISO 原始时间戳（含微秒与 Z）摆到用户眼前。
      out.writeln('- 完成于：${task.completedAt!.toLocal().toUiDateTime()}');
    }
    return out.toString();
  }

  static String _segmentBody(
    ActivitySegment seg,
    DateTime startAt,
    DateTime endAt,
  ) {
    return (StringBuffer()
      ..writeln('# 一段活动')
      ..writeln()
      ..writeln('- 主要活动：${seg.primaryLabel}')
      ..writeln('- 起：${startAt.toUtc().toIso8601String()}')
      ..writeln('- 止：${endAt.toUtc().toIso8601String()}')
      ..writeln('- 时长：${_durationLabel(seg.endAt - seg.startAt)}'))
        .toString();
  }

  static String _outreachBody({
    required String kind,
    required String response,
    required String surface,
  }) {
    return (StringBuffer()
          ..writeln('# 一次触达与回应')
          ..writeln()
          ..writeln('- 类型：$kind')
          ..writeln('- 展示面：$surface')
          ..writeln('- 用户回应：$response'))
        .toString();
  }

  static String _durationLabel(int ms) {
    final int minutes = (ms / 60000).round();
    if (minutes < 60) return '$minutes 分钟';
    final int hours = minutes ~/ 60;
    final int rest = minutes % 60;
    return rest == 0 ? '$hours 小时' : '$hours 小时 $rest 分钟';
  }

  static String _truncate(String raw, int limit) {
    final String trimmed = raw.trim();
    if (trimmed.length <= limit) return trimmed;
    return '${trimmed.substring(0, limit)}…';
  }
}

/// 一条待抽取人名的文本（episode 身份 + 文本 + 时刻）。
class _MentionSource {
  const _MentionSource({
    required this.text,
    required this.episodeId,
    required this.at,
  });

  final String text;
  final String episodeId;
  final DateTime at;
}

/// 一轮写入的计数。
class _Counted {
  const _Counted({required this.written, required this.skipped});
  final int written;
  final int skipped;
}

/// 已存在 episode 的来源索引（幂等判定）。
class _Existing {
  const _Existing(this.sources);
  final Set<String> sources;
  bool hasSource(String source) => sources.contains(source);
}
