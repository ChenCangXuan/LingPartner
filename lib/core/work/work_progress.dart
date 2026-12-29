part of 'work_types.dart';

enum WorkPhase {
  active,
  waiting,
  paused,
  stopping,
  stopped,
  cancelling,
  cancelled,
}

enum WorkSignalKind {
  ask,
  answered,
  submitted,
  receipt,
  block,
  pause,
  stop,
  cancel,
  linked,
  linkFailed,
  resume,
}

/// Only the authenticated observer may record effects that have happened
/// outside this store. This command never initiates a send or grants permission.
final class WorkSignal extends WorkChange {
  const WorkSignal(this.kind, [this.ref = '']);
  final WorkSignalKind kind;
  final String ref;
  bool get ownerIntent => const {
    WorkSignalKind.pause,
    WorkSignalKind.resume,
    WorkSignalKind.stop,
    WorkSignalKind.cancel,
  }.contains(kind);
  @override
  List<Object> get fields => ['signal', kind.name, ref];
}

final class Reschedule extends WorkChange {
  const Reschedule(this.due, this.basisRef);
  final DateTime due;
  final String basisRef;
  @override
  List<Object> get fields => [
    'reschedule',
    due.toUtc().microsecondsSinceEpoch,
    basisRef,
  ];
}

/// Independent facts: resolving a send never dismisses an unrelated blocker.
/// A checklist receipt refers to a specific delivery, even after reopening.
final class WorkProgress {
  WorkProgress({
    this.sequence = 0,
    this.contentRev = 1,
    this.due,
    this.phase = WorkPhase.active,
    this.blocked = false,
    this.muted = false,
    this.link,
    Iterable<String> questions = const [],
    Map<String, int> operations = const {},
    Map<String, int> settled = const {},
    Map<int, String> pendingLinks = const {},
    Map<int, String> completedLinks = const {},
    Map<int, OwnerNotice> pastNotices = const {},
    this.carryRef,
  }) : questions = Set.unmodifiable(questions),
       operations = Map.unmodifiable(operations),
       settled = Map.unmodifiable(settled),
       pendingLinks = Map.unmodifiable(pendingLinks),
       completedLinks = Map.unmodifiable(completedLinks),
       pastNotices = Map.unmodifiable(pastNotices);
  final int sequence;
  final int contentRev;
  final DateTime? due;
  final WorkPhase phase;
  final bool blocked;
  final bool muted;
  final String? link;
  final Set<String> questions;
  final Map<String, int> operations;
  final Map<String, int> settled;
  final Map<int, String> pendingLinks;
  final Map<int, String> completedLinks;
  final Map<int, OwnerNotice> pastNotices;
  final String? carryRef;
  bool get frozen => phase != WorkPhase.active && phase != WorkPhase.waiting;

  WorkProgress update({
    WorkPhase? phase,
    int? contentRev,
    DateTime? due,
    bool? blocked,
    Iterable<String>? questions,
    Map<String, int>? operations,
    Map<String, int>? settled,
    Map<int, String>? pendingLinks,
    Map<int, String>? completedLinks,
    Map<int, OwnerNotice>? pastNotices,
    String? carryRef,
    String? link,
  }) => WorkProgress(
    sequence: sequence,
    contentRev: contentRev ?? this.contentRev,
    due: due ?? this.due,
    phase: phase ?? this.phase,
    blocked: blocked ?? this.blocked,
    muted: muted,
    link: link ?? this.link,
    questions: questions ?? this.questions,
    operations: operations ?? this.operations,
    settled: settled ?? this.settled,
    pendingLinks: pendingLinks ?? this.pendingLinks,
    completedLinks: completedLinks ?? this.completedLinks,
    pastNotices: pastNotices ?? this.pastNotices,
    carryRef: contentRev == null ? carryRef ?? this.carryRef : null,
  );

  Map<String, Object?> toJson() => {
    'sequence': sequence,
    'contentRev': contentRev,
    'due': due?.microsecondsSinceEpoch,
    'phase': phase.name,
    'blocked': blocked,
    'muted': muted,
    'link': link,
    'questions': questions.toList(),
    'operations': operations,
    'settled': settled,
    'carryRef': carryRef,
    'pending': pendingLinks.map((k, v) => MapEntry(k.toString(), v)),
    'checked': completedLinks.map((k, v) => MapEntry(k.toString(), v)),
    'notices': pastNotices.map(
      (k, v) =>
          MapEntry(k.toString(), [v.id, v.receivedAt?.microsecondsSinceEpoch]),
    ),
  };

  factory WorkProgress.fromJson(Map<String, dynamic> data) {
    DateTime? time(int? n) =>
        n == null ? null : DateTime.fromMicrosecondsSinceEpoch(n, isUtc: true);
    Map<int, String> refs(String key) => (data[key] as Map<String, dynamic>)
        .map((k, v) => MapEntry(int.parse(k), v as String));
    return WorkProgress(
      sequence: data['sequence'] as int,
      contentRev: data['contentRev'] as int,
      due: time(data['due'] as int?),
      phase: WorkPhase.values.byName(data['phase'] as String),
      blocked: data['blocked'] as bool,
      muted: data['muted'] as bool,
      link: data['link'] as String?,
      questions: (data['questions'] as List<dynamic>).cast<String>(),
      operations: (data['operations'] as Map<String, dynamic>)
          .cast<String, int>(),
      settled: (data['settled'] as Map<String, dynamic>).cast<String, int>(),
      pendingLinks: refs('pending'),
      completedLinks: refs('checked'),
      carryRef: data['carryRef'] as String?,
      pastNotices: (data['notices'] as Map<String, dynamic>).map(
        (k, v) => MapEntry(int.parse(k), (
          id: v[0] as String,
          receivedAt: time(v[1] as int?),
        )),
      ),
    );
  }
}
