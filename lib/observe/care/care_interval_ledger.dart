/// 活动证据区间台账：按并集重算「当前连续偏离段」。
///
/// 台账只保存识别器给出的区间事实（左闭右开），判定时按并集重算，
/// 因此乱序到达、交叠上报、重复证据都不会改变最终结论：
/// - 相关活动与不确定/交错活动是遮蔽层：覆盖到的地方不算偏离；
/// - 缺口（无证据）与遮蔽层都断开连续段；
/// - 相邻偏离区间间隔不超过两倍采样周期时可连接，但只累计实际覆盖时长；
/// - 连续段尾部距结算时刻超过容差即视为「当前没有在偏离」。
library;

import 'care_models.dart';

/// 台账中的一条证据。
class CareEvidenceEntry {
  const CareEvidenceEntry({
    required this.evidenceId,
    required this.startMs,
    required this.endMs,
    required this.relation,
    this.topicKey,
    this.activityLabel,
    this.summary,
  });

  final String evidenceId;
  final int startMs;
  final int endMs;
  final CareRelation relation;
  final String? topicKey;
  final String? activityLabel;
  final String? summary;
}

/// 当前连续偏离段的统计结果。
class CareStreak {
  const CareStreak({
    required this.startMs,
    required this.endMs,
    required this.coveredMs,
    required this.intervals,
    this.topicKey,
    this.activityLabel,
    this.summary,
  });

  final int startMs;
  final int endMs;
  final int coveredMs;
  final List<CareInterval> intervals;
  final String? topicKey;
  final String? activityLabel;
  final String? summary;
}

class _Piece {
  const _Piece(this.startMs, this.endMs, this.category, this.entry);

  final int startMs;
  final int endMs;

  /// `null` 表示缺口；`related` / `unknown` 表示断点；`unrelated` 可累计。
  final CareRelation? category;
  final CareEvidenceEntry? entry;

  int get lengthMs => endMs - startMs;
}

/// 单个计划实例的区间台账（进程内；重启后从新证据重新累积）。
class CareIntervalLedger {
  final List<CareEvidenceEntry> _entries = <CareEvidenceEntry>[];
  final Set<String> _seen = <String>{};

  bool get isEmpty => _entries.isEmpty;
  int get length => _entries.length;

  /// 记录一条证据；同一 `evidenceId` 只记一次。
  bool add(CareEvidenceEntry entry) {
    if (entry.endMs <= entry.startMs) return false;
    if (!_seen.add(entry.evidenceId)) return false;
    _entries.add(entry);
    return true;
  }

  /// 清空台账（暂停、休息、纠正、改期或用户明确回到任务后重新计时）。
  void clear() {
    _entries.clear();
    _seen.clear();
  }

  /// 重算截至 [asOfMs] 的尾部连续偏离段；没有活跃偏离时返回 null。
  ///
  /// 只统计 [windowStartMs, min(windowEndMs, asOfMs)) 内的覆盖。
  CareStreak? trailingStreak({
    required int asOfMs,
    required int windowStartMs,
    required int windowEndMs,
    required int maxGapMs,
  }) {
    final int limitMs = asOfMs < windowEndMs ? asOfMs : windowEndMs;
    if (limitMs <= windowStartMs || _entries.isEmpty) return null;

    final List<({int startMs, int endMs, CareEvidenceEntry entry})> clipped =
        <({int startMs, int endMs, CareEvidenceEntry entry})>[];
    final Set<int> points = <int>{windowStartMs, limitMs};
    for (final CareEvidenceEntry entry in _entries) {
      final int start = entry.startMs < windowStartMs
          ? windowStartMs
          : entry.startMs;
      final int end = entry.endMs > limitMs ? limitMs : entry.endMs;
      if (end <= start) continue;
      clipped.add((startMs: start, endMs: end, entry: entry));
      points.add(start);
      points.add(end);
    }
    if (clipped.isEmpty) return null;

    final List<int> sorted = points.toList()..sort();
    final List<_Piece> pieces = <_Piece>[];
    for (int i = 0; i + 1 < sorted.length; i++) {
      final int a = sorted[i];
      final int b = sorted[i + 1];
      if (b <= a) continue;
      bool hasRelated = false;
      bool hasUncertain = false;
      CareEvidenceEntry? unrelated;
      for (final ({int startMs, int endMs, CareEvidenceEntry entry}) c
          in clipped) {
        if (c.startMs <= a && c.endMs >= b) {
          switch (c.entry.relation) {
            case CareRelation.related:
              hasRelated = true;
            case CareRelation.unknown:
            case CareRelation.mixed:
              hasUncertain = true;
            case CareRelation.unrelated:
              unrelated ??= c.entry;
          }
        }
      }
      if (hasRelated) {
        pieces.add(_Piece(a, b, CareRelation.related, null));
      } else if (hasUncertain) {
        pieces.add(_Piece(a, b, CareRelation.unknown, null));
      } else if (unrelated != null) {
        pieces.add(_Piece(a, b, CareRelation.unrelated, unrelated));
      } else {
        pieces.add(_Piece(a, b, null, null));
      }
    }
    if (pieces.isEmpty) return null;

    int gapMs = 0;
    int? runStartMs;
    int? runEndMs;
    int coveredMs = 0;
    bool trailingGapExceeded = false;
    final List<CareInterval> intervals = <CareInterval>[];
    CareEvidenceEntry? representative;

    for (int i = pieces.length - 1; i >= 0; i--) {
      final _Piece piece = pieces[i];
      if (piece.category == CareRelation.unrelated) {
        if (runEndMs == null) {
          runEndMs = piece.endMs;
          representative = piece.entry;
        }
        if (gapMs > maxGapMs) break;
        coveredMs += piece.lengthMs;
        runStartMs = piece.startMs;
        intervals.add(CareInterval(piece.startMs, piece.endMs));
        gapMs = 0;
        continue;
      }
      if (piece.category == null) {
        gapMs += piece.lengthMs;
        if (gapMs > maxGapMs) {
          if (runEndMs == null) trailingGapExceeded = true;
          break;
        }
        continue;
      }
      break;
    }

    if (runEndMs == null || runStartMs == null || trailingGapExceeded) {
      return null;
    }
    intervals.sort(
      (CareInterval a, CareInterval b) => a.startMs.compareTo(b.startMs),
    );
    return CareStreak(
      startMs: runStartMs,
      endMs: runEndMs,
      coveredMs: coveredMs,
      intervals: intervals,
      topicKey: representative?.topicKey,
      activityLabel: representative?.activityLabel,
      summary: representative?.summary,
    );
  }
}
