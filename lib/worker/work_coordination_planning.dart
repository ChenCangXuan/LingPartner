import 'work_coordination_models.dart';

/// Chooses the smallest coordination structure that can satisfy the work.
///
/// A native lead is only selected when at least one participant has a verified
/// result receiving channel. Without that channel the caller must keep the
/// coordinating role in its own restricted worker rather than presenting an
/// ordinary tool session as a lead.
CoordinationPlan planCoordination(CoordinationPlanInput input) {
  final List<String> parts = _clean(input.workParts);
  if (parts.isEmpty) {
    throw const FormatException('work-parts-empty');
  }
  final Set<String> partSet = parts.toSet();
  for (final entry in input.dependsOn.entries) {
    if (!partSet.contains(entry.key) ||
        entry.value.any((dependency) => !partSet.contains(dependency)) ||
        entry.value.contains(entry.key)) {
      throw const FormatException('dependency-invalid');
    }
  }
  final Map<String, Set<String>> dependencies = {
    for (final part in parts)
      part: Set<String>.unmodifiable(input.dependsOn[part] ?? const <String>{}),
  };
  _rejectCycles(parts, dependencies);

  final List<CoordinationParticipant> active = input.participants
      .where(
        (participant) => participant.active && participant.id.trim().isNotEmpty,
      )
      .toList(growable: false);
  final List<CoordinationParticipant> leads = active
      .where((participant) => participant.role == CoordinationMemberRole.lead)
      .toList(growable: false);
  final List<CoordinationParticipant> receiving = active
      .where((participant) => participant.canReceiveResults)
      .toList(growable: false);

  final bool managed =
      dependencies.values.any((values) => values.isNotEmpty) ||
      input.mayShareWritableTarget ||
      input.needsIntegration ||
      input.needsConflictDecision ||
      input.needsRootReview ||
      input.expectedRework ||
      parts.length > 1 && receiving.length == 1 && leads.isNotEmpty;

  if (!managed) {
    final bool parallel = parts.length > 1;
    return CoordinationPlan(
      mode: parallel ? CoordinationMode.parallel : CoordinationMode.single,
      parallelParts: parallel ? parts : const <String>[],
      sequentialParts: parallel ? const <String>[] : parts,
      leadId: leads.isEmpty ? null : leads.first.id.trim(),
      coordinationLayer: CoordinationLayer.formalDelivery,
    );
  }

  final CoordinationParticipant? nativeLead = receiving.isEmpty
      ? null
      : receiving.firstWhere(
          (participant) => participant.role == CoordinationMemberRole.lead,
          orElse: () => receiving.first,
        );
  final List<String> parallel = <String>[];
  final List<String> sequential = <String>[];
  for (final part in parts) {
    if (dependencies[part]!.isEmpty) {
      parallel.add(part);
    } else {
      sequential.add(part);
    }
  }
  parallel.sort();
  sequential.sort();
  return CoordinationPlan(
    mode: CoordinationMode.managed,
    parallelParts: parallel,
    sequentialParts: sequential,
    leadId: nativeLead?.id.trim(),
    coordinationLayer: nativeLead == null
        ? CoordinationLayer.formalDelivery
        : CoordinationLayer.lead,
  );
}

void _rejectCycles(List<String> parts, Map<String, Set<String>> dependencies) {
  final Map<String, int> marks = {for (final part in parts) part: 0};
  void visit(String part) {
    if (marks[part] == 1) {
      throw const FormatException('dependency-cycle');
    }
    if (marks[part] == 2) return;
    marks[part] = 1;
    for (final dependency in dependencies[part]!) {
      visit(dependency);
    }
    marks[part] = 2;
  }

  for (final part in parts) {
    visit(part);
  }
}

List<String> _clean(Iterable<String> values) {
  final Set<String> seen = <String>{};
  for (final value in values) {
    final clean = value.trim();
    if (clean.isEmpty) throw const FormatException('part-empty');
    seen.add(clean);
  }
  return seen.toList(growable: false)..sort();
}
