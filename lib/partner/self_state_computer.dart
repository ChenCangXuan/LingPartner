/// L2 自我状态量：**由 L3 确定性重算，不由模型自评**（契约 `03` §3.2.4、§3.3.5；G20）。
///
/// 为什么必须确定性：L2 是「关系深度、信任、当前基调」这类**可重算的数值**。
/// 让模型自评会产生两个问题：(1) 同一个 L3 输入两次得到不同数值，无法审计；
/// (2) 模型会为了"显得更亲近"而抬高数值，那是讨好而不是成长。
///
/// 三条硬约束：
/// 1. 同一 L3 输入两次重算结果**逐字段相同**（G20 判据）。
/// 2. 重算**不写 L1 正文**（L2 与 L1 是两条独立的下行方向）。
/// 3. `sample_size` 不足时给 `unknown`，**不给猜值**（§3.3.5）。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// L2 快照的字段（§3.2.4 的自我状态量）。
///
/// 数值全部可空：`null` 表示 `unknown`。**不用 0 表示 unknown**——0 是
/// 「关系很浅」，unknown 是「样本不够，不知道」，两者在呈现上完全不同。
class SelfState {
  const SelfState({
    required this.relationshipDepth,
    required this.trust,
    required this.tone,
    required this.sampleSize,
    required this.computedAt,
    required this.sourceHash,
    this.algorithmVersion = SelfStateComputer.algorithmVersion,
  });

  /// 关系深度 0..1；`null` = unknown。
  final double? relationshipDepth;

  /// 信任 0..1；`null` = unknown。
  final double? trust;

  /// 当前基调。闭集见 [SelfStateTone]；`unknown` 也是合法值。
  final SelfStateTone tone;

  /// 参与本次重算的 L3 对象数。低于阈值时前两项必须是 null。
  final int sampleSize;

  /// 重算时间（ISO8601）。用于「L2 与 L1 脱节」的一致性检查。
  final String computedAt;

  /// 输入 L3 集合的稳定指纹（排序后的 id+revision 聚合哈希；契约名 `inputs_digest`）。
  final String sourceHash;

  /// 重算算法版本号（契约 `03` §3.4.5 必填字段）。
  final String algorithmVersion;

  /// 与契约 §3.4.5 `inputs_digest` 对齐的别名。
  String get inputsDigest => sourceHash;

  bool get isUnknown => relationshipDepth == null || trust == null;

  Map<String, Object?> toJson() => <String, Object?>{
    'relationship_depth': relationshipDepth,
    'trust': trust,
    'tone': tone.wire,
    'sample_size': sampleSize,
    'computed_at': computedAt,
    'source_hash': sourceHash,
    'inputs_digest': sourceHash,
    'algorithm_version': algorithmVersion,
  };

  static SelfState? tryParse(Object? json) {
    if (json is! Map) return null;
    double? readDouble(Object? v) {
      if (v == null) return null;
      if (v is num) return v.toDouble();
      return null;
    }

    final Object? sample = json['sample_size'];
    if (sample is! int) return null;
    final Object? computedAt = json['computed_at'];
    if (computedAt is! String) return null;
    final Object? sourceHash = json['inputs_digest'] ?? json['source_hash'];
    if (sourceHash is! String) return null;
    final Object? version = json['algorithm_version'];
    return SelfState(
      relationshipDepth: readDouble(json['relationship_depth']),
      trust: readDouble(json['trust']),
      tone: SelfStateTone.tryParse(json['tone']) ?? SelfStateTone.unknown,
      sampleSize: sample,
      computedAt: computedAt,
      sourceHash: sourceHash,
      algorithmVersion: version is String && version.isNotEmpty
          ? version
          : SelfStateComputer.algorithmVersion,
    );
  }
}

/// 当前基调闭集（§3.2.4 只给语义，值域在此定稿为四值 + unknown）。
///
/// 增删值要改本节与 `self_state.md` 的校验，两处同改。
enum SelfStateTone {
  calm('calm'),
  warm('warm'),
  focused('focused'),
  strained('strained'),

  /// 样本不足或无法判定。**不是**「中性」——中性也是一种判断。
  unknown('unknown');

  const SelfStateTone(this.wire);

  final String wire;

  static SelfStateTone? tryParse(Object? value) {
    if (value is! String) return null;
    for (final SelfStateTone tone in values) {
      if (tone.wire == value) return tone;
    }
    return null;
  }
}

/// 参与重算的一条 L3 输入（只取需要的字段，不读正文）。
class L2Evidence {
  const L2Evidence({
    required this.objectId,
    required this.revision,
    required this.type,
    required this.occurredAt,
    this.salience = 0,
    this.confidence,
    this.counterparty,
    this.status = 'active',
  });

  final String objectId;
  final int revision;

  /// `episode` / `impression_relation` / `belief` 等（[L2Evidence] 只用它们分类）。
  final String type;
  final DateTime occurredAt;

  /// 0..1，仅 episode 有意义。
  final double salience;

  /// 0..1，仅 belief / impression_relation 有意义。
  final double? confidence;

  /// 关系对象标识（impression_relation 用）。
  final String? counterparty;

  final String status;

  bool get isActive => status == 'active';
}

/// L2 重算器。**纯函数**：不读文件、不调模型、不看时钟（时间由调用方注入）。
class SelfStateComputer {
  const SelfStateComputer({this.clock});

  /// 注入时钟：测试要「同一输入两次结果相同」，因此 `computedAt` 也须确定。
  /// 生产传 null 时用 [DateTime.now]，但那时 sourceHash 相同就不该重算。
  final DateTime Function()? clock;

  /// 算法版本号（与落盘 `algorithm_version` 一致，契约 `03` §3.4.5）。
  static const String algorithmVersion = 'l2-v1';

  /// 样本数阈值（§3.3.5「低 sample_size 时关系深度与基调为 unknown」）。
  ///
  /// 5 的由来：单条 episode 不足以构成「关系」，而 3 条仍可能是同一件事的三种说法。
  /// 属待标定项，见交付说明。
  static const int minSampleSize = 5;

  /// 重算。
  ///
  /// 算法全部基于**计数与加权平均**，没有随机、没有模型、没有浮点顺序依赖
  /// ——排序键是 `(objectId, revision)`，保证同一集合在任何遍历顺序下结果相同。
  SelfState compute({
    required String personaKey,
    required List<L2Evidence> evidence,
  }) {
    // 只取 active 的、且按稳定键排序。排序是确定性的前提。
    final List<L2Evidence> active = evidence
        .where((L2Evidence e) => e.isActive)
        .toList(growable: false)
      ..sort((L2Evidence a, L2Evidence b) {
        final int byId = a.objectId.compareTo(b.objectId);
        if (byId != 0) return byId;
        return a.revision.compareTo(b.revision);
      });

    final int sampleSize = active.length;
    final String sourceHash = _fingerprint(personaKey, active);
    final DateTime now = clock?.call() ?? DateTime.now();
    final String computedAt = now.toIso8601String();

    if (sampleSize < minSampleSize) {
      // 样本不足：**给 unknown，不给猜值**。这是 G7 与 G20 的共同判据。
      return SelfState(
        relationshipDepth: null,
        trust: null,
        tone: SelfStateTone.unknown,
        sampleSize: sampleSize,
        computedAt: computedAt,
        sourceHash: sourceHash,
      );
    }

    // ---- 关系深度：episode 的显著度加权 + 时间近因 ----
    final List<L2Evidence> episodes = active
        .where((L2Evidence e) => e.type == 'episode')
        .toList(growable: false);
    final List<L2Evidence> impressions = active
        .where((L2Evidence e) => e.type == 'impression_relation')
        .toList(growable: false);
    final List<L2Evidence> beliefs = active
        .where((L2Evidence e) => e.type == 'belief')
        .toList(growable: false);

    // 深度 = 0.6 * episode 覆盖度 + 0.4 * 印象置信度均值。
    // 覆盖度用「饱和函数」而不是线性计数：20 条 episode 不比 10 条亲密一倍。
    final double episodeCoverage = episodes.isEmpty
        ? 0
        : 1 - _exp(-episodes.length / 8.0); // 8 为半饱和点（待标定）
    final double impressionConfidence = impressions.isEmpty
        ? 0
        : _mean(
            impressions.map(
              (L2Evidence e) => (e.confidence ?? 0).clamp(0.0, 1.0),
            ),
          );
    final double depth = (0.6 * episodeCoverage + 0.4 * impressionConfidence)
        .clamp(0.0, 1.0);

    // ---- 信任：belief 置信度均值 × episode 正向显著度 ----
    final double beliefConfidence = beliefs.isEmpty
        ? 0
        : _mean(
            beliefs.map(
              (L2Evidence e) => (e.confidence ?? 0).clamp(0.0, 1.0),
            ),
          );
    final double salienceMean = episodes.isEmpty
        ? 0
        : _mean(episodes.map((L2Evidence e) => e.salience.clamp(0.0, 1.0)));
    final double trust = (0.5 * beliefConfidence + 0.5 * salienceMean).clamp(
      0.0,
      1.0,
    );

    // ---- 基调：由「近期显著 episode 占比」与「信念确定性」共同决定 ----
    // 纯确定性映射表，不是模型判断（§3.4 情绪隔离：基调不是情绪）。
    final double recentShare = _recentShare(episodes, now);
    final double certainty = beliefs.isEmpty
        ? 0
        : _mean(
            beliefs.map(
              (L2Evidence e) => (e.confidence ?? 0).clamp(0.0, 1.0),
            ),
          );
    final SelfStateTone tone;
    if (certainty >= 0.7 && recentShare >= 0.5) {
      tone = SelfStateTone.focused;
    } else if (depth >= 0.6 && trust >= 0.6) {
      tone = SelfStateTone.warm;
    } else if (recentShare < 0.2 && certainty < 0.4) {
      tone = SelfStateTone.strained;
    } else {
      tone = SelfStateTone.calm;
    }

    return SelfState(
      relationshipDepth: depth,
      trust: trust,
      tone: tone,
      sampleSize: sampleSize,
      computedAt: computedAt,
      sourceHash: sourceHash,
    );
  }

  /// 输入指纹：排序后的 `id@revision` 串接再哈希。与遍历顺序无关。
  static String _fingerprint(String personaKey, List<L2Evidence> sorted) {
    final String joined = sorted
        .map((L2Evidence e) => '${e.objectId}@${e.revision}')
        .join('|');
    return _sha256('$personaKey#$joined');
  }

  /// 近 7 天内发生的 episode 占比（窗口待标定）。
  static double _recentShare(List<L2Evidence> episodes, DateTime now) {
    if (episodes.isEmpty) return 0;
    final DateTime cutoff = now.subtract(const Duration(days: 7));
    final int recent = episodes
        .where((L2Evidence e) => e.occurredAt.isAfter(cutoff))
        .length;
    return recent / episodes.length;
  }

  static double _mean(Iterable<double> values) {
    if (values.isEmpty) return 0;
    double sum = 0;
    int count = 0;
    for (final double value in values) {
      sum += value;
      count++;
    }
    return sum / count;
  }

  /// 指数函数（e^-x，用级数展开实现）。`x` 恒为非负数，级数收敛快且结果稳定。
  static double _exp(double x) {
    // dart:math 的 exp 在不同平台都走同一套 double 运算，结果逐位一致。
    double t = x;
    double term = 1;
    double sum = 1;
    for (int n = 1; n <= 20; n++) {
      term *= t / n;
      sum += term;
    }
    return sum;
  }

  static String _sha256(String input) =>
      sha256.convert(utf8.encode(input)).toString();
}
