import '../core/work/work_types.dart';

enum WorkRequirementKind { table, text }

enum WorkRequirementsReviewStatus {
  ready,
  denied,
  frozen,
  stale,
  ambiguous,
  unavailable,
  saved,
  duplicate,
  invalid,
  pending,
}

final class WorkRequirementMaterialOption {
  const WorkRequirementMaterialOption({
    required this.ref,
    required this.fileName,
    required this.sourceLabel,
    required this.version,
  });

  final String ref;
  final String fileName;
  final String sourceLabel;
  final int version;

  String get label => '$fileName · $sourceLabel';
}

final class WorkRequirementsDraftInput {
  const WorkRequirementsDraftInput({
    required this.kind,
    required this.materialRef,
    this.expectedRows = '',
    this.requiredColumns = '',
    this.amountColumn = '',
    this.expectedTotal = '',
    this.textHeading = '',
    this.minimumCharacters = '',
    this.requiredContents = '',
  });

  final WorkRequirementKind kind;
  final String materialRef;
  final String expectedRows;
  final String requiredColumns;
  final String amountColumn;
  final String expectedTotal;
  final String textHeading;
  final String minimumCharacters;
  final String requiredContents;
}

final class WorkRequirementsReviewSnapshot {
  const WorkRequirementsReviewSnapshot({
    required this.status,
    required this.work,
    this.currentRev,
    this.options = const <WorkRequirementMaterialOption>[],
    this.items = const <WorkRequirementsDraftInput>[],
    this.message,
  });

  final WorkRequirementsReviewStatus status;
  final WorkKey work;
  final int? currentRev;
  final List<WorkRequirementMaterialOption> options;
  final List<WorkRequirementsDraftInput> items;
  final String? message;

  bool get canSave => status == WorkRequirementsReviewStatus.ready;
}

final class WorkRequirementsSaveResult {
  const WorkRequirementsSaveResult({
    required this.status,
    this.rev,
    this.message,
    this.associationPending = false,
  });

  final WorkRequirementsReviewStatus status;
  final int? rev;
  final String? message;
  final bool associationPending;

  bool get saved =>
      status == WorkRequirementsReviewStatus.saved ||
      status == WorkRequirementsReviewStatus.duplicate;
}

abstract interface class WorkRequirementsReviewGateway {
  Future<WorkRequirementsReviewSnapshot> open({
    required WorkKey work,
    int? expectedRev,
  });

  Future<WorkRequirementsSaveResult> save({
    required WorkKey work,
    required List<WorkRequirementsDraftInput> items,
    int? expectedRev,
  });
}

final class UnavailableWorkRequirementsReviewGateway
    implements WorkRequirementsReviewGateway {
  const UnavailableWorkRequirementsReviewGateway();

  @override
  Future<WorkRequirementsReviewSnapshot> open({
    required WorkKey work,
    int? expectedRev,
  }) async => WorkRequirementsReviewSnapshot(
    status: WorkRequirementsReviewStatus.unavailable,
    work: work,
    message: '当前没有可核对的正式委托',
  );

  @override
  Future<WorkRequirementsSaveResult> save({
    required WorkKey work,
    required List<WorkRequirementsDraftInput> items,
    int? expectedRev,
  }) async => const WorkRequirementsSaveResult(
    status: WorkRequirementsReviewStatus.unavailable,
    message: '当前没有可核对的正式委托，草稿没有保存',
  );
}
