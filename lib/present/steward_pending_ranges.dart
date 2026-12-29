/// 精确待补序号表：把「欠了哪几条」从两个整数区间升级成一张跨重启的精确表。
///
/// ## 它替掉了什么
///
/// 修前账本只记 `(sinceSeq, uptoSeq]` 两个整数。区间是对的，**但区间里的「欠」与
/// 「静默」分不开**：先暂缓 7、静默 8、再暂缓 9，就得到一个 7..9 的区间，补读时
/// 会把 8 也捞回来重投一遍，或者为了不重投 8 而整段不补，把 7 和 9 一起吞掉。
///
/// ## 三条硬口径
///
/// - **只有 board_only 建债**：永久静默（silent）、已发通知（notify_only）、
///   已入箱（enqueue）都不该事后补投；建了债就是把「说过的不再说」破坏掉。
/// - **旧账不投也不清**：旧版本写下的区间没有精确表，只能标记
///   [StewardPendingRule.legacyHoldReason]，补读既不投也不清账，等人工处置。
/// - **有界**：单会话最多 [StewardPendingRanges.maxSeqs] 条，超了丢最早的并计数，
///   绝不让一次断线把账本撑爆。
library;

// 私有字段只能靠构造函数体赋值，这条 lint 与本文件的不可变写法冲突。
// ignore_for_file: prefer_initializing_formals

import '../app/runtime/steward/steward_decision.dart';

/// 一条会话的精确待补集合（不可变；每次改动返回新实例）。
class StewardPendingRanges {
  const StewardPendingRanges._({
    required Set<int> seqs,
    required bool legacyUnverified,
    required int dropped,
  }) : _seqs = seqs,
       legacyUnverified = legacyUnverified,
       _dropped = dropped;

  /// 空表。
  factory StewardPendingRanges.empty() => const StewardPendingRanges._(
    seqs: <int>{},
    legacyUnverified: false,
    dropped: 0,
  );

  /// 旧账：只有区间、没有精确表。**不投、不清**，只留痕。
  factory StewardPendingRanges.legacy() => const StewardPendingRanges._(
    seqs: <int>{},
    legacyUnverified: true,
    dropped: 0,
  );

  /// 从一组序号构造（按上限截断，丢最早的）。
  factory StewardPendingRanges.of(Iterable<int> seqs) {
    int dropped = 0;
    final List<int> sorted = <int>[
      for (final int seq in seqs)
        if (seq > 0) seq,
    ]..sort();
    final List<int> kept = <int>[];
    for (final int seq in sorted) {
      if (!kept.contains(seq)) kept.add(seq);
    }
    while (kept.length > maxSeqs) {
      kept.removeAt(0);
      dropped++;
    }
    return StewardPendingRanges._(
      seqs: kept.toSet(),
      legacyUnverified: false,
      dropped: dropped,
    );
  }

  /// 单会话最多记多少条精确待补。
  static const int maxSeqs = 64;

  final Set<int> _seqs;

  /// 这一行是不是旧版本写下的、只剩下区间而没有精确表的账。
  final bool legacyUnverified;

  final int _dropped;

  bool get isEmpty => _seqs.isEmpty;

  bool get isNotEmpty => _seqs.isNotEmpty;

  /// 精确待补条数。
  int get length => _seqs.length;

  /// 因超上限被丢掉的条数（诊断用；被丢的不是「已处理」，是「没记住」）。
  int get droppedCount => _dropped;

  /// 升序序号表（只读视图）。
  List<int> get seqs => _seqs.toList()..sort();

  bool contains(int seq) => _seqs.contains(seq);

  /// 并入一条待补序号。
  StewardPendingRanges withSeq(int seq) {
    if (seq <= 0) return this;
    final Set<int> next = <int>{..._seqs, seq};
    int dropped = _dropped;
    final List<int> sorted = next.toList()..sort();
    while (sorted.length > maxSeqs) {
      sorted.removeAt(0);
      dropped++;
    }
    return StewardPendingRanges._(
      seqs: sorted.toSet(),
      legacyUnverified: legacyUnverified,
      dropped: dropped,
    );
  }

  /// 结掉一条（补读投出去之后调）。
  StewardPendingRanges withoutSeq(int seq) {
    if (!_seqs.contains(seq)) return this;
    return StewardPendingRanges._(
      seqs: <int>{..._seqs}..remove(seq),
      legacyUnverified: legacyUnverified,
      dropped: _dropped,
    );
  }

  /// 并表（另一份表的精确序号并入本表；任一方是旧账则结果仍按旧账处理）。
  StewardPendingRanges merged(StewardPendingRanges other) {
    final Set<int> next = <int>{..._seqs, ...other._seqs};
    final List<int> sorted = next.toList()..sort();
    int dropped = _dropped + other._dropped;
    while (sorted.length > maxSeqs) {
      sorted.removeAt(0);
      dropped++;
    }
    return StewardPendingRanges._(
      seqs: sorted.toSet(),
      legacyUnverified: legacyUnverified || other.legacyUnverified,
      dropped: dropped,
    );
  }

  /// 落盘形态：空表不写键（旧版本读到就是「没有精确表」）。
  Map<String, Object?>? toJson() {
    if (_seqs.isEmpty && !legacyUnverified) return null;
    return <String, Object?>{
      if (_seqs.isNotEmpty) 'p': seqs,
      if (legacyUnverified) 'x': 1,
      if (_dropped > 0) 'd': _dropped,
    };
  }

  /// 容错解码：形状不对返回 null（坏行不该让整本账读不出来）。
  static StewardPendingRanges? tryFromJson(Object? raw) {
    if (raw == null) return null;
    if (raw is! Map) return null;
    final Object? precise = raw['p'];
    final Object? legacy = raw['x'];
    final Object? droppedRaw = raw['d'];
    final bool isLegacy = legacy == 1 || legacy == true;
    final List<int> seqs = <int>[];
    if (precise is List) {
      for (final Object? entry in precise) {
        if (entry is int && entry > 0) seqs.add(entry);
      }
    } else if (precise != null) {
      return null;
    }
    if (seqs.isEmpty && !isLegacy) return null;
    final StewardPendingRanges base = StewardPendingRanges.of(seqs);
    final int dropped = droppedRaw is int && droppedRaw > 0 ? droppedRaw : 0;
    return StewardPendingRanges._(
      seqs: base._seqs,
      legacyUnverified: isLegacy,
      dropped: dropped + base._dropped,
    );
  }

  @override
  String toString() => legacyUnverified
      ? 'StewardPendingRanges(legacy, settled=${_seqs.length})'
      : 'StewardPendingRanges(${seqs.join(',')})';
}

/// 什么时候建债、什么时候不建。
abstract final class StewardPendingRule {
  /// 只有 `board_only`（只刷看板、暂不投）才是「晚一点补上」的债。
  ///
  /// - `silent`：永久静默（亲管叫停 / 纯短问答），补回去就是自打嘴巴。
  /// - `notify_only`：已经发过系统通知，再入箱等于同一件事说两遍。
  /// - `enqueue` / `ask` / `auto_answerable`：已经投过或另有通道。
  static bool owesReplay(StewardDecision verdict) =>
      verdict == StewardDecision.boardOnly;

  /// 旧账不投不清的留痕原因（写进账本与日志）。
  static const String legacyHoldReason = 'legacy_span_unverified';
}
