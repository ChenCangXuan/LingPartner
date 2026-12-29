/// rollup 重建入口（契约 `04` §4.2.1「缓存可删可重建」）。
///
/// 缓存目录被系统清掉、迁移丢了文件、或用户手动删了 `rollups.json` 之后，
/// 日层索引要靠这份函数从 **episode 文件**重新长回来：episode 是 L3 真源，
/// rollup 只是它的索引，真源在、索引就该能重建。
///
/// ## 边界（都不是可选项）
///
/// - **不调模型**：主题句直接取 episode 的 `summary`，不重新生成。重建是恢复
///   既有索引，不是重新总结一遍；让模型参与会让同一天两次重建得到两种主题。
/// - **不写 episode 文件**：本函数只读 L3、只写 rollup，L3 的 `revision`
///   一次都不动（重建索引不该让真源看起来被改过）。
/// - **不动水位**：水位归巩固结算管，重建是读侧修复。
library;

import '../../core/logging/app_logger.dart';
import 'local_day.dart';
import 'memory_document.dart';
import 'memory_errors.dart';
import 'memory_path_jail.dart';
import 'memory_store.dart';
import 'rollup_store.dart';

/// 从 L3 episode 重建日 rollup，返回**重建的天数**。
///
/// 归日口径与写入侧 `EpisodeStore.rollupDaily` 一致：
/// `occurred_at` 按**本地日界**切天（[LocalDay.boundary]），不是 UTC 日界。
/// 一天里有多条 episode 时取 `occurred_at` 最晚的那条当这一天的代表——
/// 它与写入侧「最后刷新覆盖前一天」的语义一致，且与扫盘顺序无关，
/// 所以重建两次得到同一结果（幂等键是 `periodStart`）。
///
/// [since] 给定时只重建 `occurred_at` 不早于它的那些天（增量修复用）；
/// 不给则全量重建。
///
/// [clock] 只为与其它数据层函数保持同一注入口径而保留：重建完全由盘上
/// `occurred_at` 决定，不依赖「现在几点」，所以它不参与任何判断。
Future<int> rebuildRollups({
  required MemoryStore store,
  required RollupStore rollups,
  required String personaKey,
  DateTime? since,
  DateTime Function()? clock,
}) async {
  List<String> paths;
  try {
    paths = await store.listArea(personaKey, MemoryArea.episodes);
  } on MemoryWriteException catch (error) {
    AppLogger.instance.w(
      'rollup 重建·经历扫描失败 type=${error.code.name} persona=$personaKey',
      tag: LogTag.db,
    );
    return 0;
  }

  // 先归日再写：写盘按日推进，一天只写一次，不按 episode 条数写。
  final Map<String, _DayCandidate> byDay = <String, _DayCandidate>{};
  for (final String path in paths) {
    final String? raw = await store.readRaw(personaKey, path);
    if (raw == null || raw.isEmpty) continue;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) continue;
    final String? id = doc.id;
    if (id == null) continue;
    // 只认 active：stale / superseded 的 episode 已经不是当前事实。
    if (doc.status?.wire != 'active') continue;
    final DateTime? at = IsoTime.tryParse(doc.occurredAt);
    if (at == null) continue;
    final DateTime local = at.toLocal();
    if (since != null && local.isBefore(since)) continue;
    final ({DateTime dayStart, DateTime dayEnd}) boundary =
        LocalDay.boundary(local);
    final String key = IsoTime.local(boundary.dayStart);
    final _DayCandidate? existing = byDay[key];
    if (existing != null && !local.isAfter(existing.occurredAt)) continue;
    byDay[key] = _DayCandidate(
      dayStart: boundary.dayStart,
      dayEnd: boundary.dayEnd,
      occurredAt: local,
      doc: doc,
      episodeId: id,
    );
  }

  int rebuilt = 0;
  for (final _DayCandidate day in byDay.values) {
    try {
      await rollups.recordDay(
        personaKey,
        DayRollup(
          periodStart: IsoTime.local(day.dayStart),
          periodEnd: IsoTime.local(day.dayEnd),
          episodeId: day.episodeId,
          theme: day.doc.summary ?? '',
          salience: day.doc.salience ?? 0,
          sourceCount: day.doc.sources?.length ?? 0,
          revision: day.doc.revision ?? 0,
        ),
      );
      rebuilt++;
    } catch (error) {
      AppLogger.instance.w(
        'rollup 重建·单日写入失败 type=${error.runtimeType} persona=$personaKey',
        tag: LogTag.db,
      );
    }
  }

  AppLogger.instance.i(
    'rollup 重建完成 persona=$personaKey days=$rebuilt since=${since?.toIso8601String() ?? '-'}',
    tag: LogTag.db,
  );
  return rebuilt;
}

/// 归日中间态：一天一条，保留 `occurred_at` 最晚的那条 episode。
class _DayCandidate {
  const _DayCandidate({
    required this.dayStart,
    required this.dayEnd,
    required this.occurredAt,
    required this.doc,
    required this.episodeId,
  });

  final DateTime dayStart;
  final DateTime dayEnd;
  final DateTime occurredAt;
  final MemoryDocument doc;
  final String episodeId;
}
