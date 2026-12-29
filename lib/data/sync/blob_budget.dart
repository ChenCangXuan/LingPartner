/// 附件同步的流量预算、链路记账、云端余额与保留引用。
///
/// 云出站与云端暂存分开计算；直连（LAN/P2P）收到的字节不重复计云出站。
/// 账期未知时按滚动 32 天窗口统计。云端余额未知时如实标未知，不记成 0。
library;

import 'dart:convert';

const int kBlobKiB = 1024;
const int kBlobMiB = 1024 * 1024;
const int kBlobGiB = 1024 * 1024 * 1024;

const int kBlobSyncBudgetBytes = 30 * kBlobGiB;
const int kBlobSmallReserveBytes = 2 * kBlobGiB;
const int kBlobOriginalBudgetBytes = 28 * kBlobGiB;
const int kBlobRollingWindowDays = 32;
const int kBlobStagingCapBytes = 5 * kBlobGiB;
const int kBlobMinFreeDiskBytes = 10 * kBlobGiB;
const double kBlobWarnRatio = 0.8;
const int kBlobRelayLargeThresholdBytes = 20 * kBlobMiB;

/// 链路实际协商结果。优先级固定为 `lan → p2p → turn → relay`。
enum BlobLinkPath {
  lan,
  p2p,
  turn,
  relay;

  bool get isDirect => this == BlobLinkPath.lan || this == BlobLinkPath.p2p;

  bool get isCloud => !isDirect;

  bool get isRelay => this == BlobLinkPath.turn || this == BlobLinkPath.relay;

  static BlobLinkPath? tryParse(Object? raw) {
    if (raw is! String) return null;
    for (final BlobLinkPath path in BlobLinkPath.values) {
      if (path.name == raw) return path;
    }
    return null;
  }
}

const List<BlobLinkPath> kBlobLinkNegotiationOrder = <BlobLinkPath>[
  BlobLinkPath.lan,
  BlobLinkPath.p2p,
  BlobLinkPath.turn,
  BlobLinkPath.relay,
];

enum BlobTrafficCategory { small, original }

/// 传输预算策略。生产默认走产品给出的 30 GB / 2 GB / 28 GB 等值。
final class BlobTrafficPolicy {
  const BlobTrafficPolicy({
    this.totalBytes = kBlobSyncBudgetBytes,
    this.smallReserveBytes = kBlobSmallReserveBytes,
    this.stagingCapBytes = kBlobStagingCapBytes,
    this.minFreeDiskBytes = kBlobMinFreeDiskBytes,
    this.warnRatio = kBlobWarnRatio,
    this.rollingWindow = const Duration(days: kBlobRollingWindowDays),
    this.billingPeriodStart,
    this.relayLargeThresholdBytes = kBlobRelayLargeThresholdBytes,
  }) : assert(totalBytes > 0),
       assert(smallReserveBytes > 0 && smallReserveBytes < totalBytes),
       assert(warnRatio > 0 && warnRatio <= 1);

  final int totalBytes;
  final int smallReserveBytes;
  final int stagingCapBytes;
  final int minFreeDiskBytes;
  final double warnRatio;
  final Duration rollingWindow;

  /// 已知账期起点；为空时使用滚动窗口。
  final DateTime? billingPeriodStart;

  /// 超过它且只能中转时，默认先等直连，本人明确选择后才走中转。
  final int relayLargeThresholdBytes;

  int get originalBudgetBytes => totalBytes - smallReserveBytes;
}

/// 一次实际发出的字节记录。
final class BlobTrafficEntry {
  const BlobTrafficEntry({
    required this.at,
    required this.bytes,
    required this.path,
    required this.category,
    this.retry = false,
    this.blobId,
  });

  final DateTime at;
  final int bytes;
  final BlobLinkPath path;
  final BlobTrafficCategory category;
  final bool retry;
  final String? blobId;

  Map<String, Object?> toJson() => <String, Object?>{
    'at': at.toUtc().toIso8601String(),
    'bytes': bytes,
    'path': path.name,
    'category': category.name,
    if (retry) 'retry': true,
    if (blobId != null) 'blobId': blobId,
  };

  static BlobTrafficEntry? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? at = raw['at'];
    final Object? bytes = raw['bytes'];
    final BlobLinkPath? path = BlobLinkPath.tryParse(raw['path']);
    final Object? category = raw['category'];
    if (at is! String || bytes is! int || path == null || category is! String) {
      return null;
    }
    final DateTime? parsed = DateTime.tryParse(at);
    if (parsed == null || bytes < 0) return null;
    final BlobTrafficCategory? resolved = switch (category) {
      'small' => BlobTrafficCategory.small,
      'original' => BlobTrafficCategory.original,
      _ => null,
    };
    if (resolved == null) return null;
    return BlobTrafficEntry(
      at: parsed.toUtc(),
      bytes: bytes,
      path: path,
      category: resolved,
      retry: raw['retry'] == true,
      blobId: raw['blobId'] is String ? raw['blobId'] as String : null,
    );
  }
}

/// 云出站与暂存账本。
final class BlobTrafficLedger {
  BlobTrafficLedger({
    this.policy = const BlobTrafficPolicy(),
    Iterable<BlobTrafficEntry> entries = const <BlobTrafficEntry>[],
  }) : _entries = List<BlobTrafficEntry>.of(entries);

  final BlobTrafficPolicy policy;
  final List<BlobTrafficEntry> _entries;
  int _directReceivedBytes = 0;

  List<BlobTrafficEntry> get entries =>
      List<BlobTrafficEntry>.unmodifiable(_entries);

  /// 直连收到的字节单独记录，不混入云出站。
  int get directReceivedBytes => _directReceivedBytes;

  bool isInWindow(DateTime at, DateTime now) {
    final DateTime nowUtc = now.toUtc();
    final DateTime atUtc = at.toUtc();
    if (atUtc.isAfter(nowUtc)) return false;
    final DateTime? periodStart = policy.billingPeriodStart?.toUtc();
    if (periodStart != null) {
      return !atUtc.isBefore(periodStart);
    }
    final DateTime cutoff = nowUtc.subtract(policy.rollingWindow);
    return !atUtc.isBefore(cutoff);
  }

  /// 记录一次实际发送尝试（含重试）。直连也入流水，但不计云出站。
  void recordEgress({
    required int bytes,
    required BlobLinkPath path,
    required BlobTrafficCategory category,
    DateTime? at,
    bool retry = false,
    String? blobId,
  }) {
    if (bytes <= 0) return;
    _entries.add(
      BlobTrafficEntry(
        at: (at ?? DateTime.now()).toUtc(),
        bytes: bytes,
        path: path,
        category: category,
        retry: retry,
        blobId: blobId,
      ),
    );
  }

  /// 直连收到时只补云端确认，不把内容字节算进云出站。
  void recordDirectReceived(int bytes) {
    if (bytes <= 0) return;
    _directReceivedBytes += bytes;
  }

  int cloudBytes({required BlobTrafficCategory category, DateTime? now}) {
    final DateTime at = (now ?? DateTime.now()).toUtc();
    int total = 0;
    for (final BlobTrafficEntry entry in _entries) {
      if (!entry.path.isCloud) continue;
      if (entry.category != category) continue;
      if (!isInWindow(entry.at, at)) continue;
      total += entry.bytes;
    }
    return total;
  }

  int get cloudSmallBytes => cloudBytes(category: BlobTrafficCategory.small);

  int get cloudOriginalBytes =>
      cloudBytes(category: BlobTrafficCategory.original);

  int cloudTotalBytes({DateTime? now}) =>
      cloudBytes(category: BlobTrafficCategory.small, now: now) +
      cloudBytes(category: BlobTrafficCategory.original, now: now);

  BlobBudgetState snapshot({
    DateTime? now,
    int stagingBytes = 0,
    int? freeDiskBytes,
  }) {
    final DateTime at = (now ?? DateTime.now()).toUtc();
    final int small = cloudBytes(category: BlobTrafficCategory.small, now: at);
    final int original = cloudBytes(
      category: BlobTrafficCategory.original,
      now: at,
    );
    final int total = small + original;
    final int originalBudget = policy.originalBudgetBytes;
    final double originalRatio = originalBudget <= 0
        ? 1
        : original / originalBudget;
    final double totalRatio = policy.totalBytes <= 0
        ? 1
        : total / policy.totalBytes;
    final bool warning =
        originalRatio >= policy.warnRatio || totalRatio >= policy.warnRatio;
    final bool originalsPaused =
        original >= originalBudget || total >= policy.totalBytes;
    return BlobBudgetState(
      cloudSmallBytes: small,
      cloudOriginalBytes: original,
      cloudTotalBytes: total,
      originalBudgetBytes: originalBudget,
      totalBudgetBytes: policy.totalBytes,
      stagingBytes: stagingBytes,
      stagingCapBytes: policy.stagingCapBytes,
      freeDiskBytes: freeDiskBytes,
      minFreeDiskBytes: policy.minFreeDiskBytes,
      originalRatio: originalRatio,
      totalRatio: totalRatio,
      warning: warning,
      originalsPaused: originalsPaused,
      stagingFull: stagingBytes >= policy.stagingCapBytes,
      lowDisk: freeDiskBytes != null && freeDiskBytes < policy.minFreeDiskBytes,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'entries': <Object?>[
      for (final BlobTrafficEntry entry in _entries) entry.toJson(),
    ],
    'directReceivedBytes': _directReceivedBytes,
  };

  static List<BlobTrafficEntry> parseEntries(Object? raw) {
    if (raw is! Map) return const <BlobTrafficEntry>[];
    final Object? list = raw['entries'];
    if (list is! List) return const <BlobTrafficEntry>[];
    final List<BlobTrafficEntry> out = <BlobTrafficEntry>[];
    for (final Object? item in list) {
      final BlobTrafficEntry? entry = BlobTrafficEntry.tryFromJson(item);
      if (entry != null) out.add(entry);
    }
    return out;
  }
}

/// 某一刻的预算快照。云出站与暂存分开列示。
final class BlobBudgetState {
  const BlobBudgetState({
    required this.cloudSmallBytes,
    required this.cloudOriginalBytes,
    required this.cloudTotalBytes,
    required this.originalBudgetBytes,
    required this.totalBudgetBytes,
    required this.stagingBytes,
    required this.stagingCapBytes,
    required this.freeDiskBytes,
    required this.minFreeDiskBytes,
    required this.originalRatio,
    required this.totalRatio,
    required this.warning,
    required this.originalsPaused,
    required this.stagingFull,
    required this.lowDisk,
  });

  final int cloudSmallBytes;
  final int cloudOriginalBytes;
  final int cloudTotalBytes;
  final int originalBudgetBytes;
  final int totalBudgetBytes;
  final int stagingBytes;
  final int stagingCapBytes;
  final int? freeDiskBytes;
  final int minFreeDiskBytes;
  final double originalRatio;
  final double totalRatio;
  final bool warning;
  final bool originalsPaused;
  final bool stagingFull;
  final bool lowDisk;

  /// 小事件始终放行，不因原件额度暂停。
  bool get smallAllowed => true;

  int get originalRemainingBytes {
    final int remaining = originalBudgetBytes - cloudOriginalBytes;
    return remaining > 0 ? remaining : 0;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'cloudSmallBytes': cloudSmallBytes,
    'cloudOriginalBytes': cloudOriginalBytes,
    'cloudTotalBytes': cloudTotalBytes,
    'originalBudgetBytes': originalBudgetBytes,
    'totalBudgetBytes': totalBudgetBytes,
    'stagingBytes': stagingBytes,
    'stagingCapBytes': stagingCapBytes,
    'freeDiskBytes': freeDiskBytes,
    'minFreeDiskBytes': minFreeDiskBytes,
    'warning': warning,
    'originalsPaused': originalsPaused,
    'stagingFull': stagingFull,
    'lowDisk': lowDisk,
  };
}

/// 云端存储余额。未知时保持 `availableBytes == null`，不记成 0。
final class BlobCloudBalance {
  const BlobCloudBalance.known(this.availableBytes) : isKnown = true;

  const BlobCloudBalance.unknown() : isKnown = false, availableBytes = null;

  final bool isKnown;
  final int? availableBytes;

  String get message => isKnown ? '余额已取到' : '余额未知/未取到';

  @override
  String toString() => message;
}

abstract interface class BlobCloudBalanceProvider {
  Future<BlobCloudBalance> read();
}

final class CallbackBlobCloudBalanceProvider
    implements BlobCloudBalanceProvider {
  const CallbackBlobCloudBalanceProvider(this._read);

  final Future<BlobCloudBalance> Function() _read;

  @override
  Future<BlobCloudBalance> read() => _read();
}

/// 手工传大文件前的预计消耗与直接等待判断。
final class BlobTransferEstimate {
  const BlobTransferEstimate({
    required this.blobId,
    required this.scope,
    required this.path,
    required this.contentBytes,
    required this.estimatedWireBytes,
    required this.frameCount,
    required this.requiresDirectPreference,
    required this.requiresBudgetWarning,
    required this.budgetPaused,
  });

  final String blobId;
  final String scope;
  final BlobLinkPath path;
  final int contentBytes;
  final int estimatedWireBytes;
  final int frameCount;

  /// 超过大件阈值且只能中转：默认先等直连，本人明确选择才走中转。
  final bool requiresDirectPreference;
  final bool requiresBudgetWarning;
  final bool budgetPaused;
}

/// 版本引用类别。历史、证据、争议、未送达任务保护版本不被删除；
/// 聊天引用是展示层关系，删掉它不删除工作原稿。
enum BlobReferenceKind {
  history,
  evidence,
  dispute,
  undeliveredTask,
  chat;

  bool get protectsVersion => this != BlobReferenceKind.chat;
}

final class BlobReference {
  const BlobReference({
    required this.scope,
    required this.blobId,
    required this.kind,
    required this.refId,
  });

  final String scope;
  final String blobId;
  final BlobReferenceKind kind;
  final String refId;

  String get key => '$scope|$blobId';

  Map<String, Object?> toJson() => <String, Object?>{
    'scope': scope,
    'blobId': blobId,
    'kind': kind.name,
    'refId': refId,
  };

  static BlobReference? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? scope = raw['scope'];
    final Object? blobId = raw['blobId'];
    final Object? kind = raw['kind'];
    final Object? refId = raw['refId'];
    if (scope is! String ||
        blobId is! String ||
        kind is! String ||
        refId is! String ||
        scope.isEmpty ||
        blobId.isEmpty ||
        refId.isEmpty) {
      return null;
    }
    final BlobReferenceKind? parsed = switch (kind) {
      'history' => BlobReferenceKind.history,
      'evidence' => BlobReferenceKind.evidence,
      'dispute' => BlobReferenceKind.dispute,
      'undeliveredTask' => BlobReferenceKind.undeliveredTask,
      'chat' => BlobReferenceKind.chat,
      _ => null,
    };
    if (parsed == null) return null;
    return BlobReference(
      scope: scope,
      blobId: blobId,
      kind: parsed,
      refId: refId,
    );
  }
}

final class BlobCleanupReport {
  const BlobCleanupReport({
    this.deletedTempBlobs = 0,
    this.deletedTempBytes = 0,
    this.skippedReferenced = 0,
    this.skippedForeign = 0,
    this.deletedVersions = 0,
  });

  final int deletedTempBlobs;
  final int deletedTempBytes;
  final int skippedReferenced;
  final int skippedForeign;
  final int deletedVersions;

  int get deletedTotal => deletedTempBlobs + deletedVersions;
}

String encodeBlobReferences(Iterable<BlobReference> references) =>
    jsonEncode(<Object?>[
      for (final BlobReference reference in references) reference.toJson(),
    ]);
