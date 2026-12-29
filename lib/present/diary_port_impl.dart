/// `DiaryPort` 的生产实现：`run_diary` 跑一轮巩固、把「今天写了什么」如实报回来
/// （契约 `05`、`02` §2.2.2B T13；M6 W3-3）。
///
/// ## 为什么落 `lib/present/`
///
/// 它要**同时**接两侧：`lib/worker/consolidation_assembly.dart::runConsolidationOnce`
/// （巩固管线）与 `lib/data/memory/memory_store.dart`（journal 读取）。
/// 而 `lib/router/tools/` 是 Router 的工具面，**不许 import `lib/worker/`**——
/// 一旦让它引巩固管线，Router 的工具调用热路径就与巩固管线绑在一起：
/// 工具清单加载会顺带把候选生成器、证据源、画像阶段全拉进依赖图，
/// 而巩固本身是重活（跑模型、写人格层文件），绝不能挂在「列工具」这条路上。
///
/// 所以接口 `DiaryPort` 留在 `lib/router/tools/diary_tools.dart`，实现落这里，
/// 由装配层注入。**下一波不要把它挪进工具层**——那等于把 Router 接到巩固管线上。
///
/// ## 它不新增任何写路径
///
/// 「日记」不是一张新表、也不是一种新文档：它就是**当天巩固实际写下的那些条目**。
/// 因此本文件不新建文档类型、不扩 `MemoryStore` journal 的 `actorKind` 闭集
/// （只用既有的 `'consolidation'` 读），也不自己拼正文。巩固之外的任何写入
/// 都会让「日记」出现第二份真源。
///
/// ## 三态不是失败
///
/// `runConsolidationOnce` 返 null 有两种正常原因：调度闸不放行（刚跑过、没新材料）
/// 与巩固装配尚未就绪（启动早期）。两者的正确回答都是「这次没有新内容」，
/// 即 `entryIds` 空、`unchanged: false` 的**成功体**——与 `read_portrait` 的三态
/// 同口径。把它变成失败会让模型每次调用都看到一个错误，然后开始编造原因。
library;

import '../business/logical_day.dart';
import '../core/logging/app_logger.dart';
import '../data/memory/local_day.dart';
import '../data/memory/memory_store.dart';
import '../router/consolidation.dart';
import '../router/tools/diary_tools.dart';
import '../router/tools/domain_ports.dart';
import '../worker/consolidation_assembly.dart';

/// `run_diary` 的生产实现。
class DiaryToolPortImpl implements DiaryPort {
  DiaryToolPortImpl({
    required this.assembly,
    required this.store,
    required this.personaKey,
    required this.clock,
  });

  /// 巩固装配的取值口。
  ///
  /// 做成闭包而不是直接持有实例：启动期 `consolidationAssembly` 是在异步装配
  /// 完成后才赋值的，端口却可能先被构造（工具清单要在首帧就能列出来）。
  /// 每次调用现取，拿到的永远是当前那份；为 null 就按「尚未就绪」处理。
  final ConsolidationAssembly? Function() assembly;

  final MemoryStore store;
  final String personaKey;
  /// 时钟（单测注入固定时刻；生产传 `DateTime.now`）。
  final DateTime Function() clock;

  @override
  Future<DomainRecord> run({
    required String date,
    required List<String> sources,
    required bool force,
  }) async {
    final ({DateTime dayStart, DateTime dayEnd}) window = _windowFor(date);
    if (!force) {
      final List<JournalEvent> today = await _consolidationEvents(window);
      if (today.isNotEmpty) {
        // 当天已经写过东西 → 不重复跑巩固（重复跑会重写同一批小节，
        // 既浪费一次模型调用，又会让 revision 无谓地往上翻）。
        return <String, Object?>{
          'diaryId': _diaryId(window.dayStart),
          'date': date,
          'entryIds': _dedupeIds(today.map((JournalEvent e) => e.objectId)),
          'sourceIds': List<String>.of(sources),
          'unchanged': true,
        };
      }
    }

    final ConsolidationAssembly? current = assembly();
    ConsolidationRunResult? result;
    List<String> entryIds = const <String>[];
    if (current != null) {
      String? skipped;
      result = await runConsolidationOnce(
        assembly: current,
        personaKey: personaKey,
        // 手动调用是用户明确要求跑一次：不按自动闸的间隔/冷却拦；画像锚定请求生活日。
        ignoreScheduleGates: true,
        portraitTargetDay: LogicalDay.calendarDateOf(window.dayStart),
        onSkipped: (String code) => skipped = code,
      );
      if (result != null) {
        entryIds = _dedupeIds(
          result.writes.map((ConsolidationWriteRecord w) => w.objectId),
        );
      }
      // skipped 只用于诊断；不进返回体（五键是契约，多一个键就多一份真源）。
      if (skipped != null) {
        AppLogger.instance.i('run_diary 本轮未产出 reason=$skipped', tag: LogTag.ui);
      }
    }

    // result == null（闸不放行 / 装配未就绪）同样走成功体：entryIds 空、
    // unchanged false——「这次没有新条目」，不是失败。
    return <String, Object?>{
      'diaryId': _diaryId(window.dayStart),
      'date': date,
      'entryIds': entryIds,
      'sourceIds': List<String>.of(sources),
      'unchanged': false,
    };
  }

  /// 请求日所在的本地生活日窗口（左闭右开），换算成 UTC 后交给 journal。
  ///
  /// 纯日期串（`YYYY-MM-DD`）按该生活日命名日期取 `[D HH:00, D+1 HH:00)`，
  /// 避免午夜 `00:00` 被误当成凌晨而回退到前一天；完整时间戳按所在生活日归属。
  ({DateTime dayStart, DateTime dayEnd}) _windowFor(String date) {
    final String trimmed = date.trim();
    final DateTime? parsed = DateTime.tryParse(trimmed);
    if (parsed == null) {
      return LocalDay.boundary(clock().toLocal());
    }
    if (!trimmed.contains('T') && !trimmed.contains(' ')) {
      return LogicalDay.boundaryForLogicalDate(
        LogicalDay.calendarDateOf(parsed),
      );
    }
    return LocalDay.boundary(parsed.toLocal());
  }

  /// 窗口内由巩固写下的 journal 行（`actorKind == 'consolidation'`）。
  ///
  /// `readJournal` 已按 [since, until) 过滤，这里再夹一次是防御：
  /// 「当日」这个判据只应该由本函数定义，不能依赖读侧的实现细节。
  Future<List<JournalEvent>> _consolidationEvents(
    ({DateTime dayStart, DateTime dayEnd}) window,
  ) async {
    final List<JournalEvent> events = await store.readJournal(
      personaKey,
      since: window.dayStart.toUtc(),
      until: window.dayEnd.toUtc(),
    );
    return <JournalEvent>[
      for (final JournalEvent event in events)
        if (event.actorKind == 'consolidation' &&
            !event.at.isBefore(window.dayStart.toUtc()) &&
            event.at.isBefore(window.dayEnd.toUtc()))
          event,
    ];
  }

  /// 去重且保序：同一条目在一轮里被改两次会产出两条 write 记录。
  List<String> _dedupeIds(Iterable<String> ids) {
    final Set<String> seen = <String>{};
    final List<String> out = <String>[];
    for (final String id in ids) {
      if (id.isEmpty) continue;
      if (seen.add(id)) out.add(id);
    }
    return out;
  }

  /// `dry_<personaKey>_<YYYYMMDD>`（本地日）。
  String _diaryId(DateTime dayStart) {
    final String y = dayStart.year.toString().padLeft(4, '0');
    final String m = dayStart.month.toString().padLeft(2, '0');
    final String d = dayStart.day.toString().padLeft(2, '0');
    return 'dry_${personaKey}_$y$m$d';
  }
}
