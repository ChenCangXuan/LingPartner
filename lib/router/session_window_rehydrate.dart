/// 会话窗口的**回灌**（契约 `04` §4.7.9）与折叠产物在 session_history 的行键。
///
/// ## 这个文件补的是什么
///
/// 折叠产物（`kind == digest`）落库之后，进程重启要能把这段历史读回来，
/// 而且读回来的窗口必须与折叠发生时**逐条一致**：被折区间里只剩那一枚 digest，
/// 区间外的条目原样在位。
///
/// 修前有两个坑：
///
/// 1. **窗口重建逻辑写了两份**（`main.dart` 与伙伴会话页各抄一遍），
///    两份都会把 digest 当成普通条目塞回窗口，于是「折过的那段」又变回原文，
///    模型看到的是旧事重演而不是摘要。
/// 2. **digest 的行键与窗口 seq 混用**。session_history 的主键是
///    `(sessionId, seq)`，digest 的窗口语义 `seq` 等于被折区间的 `startSeq`，
///    用它当行键会 `insertOnConflictUpdate` 覆盖掉区间里**仍要保留**的原始
///    user 行——契约 §4.7.9 明写「被替换掉的原始条目保留不删」。
///
/// 所以这里定死两条：
///
/// - digest 的**行键**是 `-startSeq`（负数，与任何真实条目的 seq 都不撞），
///   payload 里仍然保留窗口语义的 `seq = startSeq`、`kind = digest`、
///   `lineage`、`shadowedTokenCount`（契约 §4.7.9 要求的载荷形状）。
/// - 窗口重建只有**这一处**实现（[rehydrateSessionWindow]），
///   两个装配点都调它，不许各抄一份。
library;

import '../core/logging/app_logger.dart';
import 'session_entry_json.dart';
import 'session_window.dart';

/// digest 条目在 session_history 里的**行键**。
///
/// **负数是刻意的**：行键就是 session_history 的 `seq` 列，与窗口语义解耦。
/// digest 的窗口 `seq` 等于被折区间的 `startSeq`，拿它当行键会覆盖区间里
/// 仍需保留的原始行（`insertOnConflictUpdate`）；负行键让 digest 与原始行
/// 并存，读侧靠 payload 的 `kind` 与 `lineage` 还原投影。
///
/// 表的 `seq` 列没有正负约束（`lib/data/db/tables.dart::SessionHistory`），
/// 备份口的快照按行 seq 列取值，负行键不会让 `hasFullCopy` 误判。
int digestHistoryRowKey(int startSeq) => -startSeq;

/// 一条窗口条目在 session_history 里的**行键**（[digestHistoryRowKey] 的逆）。
///
/// 写侧与「已落库行键」的推导必须共用这一处：digest 走负键、其余条目走自身
/// `seq`；两处各写一份推导，迟早会有一处按 `entry.seq` 当 digest 行键，
/// 那正好会覆盖区间里仍要保留的原始行。
int historyRowKeyOf(SessionEntry entry) => entry.kind == SessionEntryKind.digest
    ? digestHistoryRowKey(entry.seq)
    : entry.seq;

/// 由 session_history 的 partner 载荷重建会话窗口。
///
/// 步骤：
///
/// 1. 逐条 [decodeSessionEntry]，形状不合法（坏行）跳过；
/// 2. 收集所有 digest 的 `lineage`（被替换区间的 seq 集合）；
/// 3. 投影：区间内的**非 digest** 条目从窗口里剔除（它们在库里仍然保留，
///    这里只是不占窗口位置），digest 保留在 `seq = startSeq` 的位置；
/// 4. 按 `seq` 升序建窗。
///
/// 同 `seq` 只留一条：digest 行键为负、载荷 `seq` 与被它替换掉的原始行
/// 相同，两个载荷解码后 seq 相同，此时**保留 digest**（它是替换后的形态）。
SessionWindow rehydrateSessionWindow(List<Map<String, Object?>> payloads) {
  final List<SessionEntry> decoded = <SessionEntry>[];
  int skippedDecode = 0;
  for (final Map<String, Object?> payload in payloads) {
    final SessionEntry? entry = decodeSessionEntry(payload);
    if (entry == null) {
      skippedDecode += 1;
      continue;
    }
    decoded.add(entry);
  }

  // 同 seq 的 digest 只留一条：digest 的行键可以是负数（本工程现行写法），
  // 也可能是更早写下的正数行键，同一段历史因此可能有两行 digest 载荷。
  // 两者解码出来的 seq 相同，是**同一条 digest 的两份写法**，不是两次折叠。
  //
  // 这条去重必须在「是否被别的 digest 覆盖」判定**之前**做：否则两份写法
  // 互相把对方判成「被覆盖」，digest 会从窗口里整条消失。
  final List<SessionEntry> digests = <SessionEntry>[];
  final Set<int> digestSeqs = <int>{};
  // 被剔除的坏 digest（同一批 decoded 还要用于投影，必须按实例记住）。
  final Set<SessionEntry> badDigests = <SessionEntry>{};
  int skippedBadDigest = 0;
  for (final SessionEntry entry in decoded) {
    if (entry.kind != SessionEntryKind.digest) continue;
    // **坏行跳过**（MINOR-4）：digest 的 `seq` 是它在窗口里的位置，正常形态
    // 就是自己替换区间的起点（§4.7.4 血统指针一：落在自己的 `lineage` 里）。
    // 不满足这一条时它的血统自相矛盾，投影可能出现**两条同 seq 条目**——
    // `SessionWindow` 构造即抛 ArgumentError，整段历史回读直接失败。
    //
    // 只在**真的会撞号**时剔除（同 seq 还有一条非 digest 条目）：其余形态照旧
    // 保留——跨 digest 的血统（外层 digest 的 seq 不在自己 lineage 里）是既有
    // 合法形态，剔除它会让「外层留下、内层剔除」整段投影丢掉。
    final bool seqInLineage =
        (entry.lineage ?? const <int>[]).contains(entry.seq);
    if (!seqInLineage && _hasRawEntryAt(decoded, entry.seq)) {
      // **整条剔除，连它的 lineage 一起不算数**：坏行的血统不可信，拿它去
      // 覆盖别人等于用一条自相矛盾的记录改写历史。
      skippedBadDigest += 1;
      badDigests.add(entry);
      continue;
    }
    if (!digestSeqs.add(entry.seq)) continue;
    digests.add(entry);
  }
  if (skippedDecode > 0 || skippedBadDigest > 0) {
    // 只记计数与稳定原因，不记正文与行号（`AGENTS` §9 证据纪律）。
    AppLogger.instance.d(
      'session-window-rehydrate-skipped-bad-rows '
      'count=${skippedDecode + skippedBadDigest} '
      'decode=$skippedDecode digest-seq-not-in-lineage=$skippedBadDigest',
      tag: LogTag.router,
    );
  }

  // 被 digest 覆盖掉的 seq 集合（所有 lineage 的并集）。
  final Set<int> covered = <int>{};
  for (final SessionEntry digest in digests) {
    for (final int seq in digest.lineage ?? const <int>[]) {
      covered.add(seq);
    }
  }

  final List<SessionEntry> projected = <SessionEntry>[];
  final Set<int> seenSeq = <int>{};
  for (final SessionEntry entry in decoded) {
    if (entry.kind == SessionEntryKind.digest) {
      // 坏行整条剔除（计数已在上面记过）：它的血统不可信，既不能占位置，
      // 也不能把同 seq 的原始条目挤掉。
      if (badDigests.contains(entry)) continue;
      // digest 只有在**没被别的 digest 覆盖**时才留（跨 digest 的血统指针
      // 说明外层 digest 已经把它吃掉了）。
      final bool superseded = digests.any(
        (SessionEntry other) =>
            !identical(other, entry) &&
            (other.lineage ?? const <int>[]).contains(entry.seq),
      );
      if (superseded) continue;
    } else if (covered.contains(entry.seq)) {
      // 原始条目被 digest 替换掉了：库里那行仍然保留（契约 §4.7.9），
      // 只是不占窗口位置。
      continue;
    }
    if (!seenSeq.add(entry.seq)) continue;
    projected.add(entry);
  }
  projected.sort((SessionEntry a, SessionEntry b) => a.seq.compareTo(b.seq));
  return SessionWindow(entries: projected);
}

/// 有没有一条**非 digest** 条目占着这个 seq（坏 digest 的撞号判据）。
bool _hasRawEntryAt(List<SessionEntry> entries, int seq) {
  for (final SessionEntry entry in entries) {
    if (entry.seq == seq && entry.kind != SessionEntryKind.digest) return true;
  }
  return false;
}
