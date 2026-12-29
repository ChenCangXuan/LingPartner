/// 按生活日归并已稳定的材料版本，并把核查结论与原件引用控制在必要范围内。
///
/// 原始目录变化先由 `WorkspaceDirectoryObserver` 合并成稳定版本；本服务不猜
/// 归属，也不在缺少同版核查时把“有新稿”说成业务结论。
library;

import '../business/logical_day.dart';
import '../desktop/workspaces/workspace_observation_models.dart';

enum WorkspaceReviewStatus { pending, verified, rejected }

/// 明确把一份材料归到一件工作；不按文件名或标题模糊合并。
class WorkspaceWorkBinding {
  const WorkspaceWorkBinding({required this.materialId, required this.workId});

  final String materialId;
  final String workId;
}

/// 针对某个事实版本做出的核查结果。
class WorkspaceVersionReview {
  const WorkspaceVersionReview({
    required this.factId,
    required this.workId,
    required this.versionId,
    required this.status,
    this.conclusion,
    this.requirementRef,
    this.reviewedAt,
  });

  final String factId;
  final String workId;
  final String versionId;
  final WorkspaceReviewStatus status;
  final String? conclusion;
  final String? requirementRef;
  final DateTime? reviewedAt;
}

/// 由原设备在授权根内解析的最少原件引用；不携带任意电脑路径。
class WorkspaceOriginalReference {
  const WorkspaceOriginalReference({
    required this.materialId,
    required this.versionId,
    required this.rootId,
    required this.relativePath,
    required this.source,
    this.contentDigest,
  });

  final String materialId;
  final String versionId;
  final String rootId;
  final String relativePath;
  final String source;
  final String? contentDigest;
}

/// 当日摘要里的一条稳定版本事实。
class WorkspaceDayEntry {
  const WorkspaceDayEntry({
    required this.factId,
    required this.materialId,
    required this.versionId,
    required this.rootId,
    required this.relativePath,
    required this.displayName,
    required this.occurredAt,
    required this.observedAt,
    required this.timeConfidence,
    required this.reviewStatus,
    required this.pendingVerification,
    required this.acrossGap,
    required this.gapIds,
    required this.source,
    required this.reference,
    this.workspaceId,
    this.workId,
    this.conclusion,
    this.requirementRef,
  });

  final String factId;
  final String materialId;
  final String versionId;
  final String rootId;
  final String relativePath;
  final String displayName;
  final DateTime occurredAt;
  final DateTime observedAt;
  final WorkspaceTimeConfidence timeConfidence;
  final String? workspaceId;
  final String? workId;
  final WorkspaceReviewStatus reviewStatus;
  final String? conclusion;
  final String? requirementRef;
  final bool pendingVerification;
  final bool acrossGap;
  final List<String> gapIds;
  final String source;
  final WorkspaceOriginalReference reference;
}

class WorkspaceDaySummary {
  const WorkspaceDaySummary({
    required this.logicalDay,
    required this.dayStart,
    required this.dayEnd,
    required this.facts,
    required this.references,
    required this.gaps,
    required this.totalNewVersionCount,
    required this.verifiedConclusionCount,
    required this.pendingVerificationCount,
    required this.coverageComplete,
    required this.hasUnresolvedGaps,
    required this.truncated,
  });

  final DateTime logicalDay;
  final DateTime dayStart;
  final DateTime dayEnd;
  final List<WorkspaceDayEntry> facts;
  final List<WorkspaceOriginalReference> references;
  final List<WorkspaceObservationGap> gaps;
  final int totalNewVersionCount;
  final int verifiedConclusionCount;
  final int pendingVerificationCount;
  final bool coverageComplete;
  final bool hasUnresolvedGaps;
  final bool truncated;

  String renderText() {
    final StringBuffer out = StringBuffer();
    if (facts.isEmpty) {
      if (hasUnresolvedGaps) {
        return '当天暂无法确定是否有新的稳定材料版本：目录观察存在缺口。';
      }
      return '当天没有新的稳定材料版本。';
    }
    out.write('当天有 $totalNewVersionCount 份新的稳定材料版本。');
    for (final WorkspaceDayEntry entry in facts) {
      out.write(entry.displayName);
      out.write('：有新稿');
      if (entry.reviewStatus == WorkspaceReviewStatus.verified &&
          entry.conclusion != null &&
          entry.conclusion!.trim().isNotEmpty) {
        out.write('，${entry.conclusion!.trim()}');
      } else {
        out.write('，待核对');
      }
      if (entry.acrossGap) out.write('（断开期间变化已补齐）');
      out.write('。');
    }
    if (truncated) {
      final int hidden = totalNewVersionCount - facts.length;
      if (hidden > 0) out.write('另有 $hidden 份未展开。');
    }
    if (hasUnresolvedGaps) {
      out.write('目录观察仍有缺口，未见部分继续待核。');
    }
    return out.toString();
  }
}

/// 纯计算构建器，不调用模型、不触碰真实目录。
class WorkspaceDaySummaryBuilder {
  const WorkspaceDaySummaryBuilder({
    this.maxFacts = 20,
    this.maxReferences = 8,
  });

  final int maxFacts;
  final int maxReferences;

  WorkspaceDaySummary build({
    required DateTime logicalDay,
    required WorkspaceObservationSnapshot snapshot,
    List<WorkspaceWorkBinding> workBindings = const <WorkspaceWorkBinding>[],
    List<WorkspaceVersionReview> reviews = const <WorkspaceVersionReview>[],
    int? dayStartHour,
  }) {
    final int hour = (dayStartHour ?? LogicalDay.currentStartHour).clamp(0, 23);
    final DateTime calendarDay = LogicalDay.calendarDateOf(logicalDay);
    final ({DateTime dayStart, DateTime dayEnd}) bounds =
        LogicalDay.boundaryForLogicalDate(calendarDay, dayStartHour: hour);
    final WorkspaceDaySummaryBuilder normalized = WorkspaceDaySummaryBuilder(
      maxFacts: maxFacts < 0 ? 0 : maxFacts,
      maxReferences: maxReferences < 0 ? 0 : maxReferences,
    );

    final Map<String, String> materialToWork = <String, String>{
      for (final WorkspaceWorkBinding binding in workBindings)
        if (binding.materialId.trim().isNotEmpty &&
            binding.workId.trim().isNotEmpty)
          binding.materialId.trim(): binding.workId.trim(),
    };
    final Map<String, List<WorkspaceVersionReview>> reviewsByFact =
        <String, List<WorkspaceVersionReview>>{};
    final Map<String, WorkspaceVersionReview> latestByVersionId =
        <String, WorkspaceVersionReview>{};
    for (final WorkspaceVersionReview review in reviews) {
      (reviewsByFact[review.factId] ??= <WorkspaceVersionReview>[]).add(review);
      final WorkspaceVersionReview? previous =
          latestByVersionId[review.versionId];
      if (previous == null ||
          (review.reviewedAt ?? DateTime.fromMicrosecondsSinceEpoch(0)).isAfter(
            previous.reviewedAt ?? DateTime.fromMicrosecondsSinceEpoch(0),
          )) {
        latestByVersionId[review.versionId] = review;
      }
    }

    final List<WorkspaceObservationFact> candidates = snapshot.facts
        .where(_isNewStableVersion)
        .where(
          (WorkspaceObservationFact fact) =>
              _inBoundary(fact.occurredAt, bounds.dayStart, bounds.dayEnd),
        )
        .toList();
    // 同一份材料当天多次稳定保存，只交回最新稳定版本供复查。
    final Map<String, WorkspaceObservationFact> latestByMaterial =
        <String, WorkspaceObservationFact>{};
    for (final WorkspaceObservationFact fact in candidates) {
      final WorkspaceObservationFact? current =
          latestByMaterial[fact.materialId];
      if (current == null ||
          fact.occurredAt.isAfter(current.occurredAt) ||
          (fact.occurredAt.isAtSameMomentAs(current.occurredAt) &&
              fact.observedAt.isAfter(current.observedAt))) {
        latestByMaterial[fact.materialId] = fact;
      }
    }
    final List<WorkspaceObservationFact> unique =
        latestByMaterial.values.toList()
          ..sort((WorkspaceObservationFact a, WorkspaceObservationFact b) {
            final int byTime = b.occurredAt.compareTo(a.occurredAt);
            return byTime != 0 ? byTime : a.factId.compareTo(b.factId);
          });

    final List<WorkspaceDayEntry> entries = <WorkspaceDayEntry>[];
    for (final WorkspaceObservationFact fact in unique) {
      WorkspaceVersionReview? review;
      for (final WorkspaceVersionReview candidate
          in reviewsByFact[fact.factId] ?? const <WorkspaceVersionReview>[]) {
        if (candidate.versionId == fact.version.versionId) {
          review = candidate;
          break;
        }
      }
      review ??= latestByVersionId[fact.version.versionId];
      final String? workId = (review != null && review.workId.trim().isNotEmpty)
          ? review.workId.trim()
          : materialToWork[fact.materialId];
      WorkspaceReviewStatus status = WorkspaceReviewStatus.pending;
      String? conclusion;
      String? requirementRef;
      if (review != null &&
          review.versionId == fact.version.versionId &&
          review.workId.trim().isNotEmpty) {
        status = review.status;
        if (review.status == WorkspaceReviewStatus.verified &&
            review.conclusion != null &&
            review.conclusion!.trim().isNotEmpty) {
          conclusion = review.conclusion!.trim();
          requirementRef = review.requirementRef?.trim();
        }
      }
      final WorkspaceOriginalReference reference = WorkspaceOriginalReference(
        materialId: fact.materialId,
        versionId: fact.version.versionId,
        rootId: fact.rootId,
        relativePath: fact.relativePath,
        source: fact.source,
        contentDigest: fact.version.contentDigest,
      );
      entries.add(
        WorkspaceDayEntry(
          factId: fact.factId,
          materialId: fact.materialId,
          versionId: fact.version.versionId,
          rootId: fact.rootId,
          relativePath: fact.relativePath,
          displayName: workspaceDisplayName(fact.relativePath),
          occurredAt: fact.occurredAt,
          observedAt: fact.observedAt,
          timeConfidence: fact.timeConfidence,
          workspaceId: fact.workspaceId,
          workId: workId,
          reviewStatus: status,
          conclusion: conclusion,
          requirementRef: requirementRef,
          pendingVerification: status != WorkspaceReviewStatus.verified,
          acrossGap: fact.acrossGap,
          gapIds: fact.gapIds,
          source: fact.source,
          reference: reference,
        ),
      );
    }

    final List<WorkspaceDayEntry> visible =
        List<WorkspaceDayEntry>.unmodifiable(entries.take(normalized.maxFacts));
    final List<WorkspaceOriginalReference> allReferences =
        <WorkspaceOriginalReference>[];
    final Set<String> seenReferences = <String>{};
    for (final WorkspaceDayEntry entry in visible) {
      final String key = '${entry.materialId}|${entry.versionId}';
      if (seenReferences.add(key)) allReferences.add(entry.reference);
    }
    final List<WorkspaceOriginalReference> references =
        List<WorkspaceOriginalReference>.unmodifiable(
          allReferences.take(normalized.maxReferences),
        );

    final List<WorkspaceObservationGap> relevantGaps = snapshot.gaps
        .where(
          (WorkspaceObservationGap gap) =>
              _gapTouchesDay(gap, snapshot.at, bounds.dayStart, bounds.dayEnd),
        )
        .toList(growable: false);
    final bool coverageComplete =
        snapshot.roots.isNotEmpty &&
        snapshot.roots.every(
          (WorkspaceRootSnapshot root) =>
              root.coverage.status == WorkspaceObservationStatus.active &&
              root.coverage.baselineComplete,
        ) &&
        snapshot.openGaps.isEmpty;
    final bool hasUnresolvedGaps = !coverageComplete;

    int verifiedCount = 0;
    int pendingCount = 0;
    for (final WorkspaceDayEntry entry in entries) {
      if (entry.reviewStatus == WorkspaceReviewStatus.verified) {
        verifiedCount++;
      } else {
        pendingCount++;
      }
    }
    return WorkspaceDaySummary(
      logicalDay: calendarDay,
      dayStart: bounds.dayStart,
      dayEnd: bounds.dayEnd,
      facts: visible,
      references: references,
      gaps: List<WorkspaceObservationGap>.unmodifiable(relevantGaps),
      totalNewVersionCount: unique.length,
      verifiedConclusionCount: verifiedCount,
      pendingVerificationCount: pendingCount,
      coverageComplete: coverageComplete,
      hasUnresolvedGaps: hasUnresolvedGaps,
      truncated:
          unique.length > visible.length ||
          allReferences.length > references.length,
    );
  }

  bool _isNewStableVersion(WorkspaceObservationFact fact) {
    if (fact.baseline || !fact.countsAsNewWork) return false;
    return fact.change == WorkspaceChangeKind.created ||
        fact.change == WorkspaceChangeKind.modified;
  }

  bool _inBoundary(DateTime at, DateTime start, DateTime end) {
    final DateTime local = at.toLocal();
    return !local.isBefore(start) && local.isBefore(end);
  }

  bool _gapTouchesDay(
    WorkspaceObservationGap gap,
    DateTime snapshotAt,
    DateTime dayStart,
    DateTime dayEnd,
  ) {
    final DateTime start = gap.startedAt.toLocal();
    final DateTime end = (gap.endedAt ?? gap.rescanCompletedAt ?? snapshotAt)
        .toLocal();
    return start.isBefore(dayEnd) && !end.isBefore(dayStart);
  }
}
