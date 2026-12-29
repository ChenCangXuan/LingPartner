/// 负责人工作的计划版本、依赖重核与迟到结果模型。
library;

enum LeadPlanStatus {
  drafting('drafting'),
  verified('verified'),
  held('held');

  const LeadPlanStatus(this.wireValue);

  final String wireValue;

  static LeadPlanStatus fromWire(String? raw) {
    return LeadPlanStatus.values.firstWhere(
      (LeadPlanStatus value) => value.wireValue == raw,
      orElse: () => LeadPlanStatus.drafting,
    );
  }
}

final class LeadPlanItem {
  const LeadPlanItem({
    required this.workId,
    required this.itemRef,
    required this.kind,
    required this.valueRef,
    required this.value,
    required this.dependencyKeys,
    required this.verified,
    required this.updatedRevision,
  });

  final String workId;
  final String itemRef;
  final String kind;
  final String valueRef;
  final int value;
  final List<String> dependencyKeys;
  final bool verified;
  final int updatedRevision;
}

final class LeadPlan {
  LeadPlan({
    required this.workId,
    required this.title,
    required this.rosterVersion,
    required this.people,
    required this.amountPerPerson,
    required this.revision,
    required this.acceptedRevision,
    required this.holdSends,
    required this.status,
    required this.relevantRechecks,
    required Iterable<LeadPlanItem> items,
    required this.createdAt,
    required this.updatedAt,
  }) : items = List.unmodifiable(items);

  final String workId;
  final String title;
  final int rosterVersion;
  final int people;
  final int amountPerPerson;
  final int revision;
  final int acceptedRevision;
  final bool holdSends;
  final LeadPlanStatus status;
  final int relevantRechecks;
  final List<LeadPlanItem> items;
  final DateTime createdAt;
  final DateTime updatedAt;

  LeadPlanItem? item(String ref) {
    for (final LeadPlanItem entry in items) {
      if (entry.itemRef == ref) return entry;
    }
    return null;
  }

  int valueOf(String ref) => item(ref)?.value ?? 0;

  String valueRefOf(String ref) => item(ref)?.valueRef ?? '';
}

final class LeadPlanRevisionRecord {
  const LeadPlanRevisionRecord({
    required this.workId,
    required this.revision,
    required this.sourceVersion,
    required this.sourceRef,
    required this.accepted,
    required this.changedKeys,
    required this.recheckedItems,
    required this.createdAt,
  });

  final String workId;
  final int revision;
  final int sourceVersion;
  final String sourceRef;
  final bool accepted;
  final List<String> changedKeys;
  final List<String> recheckedItems;
  final DateTime createdAt;
}

final class LeadPlanResult {
  const LeadPlanResult({
    required this.status,
    required this.reason,
    this.plan,
    this.recheckedItems = const <String>[],
  });

  final LeadPlanResultStatus status;
  final String? reason;
  final LeadPlan? plan;
  final List<String> recheckedItems;

  bool get isSuccess =>
      status == LeadPlanResultStatus.applied ||
      status == LeadPlanResultStatus.duplicate;

  static const LeadPlanResult denied = LeadPlanResult(
    status: LeadPlanResultStatus.denied,
    reason: 'denied',
  );
}

enum LeadPlanResultStatus { applied, duplicate, stale, denied }

final class LeadLateResultDecision {
  const LeadLateResultDecision({
    required this.accepted,
    required this.recorded,
    required this.reason,
    required this.currentRevision,
  });

  final bool accepted;
  final bool recorded;
  final String reason;
  final int currentRevision;
}

final class LeadPlanSnapshot {
  const LeadPlanSnapshot({
    required this.workId,
    required this.total,
    required this.revision,
    required this.acceptedRevision,
    required this.relevantRechecks,
    required this.revisionCount,
    required this.workCount,
    required this.summaryRef,
    required this.workPartRefs,
  });

  final String workId;
  final int total;
  final int revision;
  final int acceptedRevision;
  final int relevantRechecks;
  final int revisionCount;
  final int workCount;
  final String summaryRef;
  final List<String> workPartRefs;
}
