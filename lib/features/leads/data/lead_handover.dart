import '../../../core/work/work_types.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/work_index.dart';
import '../domain/lead_models.dart';

typedef LeadHandoverInspector = Future<List<LeadHandoverItem>> Function(
  LeadScope scope,
  String leadId,
);

/// Thrown when open items cannot be checked for a lead.
///
/// Callers must treat this as "unknown" and refuse to retire, never as
/// "nothing outstanding".
final class LeadHandoverUnverified implements Exception {
  const LeadHandoverUnverified(this.reason);

  final String reason;

  @override
  String toString() => 'LeadHandoverUnverified($reason)';
}

Future<List<LeadHandoverItem>> inspectLeadHandover(
  PartnerDatabase database,
  LeadScope scope,
  String leadId, {
  LeadHandoverInspector? inspector,
  Iterable<WorkScope>? workScopes,
}) async {
  if (inspector != null) {
    return cleanLeadHandoverItems(await inspector(scope, leadId));
  }
  final List<WorkScope> scopes = <WorkScope>[
    for (final WorkScope candidate in workScopes ?? const <WorkScope>[])
      if (candidate.persona == scope.persona) candidate,
  ];
  if (scopes.isEmpty) {
    // No proven work scope for this companion: open items are unknown, so a
    // caller must not conclude that nothing is outstanding.
    throw const LeadHandoverUnverified('work-scope-unproven');
  }
  final List<WorkState> works = <WorkState>[
    for (final WorkScope workScope in scopes)
      ...await WorkIndex(database, workScope).current(),
  ];
  final List<LeadHandoverItem> items = <LeadHandoverItem>[];
  for (final WorkState work in works) {
    if (work.stage != WorkStage.open) continue;
    final String? primary = work.leadId;
    final String? workOwner = work.itemLeadIds[work.key.workId] ?? primary;
    if (workOwner == leadId) {
      items.add(
        LeadHandoverItem(kind: LeadHandoverKind.work, ref: work.key.workId),
      );
    }
    for (final String question in work.progress.questions.toList()..sort()) {
      final String ref = '${work.key.workId}:$question';
      final String? questionOwner = work.itemLeadIds[ref] ?? primary;
      if (questionOwner != leadId) continue;
      items.add(LeadHandoverItem(kind: LeadHandoverKind.inquiry, ref: ref));
    }
  }
  return cleanLeadHandoverItems(items);
}

List<LeadHandoverItem> cleanLeadHandoverItems(
  Iterable<LeadHandoverItem> values,
) {
  final Set<LeadHandoverItem> seen = <LeadHandoverItem>{};
  final List<LeadHandoverItem> result = <LeadHandoverItem>[];
  for (final LeadHandoverItem item in values) {
    final String ref = item.ref.trim();
    if (ref.isEmpty || ref.length > 240) continue;
    final LeadHandoverItem clean = LeadHandoverItem(kind: item.kind, ref: ref);
    if (!seen.add(clean)) continue;
    result.add(clean);
    if (result.length == 64) break;
  }
  result.sort((LeadHandoverItem left, LeadHandoverItem right) {
    final int byKind = left.kind.index.compareTo(right.kind.index);
    return byKind != 0 ? byKind : left.ref.compareTo(right.ref);
  });
  return List.unmodifiable(result);
}

bool sameLeadHandover(
  List<LeadHandoverItem> left,
  List<LeadHandoverItem> right,
) {
  if (left.length != right.length) return false;
  for (int index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}
