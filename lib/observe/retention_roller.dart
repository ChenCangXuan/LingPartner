/// 保留期与容量滚动（契约 `08` §8.9.6；V36）。
///
/// ## 参数（默认值来自契约表）
///
/// | 参数 | 默认 | 可调 |
/// |---|---|---|
/// | 帧保留期 | 30 天 | 30/60/90/180 天/永久 |
/// | 帧容量上限 | 5 GB | 1/2/5/10 GB |
/// | 原始帧开关 | 关 | 开/关 |
/// | **审计凭据（`model_input`）** | **不滚动** | — |
///
/// ## 三条不能破的纪律
///
/// 1. **审计凭据不滚动**（§8.9.5 末句）：
///    > 不得把「原始帧可删」理解成「送模拼图也可删」。
///    > 前者是原始素材，后者是行为证据，保留策略不同。
/// 2. **删除前做覆盖率检查**（§8.9.6）：
///    要删的帧若尚未被任何 `activity_segments` 覆盖，**先补段再删**。
///    不做的后果：时间轴出现无法解释的空白，而那条空白恰好是删掉的。
/// 3. **删除动作进审计**（§8.9.6 末句）。
///
/// 本文件只做**决策**（该删哪些），不执行删除。
library;

/// blob 类别（对应 `obs_blobs.kind`）。
enum BlobKind {
  /// 原始单帧（可滚动）。
  frame('frame'),

  /// 合成后的拼图（可选，可由 frames 重建）。
  collage('collage'),

  /// **实际送模的拼图**（审计凭据，**不滚动**）。
  modelInput('model_input'),

  /// 节点完整文本（可选，按保留期滚动）。
  textBlob('text');

  const BlobKind(this.wire);

  final String wire;

  /// 是否受容量滚动管辖。
  ///
  /// `modelInput` 恒为 false——这一行就是 §8.9.5 那条纪律的代码形态。
  bool get isRollable => this != modelInput;
}

/// 保留策略配置。
class RetentionPolicy {
  const RetentionPolicy({
    this.frameRetentionDays = 30,
    this.frameCapacityBytes = 5 * 1024 * 1024 * 1024,
    this.keepOriginalFrames = false,
  });

  /// 帧保留期（天）。**null 表示永久**。
  final int? frameRetentionDays;

  /// 帧容量上限（字节）。
  final int frameCapacityBytes;

  /// 是否保留原始帧（默认关）。
  final bool keepOriginalFrames;

  /// 是否永久保留。
  bool get isPermanent => frameRetentionDays == null;

  /// 由契约的枚举生成（30/60/90/180/永久）。
  static const List<int?> allowedRetentionDays = <int?>[
    30,
    60,
    90,
    180,
    null,
  ];

  /// 由契约的枚举生成（1/2/5/10 GB）。
  static const List<int> allowedCapacityGb = <int>[1, 2, 5, 10];
}

/// 一条待评估的 blob。
class BlobRecord {
  const BlobRecord({
    required this.id,
    required this.kind,
    required this.createdAt,
    required this.sizeBytes,
    required this.isCoveredBySegment,
    this.pinned = false,
  });

  final String id;
  final BlobKind kind;
  final DateTime createdAt;
  final int sizeBytes;

  /// 是否已被某个 `activity_segments` 覆盖。
  ///
  /// **false 时不能删**——那会在时间轴上留无法解释的空白。
  final bool isCoveredBySegment;

  /// 是否被钉住（`model_input` 的 `pinned=1`）。
  final bool pinned;
}

/// 一条删除决策。
class DeletionDecision {
  const DeletionDecision({
    required this.blobId,
    required this.reason,
    this.deferred = false,
    this.deferredReason,
  });

  final String blobId;

  /// `expired` / `over-capacity` / `original-frames-off`。
  final String reason;

  /// 是否被推迟（覆盖率未满足）。
  final bool deferred;

  /// 推迟原因。
  final String? deferredReason;

  /// 是否真的会删。
  bool get willDelete => !deferred;
}

/// 滚动决策器。
abstract final class RetentionRoller {
  /// 计算该删哪些。
  ///
  /// 顺序（§8.9.6）：
  /// 1. **审计凭据永不进候选**（`modelInput` / `pinned`）；
  /// 2. 原始帧开关关闭时，原始帧全删（但**仍需覆盖率检查**）；
  /// 3. 过期（超过保留期）；
  /// 4. 超容量（从最旧开始删）。
  ///
  /// **覆盖率不满足的项被推迟，不是被忽略**——
  /// `deferred=true` 让调用方能去补段，补完再来删。
  static List<DeletionDecision> plan({
    required List<BlobRecord> blobs,
    required RetentionPolicy policy,
    required DateTime now,
  }) {
    final List<DeletionDecision> out = <DeletionDecision>[];

    // 1. 审计凭据排除（这一条与任何配置无关）。
    final List<BlobRecord> candidates = <BlobRecord>[
      for (final BlobRecord b in blobs)
        if (b.kind.isRollable && !b.pinned) b,
    ];

    // 计算“已保留总量”时要把不可滚动的也算进去——它们是真实占用。
    int totalBytes = 0;
    for (final BlobRecord b in blobs) {
      totalBytes += b.sizeBytes;
    }

    // 2. 原始帧开关关闭 → 原始帧全删（最高优先级）。
    if (!policy.keepOriginalFrames) {
      for (final BlobRecord b in candidates) {
        if (b.kind != BlobKind.frame) continue;
        out.add(_decide(b, 'original-frames-off'));
      }
    }

    // 3. 过期。
    if (!policy.isPermanent) {
      final DateTime cutoff = now.subtract(
        Duration(days: policy.frameRetentionDays!),
      );
      for (final BlobRecord b in candidates) {
        if (out.any((DeletionDecision d) => d.blobId == b.id)) continue;
        if (b.createdAt.isBefore(cutoff)) {
          out.add(_decide(b, 'expired'));
        }
      }
    }

    // 4. 超容量：从最旧开始删，直到回到上限内。
    final Set<String> scheduled = <String>{
      for (final DeletionDecision d in out)
        if (!d.deferred) d.blobId,
    };
    int freed = 0;
    for (final DeletionDecision d in out) {
      if (d.deferred) continue;
      final BlobRecord? b = _find(blobs, d.blobId);
      if (b != null) freed += b.sizeBytes;
    }
    int projected = totalBytes - freed;
    if (projected > policy.frameCapacityBytes) {
      final List<BlobRecord> byAge = <BlobRecord>[
        for (final BlobRecord b in candidates)
          if (!scheduled.contains(b.id)) b,
      ]..sort(
          (BlobRecord a, BlobRecord b) => a.createdAt.compareTo(b.createdAt),
        );
      for (final BlobRecord b in byAge) {
        if (projected <= policy.frameCapacityBytes) break;
        out.add(_decide(b, 'over-capacity'));
        projected -= b.sizeBytes;
      }
    }

    return out;
  }

  static DeletionDecision _decide(BlobRecord b, String reason) {
    if (!b.isCoveredBySegment) {
      // **覆盖率检查**：未被段覆盖的帧先补段再删。
      return DeletionDecision(
        blobId: b.id,
        reason: reason,
        deferred: true,
        deferredReason: 'not-covered-by-segment',
      );
    }
    return DeletionDecision(blobId: b.id, reason: reason);
  }

  static BlobRecord? _find(List<BlobRecord> blobs, String id) {
    for (final BlobRecord b in blobs) {
      if (b.id == id) return b;
    }
    return null;
  }
}
