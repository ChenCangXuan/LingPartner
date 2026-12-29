/// 长期义务、回执与专业经验模型。
library;

enum DutyState {
  active('active'),
  paused('paused'),
  done('done');

  const DutyState(this.wireValue);

  final String wireValue;

  static DutyState fromWire(String? raw) {
    return DutyState.values.firstWhere(
      (DutyState value) => value.wireValue == raw,
      orElse: () => DutyState.active,
    );
  }
}

enum DutyEvaluation {
  noChange('noChange'),
  followUp('followUp'),
  linkedWork('linkedWork');

  const DutyEvaluation(this.wireValue);

  final String wireValue;
}

enum DutyOccurrenceState {
  awaiting('awaiting'),
  satisfied('satisfied'),
  chasing('chasing');

  const DutyOccurrenceState(this.wireValue);

  final String wireValue;

  static DutyOccurrenceState fromWire(String? raw) {
    return DutyOccurrenceState.values.firstWhere(
      (DutyOccurrenceState value) => value.wireValue == raw,
      orElse: () => DutyOccurrenceState.awaiting,
    );
  }
}

final class Duty {
  const Duty({
    required this.dutyId,
    required this.leadId,
    required this.ruleRef,
    required this.timeZone,
    required this.series,
    required this.occurrence,
    this.nextCheck,
    required this.lastObserved,
    required this.condition,
    this.workRef,
    required this.state,
    required this.createdAt,
    required this.updatedAt,
  });

  final String dutyId;
  final String leadId;
  final String ruleRef;
  final String timeZone;
  final String series;
  final String occurrence;
  final DateTime? nextCheck;
  final String lastObserved;
  final String condition;
  final String? workRef;
  final DutyState state;
  final DateTime createdAt;
  final DateTime updatedAt;

  Duty copyWith({DateTime? nextCheck, DutyState? state, DateTime? updatedAt}) =>
      Duty(
        dutyId: dutyId,
        leadId: leadId,
        ruleRef: ruleRef,
        timeZone: timeZone,
        series: series,
        occurrence: occurrence,
        nextCheck: nextCheck ?? this.nextCheck,
        lastObserved: lastObserved,
        condition: condition,
        workRef: workRef,
        state: state ?? this.state,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );
}

final class DutyOccurrence {
  const DutyOccurrence({
    required this.dutyId,
    required this.occurrence,
    required this.state,
    required this.inspected,
    required this.sourceVersion,
    required this.followUpCount,
    this.nextCheck,
    required this.updatedAt,
  });

  final String dutyId;
  final String occurrence;
  final DutyOccurrenceState state;
  final bool inspected;
  final String sourceVersion;
  final int followUpCount;
  final DateTime? nextCheck;
  final DateTime updatedAt;
}

final class DutyReceipt {
  const DutyReceipt({
    required this.receiptId,
    required this.dutyId,
    required this.occurrence,
    required this.sourceSessionRef,
    required this.verified,
    required this.createdAt,
  });

  final String receiptId;
  final String dutyId;
  final String occurrence;
  final String sourceSessionRef;
  final bool verified;
  final DateTime createdAt;
}

final class DutyEvaluationResult {
  const DutyEvaluationResult({
    required this.outcome,
    required this.duplicate,
    required this.inspected,
    required this.createdFollowUp,
    this.nextCheck,
    this.occurrence,
  });

  final DutyEvaluation outcome;
  final bool duplicate;
  final bool inspected;
  final bool createdFollowUp;
  final DateTime? nextCheck;
  final DutyOccurrence? occurrence;
}

final class DutyReceiptResult {
  const DutyReceiptResult({
    required this.verified,
    required this.reason,
    required this.receipt,
  });

  final bool verified;
  final String reason;
  final DutyReceipt? receipt;
}

final class DutySummary {
  const DutySummary({
    required this.inspections,
    required this.unresolvedOccurrences,
    required this.chaseCount,
    required this.openReceipts,
    required this.nextCheckPresent,
  });

  final int inspections;
  final int unresolvedOccurrences;
  final int chaseCount;
  final int openReceipts;
  final bool nextCheckPresent;
}

enum PracticeStatus {
  candidate('candidate'),
  active('active'),
  superseded('superseded'),
  revoked('revoked');

  const PracticeStatus(this.wireValue);

  final String wireValue;

  static PracticeStatus fromWire(String? raw) {
    return PracticeStatus.values.firstWhere(
      (PracticeStatus value) => value.wireValue == raw,
      orElse: () => PracticeStatus.candidate,
    );
  }
}

/// 专业经验的来源性质：长期明确规则、有原件核实的结论、普通观察做法。
enum PracticeOrigin {
  observed('observed'),
  explicitRule('explicitRule'),
  verifiedConclusion('verifiedConclusion');

  const PracticeOrigin(this.wireValue);

  final String wireValue;

  static PracticeOrigin fromWire(String? raw) {
    return PracticeOrigin.values.firstWhere(
      (PracticeOrigin value) => value.wireValue == raw,
      orElse: () => PracticeOrigin.observed,
    );
  }
}

final class PracticeEvidence {
  const PracticeEvidence({
    required this.evidenceRef,
    required this.occurrenceRef,
    required this.sourceRef,
    required this.forwarded,
    required this.createdAt,
    this.matterRef,
    this.invalidatedAt,
    this.invalidatedReason,
  });

  final String evidenceRef;
  final String occurrenceRef;
  final String sourceRef;
  final int forwarded;
  final DateTime createdAt;
  final String? matterRef;
  final DateTime? invalidatedAt;
  final String? invalidatedReason;

  bool get isValid => invalidatedAt == null;

  String get matterKey {
    final String value = matterRef?.trim() ?? '';
    return value.isNotEmpty ? value : occurrenceRef.trim();
  }

  String get sourceKey {
    final String value = sourceRef.trim();
    return value.isNotEmpty ? value : occurrenceRef.trim();
  }
}

final class Practice {
  Practice({
    required this.practiceId,
    required this.leadId,
    required this.subject,
    required this.valueRef,
    required this.value,
    required this.scope,
    required Iterable<PracticeEvidence> evidence,
    required this.validFrom,
    this.reviewAt,
    required this.status,
    this.supersedes,
    this.origin = PracticeOrigin.observed,
    this.visibilityScope = 'scope',
    this.allowedAudience,
    this.needsReview = false,
    this.reason,
    required this.createdAt,
    required this.updatedAt,
  }) : evidence = List.unmodifiable(evidence);

  final String practiceId;
  final String leadId;
  final String subject;
  final String valueRef;
  final int value;
  final String scope;
  final List<PracticeEvidence> evidence;
  final DateTime validFrom;
  final DateTime? reviewAt;
  final PracticeStatus status;
  final String? supersedes;
  final PracticeOrigin origin;
  final String visibilityScope;
  final String? allowedAudience;
  final bool needsReview;
  final String? reason;
  final DateTime createdAt;
  final DateTime updatedAt;

  int get independentEvidence {
    final List<PracticeEvidence> valid = evidence
        .where((PracticeEvidence entry) => entry.isValid)
        .toList(growable: false);
    if (valid.isEmpty) return 0;
    final List<int> parent = List<int>.generate(
      valid.length,
      (int index) => index,
    );
    int root(int index) {
      int current = index;
      while (parent[current] != current) {
        parent[current] = parent[parent[current]];
        current = parent[current];
      }
      return current;
    }

    void join(int left, int right) {
      final int a = root(left);
      final int b = root(right);
      if (a != b) parent[b] = a;
    }

    for (int i = 0; i < valid.length; i++) {
      for (int j = i + 1; j < valid.length; j++) {
        if (valid[i].sourceKey == valid[j].sourceKey ||
            valid[i].matterKey == valid[j].matterKey) {
          join(i, j);
        }
      }
    }
    return <int>{for (int i = 0; i < valid.length; i++) root(i)}.length;
  }

  Practice copyWith({
    PracticeStatus? status,
    bool? needsReview,
    String? reason,
    bool clearReason = false,
    DateTime? updatedAt,
  }) {
    return Practice(
      practiceId: practiceId,
      leadId: leadId,
      subject: subject,
      valueRef: valueRef,
      value: value,
      scope: scope,
      evidence: evidence,
      validFrom: validFrom,
      reviewAt: reviewAt,
      status: status ?? this.status,
      supersedes: supersedes,
      origin: origin,
      visibilityScope: visibilityScope,
      allowedAudience: allowedAudience,
      needsReview: needsReview ?? this.needsReview,
      reason: clearReason ? null : (reason ?? this.reason),
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

final class PracticeObservationResult {
  const PracticeObservationResult({
    required this.practice,
    required this.duplicateEvidence,
    required this.forwarded,
  });

  final Practice? practice;
  final bool duplicateEvidence;
  final bool forwarded;
}

final class PracticePromotionResult {
  const PracticePromotionResult({
    required this.practice,
    required this.promoted,
    required this.independentEvidence,
    required this.duplicateEvidence,
    this.reason,
  });

  final Practice? practice;
  final bool promoted;
  final int independentEvidence;
  final int duplicateEvidence;
  final String? reason;
}

final class PracticeOverride {
  const PracticeOverride({
    required this.leadId,
    required this.subject,
    required this.occurrenceRef,
    required this.value,
    required this.valueRef,
  });

  final String leadId;
  final String subject;
  final String occurrenceRef;
  final int value;
  final String valueRef;
}

/// 伙伴人格偏好写入端口；临时覆盖与观察默认不写入它。
abstract interface class LeadPersonaPreferenceSink {
  Future<void> record(String subject, int value);
}

final class PracticeTotal {
  const PracticeTotal({
    required this.total,
    required this.unitValue,
    required this.source,
    required this.occurrenceRef,
    this.needsReview = false,
    this.reason,
  });

  final int total;
  final int unitValue;
  final String source;
  final String occurrenceRef;
  final bool needsReview;
  final String? reason;
}

final class PracticeExplanation {
  PracticeExplanation({
    required this.practice,
    required Iterable<Practice> chain,
  }) : chain = List<Practice>.unmodifiable(chain);

  final Practice practice;
  final List<Practice> chain;

  String get practiceId => practice.practiceId;
  String get subject => practice.subject;
  String get valueRef => practice.valueRef;
  int get value => practice.value;
  PracticeStatus get status => practice.status;
  PracticeOrigin get origin => practice.origin;
  bool get needsReview => practice.needsReview;
  String? get reason => practice.reason;
  List<PracticeEvidence> get evidence => practice.evidence;
  String? get supersedes => practice.supersedes;
  List<String> get supersedesChain => <String>[
    for (int i = 1; i < chain.length; i++) chain[i].practiceId,
  ];
}

final class PracticeImpact {
  const PracticeImpact({
    required this.practiceId,
    required this.subject,
    required this.valueRef,
    required this.status,
    this.reason,
  });

  final String practiceId;
  final String subject;
  final String valueRef;
  final PracticeStatus status;
  final String? reason;
}

final class PracticeRetractionResult {
  const PracticeRetractionResult({
    required this.practice,
    required this.impacts,
    this.affectedDeliverables = const <String>[],
  });

  final Practice practice;
  final List<PracticeImpact> impacts;
  final List<String> affectedDeliverables;

  String get practiceId => practice.practiceId;
  String get subject => practice.subject;
  String get valueRef => practice.valueRef;
  List<String> get affectedPracticeIds => <String>[
    for (final PracticeImpact impact in impacts) impact.practiceId,
  ];
  List<String> get valueRefs => <String>[
    for (final PracticeImpact impact in impacts) impact.valueRef,
  ];

  PracticeRetractionResult withDeliverables(List<String> refs) =>
      PracticeRetractionResult(
        practice: practice,
        impacts: impacts,
        affectedDeliverables: List<String>.unmodifiable(refs),
      );
}
