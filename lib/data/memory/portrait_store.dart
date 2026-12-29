import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../business/logical_day.dart';
import '../../core/events/partner_domain_event_bus.dart';
import '../../core/logging/app_logger.dart';
import 'date_range.dart';
import 'memory_document.dart';
import 'memory_path_jail.dart';
import 'memory_store.dart';
import 'memory_types.dart';
import 'portrait_legacy_migration.dart';
import 'portrait_types.dart';

/// 按统一生活日界将时刻折算为对应生活日日期零点（唯一委托 [LogicalDay]）。
///
/// 例如在默认 4 点换日口径下，`2026-11-11 02:30` 归入 `2026-11-10`。
DateTime portraitLogicalDay(DateTime now, {int? boundaryHour}) {
  final int safeHour = (boundaryHour ?? LogicalDay.currentStartHour).clamp(
    0,
    23,
  );
  return LogicalDay.logicalTodayAt(
    now,
    LogicalDaySettings(dayStartHour: safeHour),
  );
}

/// 画像快照的读写、解析与比对（契约 `05` §5.3 / §5.5）。
///
/// ## 它负责什么、不负责什么
///
/// - 负责：**唯一**的落盘形态（八格正文 + 十一个 front-matter 键）、同日重写
///   `revision+1`、跨日永不覆盖、三态 `resolve`、逐格 `diff`，以及 §5.4.4 的反振荡
///   三门（都在写入这一层判，因为它们是**写入前**的门）。
/// - 不负责：生成。生成只吃 L3 证据（§5.4.1），见 `lib/worker/portrait_generator.dart`。
///
/// ## 为什么写走 MemoryStore 而不是自己拼文件
///
/// 原子写（temp + fsync + rename）、写锁（同 persona 串行）、写前校验、落盘后
/// 回读 sha256、journal 记账，这五件事 `MemoryStore.write` 已经全部实现，而且
/// M2/M3 的判据都压在它身上。画像另起一条写路径就等于让「写入的保证」出现两个
/// 版本——那正是 D41 那类债的成因。
class PortraitStore {
  PortraitStore({
    required this.personaKey,
    required this.store,
    PortraitAuditSink? audit,
    this.oscillation = const PortraitOscillationConfig(),
    DateTime Function()? clock,
  }) : _audit = audit,
       _clock = clock ?? DateTime.now;

  /// 单人格部署下的唯一 persona（单例注入，不做全局单例）。
  final String personaKey;
  final MemoryStore store;
  final PortraitOscillationConfig oscillation;
  final PortraitAuditSink? _audit;
  final DateTime Function() _clock;

  /// 写入某一天的快照（`05` §5.3.3）。
  ///
  /// 同日重写 `revision` 由 `MemoryStore` 的 `existingRevision` 基线保证 +1（冲突即抛
  /// `baseline_stale`）；跨日靠路径隔离——B 日写不到 A 日的文件上。若快照自带的
  /// `dateKey` 与入参日期不一致，直接拒绝（防「写 A 日却塞 B 日正文」的串写）。
  ///
  /// [bypassOscillationGates] 缺省 `false`；仅限系统升级一次性净化迁移在摘除
  /// 已确认的污染陈述时置 `true`，以免 30% 改幅门挡住脏陈述摘除。
  Future<void> write(
    DateTime date,
    PortraitSnapshot snapshot, {
    bool bypassOscillationGates = false,
  }) async {
    final String dateKey = portraitDateKey(date);
    if (snapshot.dateKey != dateKey) {
      throw PortraitStoreException(
        'portrait_date_mismatch',
        detail: 'snapshot=${snapshot.dateKey} argument=$dateKey',
      );
    }
    // 硬校验先于归一（`05` §5.10）：超限不是「渲染期悄悄截掉几条」，而是
    // **拒写**。超限的形态不止字符数一种——条目数超上限、正文空、缺
    // evidenceRefs 同样是超限；只判字符会留下「六条照样静默截成五条」的窟窿。
    // 调用方（`lib/worker/portrait_stage.dart`）已按 `PortraitStoreException`
    // 的 code 分流拒因，这里抛出即可被如实记成拒写而不是落一份残缺画像。
    final PortraitValidationResult check = PortraitBody.validateGrid(
      snapshot.grid,
    );
    if (check.issues.isNotEmpty) {
      throw PortraitStoreException(
        'portrait_grid_overflow',
        detail: check.issues
            .map((PortraitValidationIssue i) => i.reason)
            .join(' / '),
      );
    }

    // 候选再归一到「落盘口径」（`05` §5.10 的预算截断在渲染层），
    // 之后判幂等、判反振荡、比较 diff 都比同一份内容。走到这里说明校验已
    // 通过，clamp 不该再实际截断任何一条。
    final PortraitGrid candidate = PortraitBody.clamp(snapshot.grid);
    final PortraitSnapshot? existing = await read(date);
    final int existingRevision = existing?.revision ?? 0;
    final String incomingHash = snapshot.evidenceSetHash.isEmpty
        ? PortraitEvidenceSetHash.of(snapshot.evidenceRefs)
        : snapshot.evidenceSetHash;

    // 幂等（§5.8.3）：同一证据集 + 同一正文 + 同一状态 = 不产生新 revision。
    //
    // **`carried` / `carriedFrom` 也是判据的一部分**（G6-1）。结转快照按定义
    // 就是把上一份逐字复制过来：证据集、正文、状态三项必然与盘上那份相同，
    // 唯一的差别正是 `carried: true` 与 `carriedFrom`。不判这两个字段的话，
    // 「今天该结转」的那次写入会被这里当成「同一份又写了一遍」吃掉，
    // 表现为空证据日跑完仍然没有当天文件。
    if (existing != null &&
        existing.status == snapshot.status &&
        existing.carried == snapshot.carried &&
        existing.carriedFrom == snapshot.carriedFrom &&
        existing.evidenceSetHash == incomingHash &&
        _sameGrid(existing.grid, candidate)) {
      _record(dateKey, '', 'idempotent', 'skipped', 0, existing.revision);
      return;
    }

    final bool isEmptyDraft =
        snapshot.isDraft &&
        kPortraitCellOrder.every(
          (String cell) =>
              (candidate[cell] ?? const <PortraitStatement>[]).isEmpty,
        );

    // 反振荡三门**跨日也要过**（§5.4.4 的 7 天冷却、每周两次都以跨日变化为
    // 对象）。历史里一份都没有时是首版，三门在 _applyOscillationGates 里自动豁免；
    // 八格全空 draft 占位不含正文与证据引用，不进细胞反振荡门。
    final PortraitGrid grid = (isEmptyDraft || bypassOscillationGates)
        ? candidate
        : await _applyOscillationGates(
            dateKey: dateKey,
            candidate: candidate,
            existing: existing,
          );

    // 三门把改动逐格拒完之后，网格可能与盘上这份逐字相同（同日反复重写最
    // 容易走到这里）。此时没有任何一格真的变了，不该再涨 revision ——
    // §5.4.4「不追加 revision」；否则同一天靠多次被拒的写入也能堆出无穷
    // revision 号，门三等于只拦内容不拦版本。
    // 跨日不适用：那天还没有文件，被拒后的格子仍要以当天快照落盘（revision 1）。
    //
    // 与上面那道门同理，`carried` / `carriedFrom` 也得比：盘上这份若是空证据日
    // 的结转（正文逐字来自前一份），只比正文与状态同样认不出它该换成自己的结转。
    if (existing != null &&
        existing.status == snapshot.status &&
        existing.carried == snapshot.carried &&
        existing.carriedFrom == snapshot.carriedFrom &&
        _sameGrid(existing.grid, grid)) {
      _record(dateKey, '', 'gates', 'unchanged', 0, existingRevision);
      return;
    }

    final int revision = existingRevision + 1;
    // 反振荡门保留旧格内容时，将最终网格中所有陈述引用的 evidenceRefs 合并去重，
    // 确保 front-matter 的 evidence_refs 完整覆盖正文行尾引用标记（§5.4.3）。
    final List<PortraitEvidenceRef> mergedRefs = _mergeEvidenceRefs(
      snapshot.evidenceRefs,
      grid,
    );
    final String finalHash = mergedRefs.isEmpty
        ? incomingHash
        : (snapshot.evidenceSetHash.isNotEmpty &&
                  mergedRefs.length == snapshot.evidenceRefs.length
              ? incomingHash
              : PortraitEvidenceSetHash.of(mergedRefs));
    final PortraitSnapshot finalSnapshot = PortraitSnapshot(
      personaKey: personaKey,
      dateKey: dateKey,
      periodStart: snapshot.periodStart,
      periodEnd: snapshot.periodEnd,
      revision: revision,
      status: snapshot.status,
      updatedAt: snapshot.updatedAt.isEmpty
          ? _clock().toUtc().toIso8601String()
          : snapshot.updatedAt,
      grid: grid,
      evidenceRefs: mergedRefs,
      carried: snapshot.carried,
      carriedFrom: snapshot.carriedFrom,
      summary: snapshot.summary,
      evidenceSetHash: finalHash,
    );

    final Map<String, Object?> frontMatter = <String, Object?>{
      ...finalSnapshot.toFrontMatter(revision: revision),
      'source_persona_key': personaKey,
    };
    final MemoryValidationContextExtra extra = MemoryValidationContextExtra(
      knownObjectIds: finalSnapshot.evidenceRefs
          .map((PortraitEvidenceRef ref) => ref.id)
          .toSet(),
    );

    if (store.hasSharedUserRoot) {
      await store.writeSharedPortrait(
        sourcePersonaKey: personaKey,
        relativePath: portraitRelativePath(dateKey),
        frontMatter: frontMatter,
        body: finalSnapshot.body,
        existingRevision: existingRevision,
        extra: extra,
      );
      PartnerDomainEventBus.shared.emit(
        PortraitUpdatedEvent(
          personaKey: personaKey,
          dateKey: dateKey,
          revision: revision,
          occurredAt: _clock(),
        ),
      );
      return;
    }

    await store.write(
      personaKey: personaKey,
      relativePath: portraitRelativePath(dateKey),
      frontMatter: frontMatter,
      body: finalSnapshot.body,
      existingRevision: existingRevision,
      // 画像的 sources 是裸对象 ID，必须在已知集合里可解析（§4.2.2）。
      extra: extra,
      actorKind: 'consolidation',
      note: 'L4 画像快照（契约 05 §5.3）',
    );
    PartnerDomainEventBus.shared.emit(
      PortraitUpdatedEvent(
        personaKey: personaKey,
        dateKey: dateKey,
        revision: revision,
        occurredAt: _clock(),
      ),
    );
  }

  /// 读某一天的快照；文件不存在返回 null（**不回落邻日**，§5.5.1）。
  Future<PortraitSnapshot?> read(DateTime date) async {
    final String dateKey = portraitDateKey(date);
    final String relative = portraitRelativePath(dateKey);
    String? raw;
    if (store.hasSharedUserRoot) {
      raw = await store.readSharedPortraitRaw(relative);
    }
    if (raw == null && store.jail.allowedPersonaKeys.contains(personaKey)) {
      raw = await store.readRaw(personaKey, relative);
    }
    if (raw == null) return null;
    return snapshotFromRaw(raw, relative: relative);
  }

  /// 升级启动期无损迁移：把旧版 `personas/<key>/portrait/*.md` 迁入 `user/portrait/*.md`（同日取高版本，不覆盖更新快照）。
  static Future<void> migrateLegacyPortraits({
    required String personasRoot,
    required String sharedUserRoot,
    required Iterable<String> personaKeys,
    Future<void> Function()? beforePublish,
  }) => migrateLegacyPortraitTree(
    personasRoot: personasRoot,
    sharedUserRoot: sharedUserRoot,
    personaKeys: personaKeys,
    beforePublish: beforePublish,
  );

  /// 读取对话注入用的最新有效画像（优先 [asOfDate]，未生成时沿用截止该日最近一份 `active` 非空画像，§5.4 第 2 条）。
  Future<({PortraitSnapshot snapshot, bool exactDate})?> resolveLatestActive(
    DateTime asOfDate, {
    bool alignLogicalDay = false,
    int? logicalDayBoundaryHour,
  }) async {
    final DateTime effectiveDate = alignLogicalDay
        ? portraitLogicalDay(asOfDate, boundaryHour: logicalDayBoundaryHour)
        : asOfDate;
    final String asOfKey = portraitDateKey(effectiveDate);
    final PortraitSnapshot? exact = await read(effectiveDate);
    if (exact != null &&
        exact.status == MemoryStatus.active.wire &&
        !exact.isEmptyGrid) {
      return (snapshot: exact, exactDate: true);
    }
    final List<DateTime> known = await list(_allTime);
    for (int i = known.length - 1; i >= 0; i--) {
      final DateTime candidateDate = known[i];
      final String candidateKey = portraitDateKey(candidateDate);
      if (candidateKey.compareTo(asOfKey) > 0) continue;
      final PortraitSnapshot? snap = await read(candidateDate);
      if (snap == null) continue;
      if (snap.status != MemoryStatus.active.wire || snap.isEmptyGrid) {
        continue;
      }
      return (snapshot: snap, exactDate: candidateKey == asOfKey);
    }
    return null;
  }

  /// 三态解析（§5.5.1）：精确命中 / 早于首份 / 缺口。
  Future<ResolvedPortrait> resolve(DateTime date) async {
    final String dateKey = portraitDateKey(date);
    final PortraitSnapshot? exact = await read(date);
    if (exact != null) {
      // stale 快照不能按「命中」返回（MINOR-1）：它的来源被撤回了，正文已不可信，
      // 只是还留在盘上等下一轮重算。把它当 covered=true 返回，等于让调用方
      // 拿一份作废画像当今天的画像用——静默降级比报错更难发现。
      if (exact.status == MemoryStatus.stale.wire) {
        _record(dateKey, '', 'resolve_stale', 'degraded', 0, exact.revision);
        return ResolvedPortrait(
          covered: false,
          message: '该日画像已过期（来源被撤回），正在重算',
          snapshot: exact,
        );
      }
      return ResolvedPortrait(
        covered: true,
        message: '命中当日画像（revision ${exact.revision}）',
        snapshot: exact,
      );
    }
    final List<DateTime> known = await list(_allTime);
    if (known.isEmpty || dateKey.compareTo(portraitDateKey(known.first)) < 0) {
      return const ResolvedPortrait(covered: false, message: '尚无画像记录');
    }
    // 落在首份之后却没命中：真缺口或「今天还没跑」，两者对外都是「正在补」。
    // 记账一次，让补跑动作有据可查，而不是只输出一句文案。
    _record(dateKey, '', 'resolve_gap', 'catch_up_requested', 0, 0);
    return const ResolvedPortrait(covered: false, message: '该日缺失，正在补');
  }

  /// 列出区间内已有快照的日期（`DateRange` 左闭右开）。
  Future<List<DateTime>> list(DateRange range) async {
    final Set<String> names = <String>{
      if (store.hasSharedUserRoot) ...await store.listSharedPortraits(),
      if (store.jail.allowedPersonaKeys.contains(personaKey))
        ...await store.listArea(personaKey, MemoryArea.portrait),
    };
    final List<DateTime> out = <DateTime>[];
    for (final String relative in names) {
      final String name = relative.split('/').last;
      if (!name.endsWith('.md')) continue;
      final DateTime? at = tryParsePortraitDateKey(
        name.substring(0, name.length - 3),
      );
      if (at == null) continue;
      if (!range.contains(at)) continue;
      out.add(at);
    }
    out.sort();
    return out;
  }

  /// 逐格 diff（§5.5.3）：changed / same / only_in_a / only_in_b，带日期与 revision。
  Future<PortraitDiff> diff(DateTime a, DateTime b) async {
    final PortraitSnapshot? left = await read(a);
    final PortraitSnapshot? right = await read(b);
    final List<PortraitCellDiff> cells = <PortraitCellDiff>[];
    for (final String cell in kPortraitCellOrder) {
      final List<PortraitStatement> inA =
          left?.grid[cell] ?? const <PortraitStatement>[];
      final List<PortraitStatement> inB =
          right?.grid[cell] ?? const <PortraitStatement>[];
      final String textA = cellText(inA);
      final String textB = cellText(inB);
      cells.add(
        PortraitCellDiff(
          cell: cell,
          changed: textA != textB,
          same: textA == textB,
          onlyInA: inA.isNotEmpty && inB.isEmpty,
          onlyInB: inA.isEmpty && inB.isNotEmpty,
        ),
      );
    }
    return PortraitDiff(
      dateA: portraitDateKey(a),
      dateB: portraitDateKey(b),
      revisionA: left?.revision,
      revisionB: right?.revision,
      cells: cells,
    );
  }

  /// 从原始 MD 文本还原快照——**读路径唯一实现**，判据脚本也走这一条，
  /// 避免「测试怎么读」与「产品怎么读」是两套解析。
  PortraitSnapshot? snapshotFromRaw(String raw, {required String relative}) {
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) return null;
    final Map<String, Object?> fm = doc.frontMatter;
    final String name = relative.split('/').last;
    final String dateKey = name.endsWith('.md')
        ? name.substring(0, name.length - 3)
        : name;
    final List<PortraitEvidenceRef> refs = <PortraitEvidenceRef>[];
    final Object? rawRefs = fm['evidence_refs'];
    if (rawRefs is List) {
      for (final Object? item in rawRefs) {
        final PortraitEvidenceRef? ref = PortraitEvidenceRef.tryParse(item);
        if (ref != null) refs.add(ref);
      }
    }
    final Object? revision = fm['revision'];
    return PortraitSnapshot(
      personaKey: '${fm['persona_key'] ?? personaKey}',
      dateKey: dateKey,
      periodStart: '${fm['period_start'] ?? dateKey}',
      periodEnd: '${fm['period_end'] ?? dateKey}',
      revision: revision is int ? revision : 0,
      status: '${fm['status'] ?? 'draft'}',
      updatedAt: '${fm['updated_at'] ?? ''}',
      grid: PortraitBody.parse(doc.body),
      evidenceRefs: refs,
      carried: fm['carried'] == true,
      carriedFrom: fm['carried_from'] is String
          ? fm['carried_from']! as String
          : null,
      summary: '${fm['summary'] ?? ''}',
      evidenceSetHash: '${fm['evidence_set_hash'] ?? ''}',
    );
  }

  static final DateRange _allTime = DateRange(DateTime(2000), DateTime(2100));

  /// 反振荡三门（§5.4.4）。返回过滤后的网格：被拒的格**保留上一版内容**。
  Future<PortraitGrid> _applyOscillationGates({
    required String dateKey,
    required PortraitGrid candidate,
    required PortraitSnapshot? existing,
  }) async {
    final PortraitGrid grid = <String, List<PortraitStatement>>{
      for (final String cell in kPortraitCellOrder)
        cell: List<PortraitStatement>.of(
          candidate[cell] ?? const <PortraitStatement>[],
        ),
    };
    final List<PortraitSnapshot> history = await _history(dateKey);
    // 比较基准 = 「上一版该格」（`05` §5.4.4 原文），不是「昨天那一版」：
    // 同日已有 revision N 时上一版就是它，拿昨日当锚会让 rev2 相对 rev1 的
    // 变动被漏掉一门（30% + 30% 叠加），门一等于被绕过一半。
    // 只有当日还没写过时，才退回时间上最近的一份历史快照。
    final PortraitSnapshot? previous =
        existing ?? (history.isEmpty ? null : history.last);
    if (previous == null) return grid;

    for (final String cell in kPortraitCellOrder) {
      final String nextText = cellText(grid[cell]!);
      final String prevText = cellText(
        previous.grid[cell] ?? const <PortraitStatement>[],
      );
      if (nextText == prevText) continue;
      // **该格首次有内容**不设门（§5.4.4「首版豁免」）：否则空格永远填不上，
      // 而「从空到有」按 100% 计必然被门一拒死。
      if (prevText.isEmpty) continue;

      // 门一：单格变更幅度 ≤ 30%（上一格为空或 <10 字按 100%，首版 exempt）。
      final double ratio = changeRatio(prevText, nextText);
      if (ratio > oscillation.maxCellChangeRatio) {
        _reject(dateKey, cell, 'ratio', ratio);
        grid[cell] = List<PortraitStatement>.of(
          previous.grid[cell] ?? const <PortraitStatement>[],
        );
        continue;
      }
      // 门二：同一格两次变化之间至少 cooldownDays 天。
      //
      // 这里按「天」计，且**只看跨日历史**：同日重写是 §5.3.3 明文允许的
      // revision+1 路径，若把同日 existing 当作「0 天前刚变过」，冷却期会直接
      // 禁掉同日重写。同日的频率由门三兜（见 _changesWithin 的 sameDay 口径）。
      final int? ago = _daysSinceLastChange(history, cell, dateKey);
      if (ago != null && ago < oscillation.cooldownDays) {
        _reject(dateKey, cell, 'cooldown', ratio);
        grid[cell] = List<PortraitStatement>.of(
          previous.grid[cell] ?? const <PortraitStatement>[],
        );
        continue;
      }
      // 门三：同一格每周最多 maxNewRevisionsPerCellPerWeek 次新版本。
      final int within = _changesWithin(
        history,
        cell,
        dateKey,
        7,
        sameDay: existing,
      );
      if (within >= oscillation.maxNewRevisionsPerCellPerWeek) {
        _reject(dateKey, cell, 'weekly_limit', ratio);
        grid[cell] = List<PortraitStatement>.of(
          previous.grid[cell] ?? const <PortraitStatement>[],
        );
      }
    }
    return grid;
  }

  /// 早于当天的历史快照（冷却窗口内），按日期升序。
  Future<List<PortraitSnapshot>> _history(String dateKey) async {
    final DateTime? anchor = tryParsePortraitDateKey(dateKey);
    if (anchor == null) return const <PortraitSnapshot>[];
    final DateTime from = anchor.subtract(
      Duration(days: oscillation.cooldownDays + 1),
    );
    final List<DateTime> days = await list(DateRange(from, anchor));
    final List<PortraitSnapshot> out = <PortraitSnapshot>[];
    for (final DateTime day in days) {
      final PortraitSnapshot? snapshot = await read(day);
      if (snapshot != null) out.add(snapshot);
    }
    return out;
  }

  int? _daysSinceLastChange(
    List<PortraitSnapshot> history,
    String cell,
    String dateKey,
  ) {
    final DateTime? anchor = tryParsePortraitDateKey(dateKey);
    if (anchor == null) return null;
    for (int i = history.length - 1; i >= 0; i--) {
      final PortraitSnapshot current = history[i];
      final String currentText = cellText(
        current.grid[cell] ?? const <PortraitStatement>[],
      );
      final String olderText = cellText(
        i == 0
            ? const <PortraitStatement>[]
            : history[i - 1].grid[cell] ?? const <PortraitStatement>[],
      );
      if (currentText == olderText) continue;
      final DateTime? at = tryParsePortraitDateKey(current.dateKey);
      if (at == null) continue;
      return anchor.difference(at).inDays;
    }
    return null;
  }

  /// 窗口内该格已经产生的变化次数（= 已消耗的新 revision 名额）。
  ///
  /// ## 为什么必须把「同日 existing」算进来（MINOR-2）
  ///
  /// 只用 [history] 计数时，同一天连续重写是**完全隐形**的：history 不含当天，
  /// 所以 day2 写第二、第三、第四次时每周窗口里始终只看到「1 次」，门三永远
  /// 不触发。把门一（30%）配合起来看，同一天反复做 ≤30% 的小改动就能在一周内
  /// 产出任意多个 revision —— 这正是门三要拦的形态。
  ///
  /// 计数口径：当天已落盘的那一份本身已经消耗 `revision` 个名额（revision 1
  /// 是当天首建），但只有它在**该格**上真的动过才算 —— 因此拆成两段：
  /// 1. 当天这份的该格与昨天不同 → 消耗 1 个（当天首建/首改）；
  /// 2. 同日重写（revision > 1）每多一版再加 1 个。
  ///
  /// 这样「同一格一周最多 2 个新 revision」在跨日与同日两种路径上是同一个
  /// 上限：第 3 次改动无论发生在第 3 天还是同一天，都会撞门三。
  int _changesWithin(
    List<PortraitSnapshot> history,
    String cell,
    String dateKey,
    int days, {
    PortraitSnapshot? sameDay,
  }) {
    final DateTime? anchor = tryParsePortraitDateKey(dateKey);
    if (anchor == null) return 0;
    int count = 0;
    for (int i = 0; i < history.length; i++) {
      final PortraitSnapshot current = history[i];
      final String currentText = cellText(
        current.grid[cell] ?? const <PortraitStatement>[],
      );
      final String olderText = cellText(
        i == 0
            ? const <PortraitStatement>[]
            : history[i - 1].grid[cell] ?? const <PortraitStatement>[],
      );
      if (currentText == olderText) continue;
      final DateTime? at = tryParsePortraitDateKey(current.dateKey);
      if (at == null) continue;
      if (anchor.difference(at).inDays <= days) count++;
    }
    if (sameDay != null) {
      final String todayText = cellText(
        sameDay.grid[cell] ?? const <PortraitStatement>[],
      );
      final String yesterdayText = cellText(
        history.isEmpty
            ? const <PortraitStatement>[]
            : history.last.grid[cell] ?? const <PortraitStatement>[],
      );
      if (todayText != yesterdayText) {
        count++;
        // revision 1 = 当天首建；之后每多一版都是当天新增的一个 revision。
        // 只在「这一天确实动过这一格」时计入，避免把别的格的重写算到本格头上。
        if (sameDay.revision > 1) count += sameDay.revision - 1;
      }
    }
    return count;
  }

  void _reject(String dateKey, String cell, String gate, double ratio) =>
      _record(dateKey, cell, gate, 'rejected', ratio, 0);

  void _record(
    String dateKey,
    String cell,
    String gate,
    String action,
    double ratio,
    int revision,
  ) {
    _audit?.record(
      PortraitAuditRecord(
        at: _clock(),
        dateKey: dateKey,
        cell: cell,
        gate: gate,
        action: action,
        ratio: ratio,
        revision: revision,
      ),
    );
  }

  /// 一格正文（判 diff、判幂等、判反振荡都用它，保证同一个比较口径）。
  static String cellText(List<PortraitStatement> statements) =>
      statements.map((PortraitStatement s) => s.render()).join('\n');

  static List<PortraitEvidenceRef> _mergeEvidenceRefs(
    List<PortraitEvidenceRef> declared,
    PortraitGrid grid,
  ) {
    final List<PortraitEvidenceRef> out = <PortraitEvidenceRef>[];
    final Set<String> seen = <String>{};
    void addRef(PortraitEvidenceRef ref) {
      if (seen.add(ref.toString())) out.add(ref);
    }

    for (final PortraitEvidenceRef ref in declared) {
      addRef(ref);
    }
    for (final String cell in kPortraitCellOrder) {
      for (final PortraitStatement stmt
          in grid[cell] ?? const <PortraitStatement>[]) {
        for (final PortraitEvidenceRef ref in stmt.evidenceRefs) {
          addRef(ref);
        }
      }
    }
    return out;
  }

  static bool _sameGrid(PortraitGrid a, PortraitGrid b) {
    for (final String cell in kPortraitCellOrder) {
      if (cellText(a[cell] ?? const <PortraitStatement>[]) !=
          cellText(b[cell] ?? const <PortraitStatement>[])) {
        return false;
      }
    }
    return true;
  }

  /// 变更幅度：Unicode code point 级编辑比例 = 增删字符数 ÷ 旧长度。
  ///
  /// 契约只要求「30% 字符变化」，没规定算法；这里用最长公共子序列的增删量，
  /// 好处是可解释、可单测：「逐字改写一半」≈ 50%。
  static double changeRatio(String previous, String next) {
    if (previous.isEmpty || previous.runes.length < 10) return 1;
    final List<int> a = previous.runes.toList(growable: false);
    final List<int> b = next.runes.toList(growable: false);
    final List<int> lcs = List<int>.filled(b.length + 1, 0);
    for (int i = 1; i <= a.length; i++) {
      int diagonal = 0;
      for (int j = 1; j <= b.length; j++) {
        final int saved = lcs[j];
        lcs[j] = a[i - 1] == b[j - 1]
            ? diagonal + 1
            : (lcs[j] > lcs[j - 1] ? lcs[j] : lcs[j - 1]);
        diagonal = saved;
      }
    }
    final int common = lcs[b.length];
    final int changed = (a.length - common) + (b.length - common);
    return changed / a.length;
  }
}

/// 反振荡参数（`05` §5.9：可标定，不写死在判据里）。
class PortraitOscillationConfig {
  const PortraitOscillationConfig({
    this.maxCellChangeRatio = 0.30,
    this.cooldownDays = 7,
    this.maxNewRevisionsPerCellPerWeek = 2,
    this.consecutiveDaysForMood = 3,
  });

  final double maxCellChangeRatio;
  final int cooldownDays;
  final int maxNewRevisionsPerCellPerWeek;

  /// mood / worries 需要连续 N 天（§5.4.5，N=3 可配置）。
  final int consecutiveDaysForMood;
}

/// 画像审计一条（§5.4.4：拒绝必须落审计，不能只打日志）。
class PortraitAuditRecord {
  const PortraitAuditRecord({
    required this.at,
    required this.dateKey,
    required this.cell,
    required this.gate,
    required this.action,
    required this.ratio,
    required this.revision,
  });

  final DateTime at;
  final String dateKey;
  final String cell;
  final String gate;
  final String action;
  final double ratio;
  final int revision;

  Map<String, Object?> toJson() => <String, Object?>{
    'at': at.toUtc().toIso8601String(),
    'date': dateKey,
    'cell': cell,
    'gate': gate,
    'action': action,
    'ratio': double.parse(ratio.toStringAsFixed(4)),
    'revision': revision,
  };
}

/// 审计出口（内存实现用于测试与「本轮结束统一落日志」）。
abstract class PortraitAuditSink {
  void record(PortraitAuditRecord record);
}

/// 内存审计。
class InMemoryPortraitAuditSink implements PortraitAuditSink {
  final List<PortraitAuditRecord> records = <PortraitAuditRecord>[];

  @override
  void record(PortraitAuditRecord record) => records.add(record);
}

/// JSONL 落盘审计（串行队列，不阻塞同步 `record` 调用）。
class FilePortraitAuditSink implements PortraitAuditSink {
  FilePortraitAuditSink({required this.file});

  final File file;
  Future<void> _tail = Future<void>.value();

  @override
  void record(PortraitAuditRecord record) {
    final String line = '${jsonEncode(record.toJson())}\n';
    _tail = _tail.then((_) async {
      try {
        await file.parent.create(recursive: true);
        await file.writeAsString(line, mode: FileMode.append, flush: true);
      } on Object catch (error) {
        AppLogger.instance.w(
          '画像审计落盘失败 type=${error.runtimeType}',
          tag: LogTag.db,
        );
      }
    });
  }

  /// 等待在飞审计行写盘完成（供单测与结束钩子使用）。
  Future<void> flush() => _tail;
}

/// 画像读写异常。
class PortraitStoreException implements Exception {
  const PortraitStoreException(this.code, {this.detail = ''});

  final String code;
  final String detail;

  @override
  String toString() {
    final String suffix = detail.isEmpty ? '' : ': $detail';
    return 'PortraitStoreException($code$suffix)';
  }
}
