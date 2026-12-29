part of 'work_requirements_review.dart';

extension _WorkRequirementsEditorSupport on WorkRequirementsReviewService {
  int? _attachmentIndex(
    WorkMaterialCandidate candidate,
    List<PersistedChatAttachment> attachments,
  ) {
    final fileName = candidate.fileName.trim();
    final pathHint = candidate.pathHint?.trim();
    final byPath = <int>[];
    if (pathHint != null && pathHint.isNotEmpty) {
      for (var i = 0; i < attachments.length; i++) {
        final local = attachments[i].localPath?.trim();
        if (local == null || local.isEmpty) continue;
        final hintPath = pathHint.replaceAll('\\', '/');
        final localPath = local.replaceAll('\\', '/');
        if (p.normalize(hintPath) == p.normalize(localPath) ||
            p.posix.basename(hintPath) == attachments[i].name.trim()) {
          byPath.add(i);
        }
      }
    }
    if (byPath.length == 1) return byPath.single;
    if (byPath.length > 1) return null;
    final declared = candidate.attachmentIndex;
    if (declared != null &&
        declared >= 0 &&
        declared < attachments.length &&
        attachments[declared].name.trim() == fileName) {
      return declared;
    }
    final byName = <int>[];
    for (var i = 0; i < attachments.length; i++) {
      if (attachments[i].name.trim() == fileName) byName.add(i);
    }
    return byName.length == 1 ? byName.single : null;
  }

  _MaterialChoice? _choiceForExisting(
    WorkKey work,
    WorkRequirementPart part,
    Map<String, _MaterialChoice> choices,
  ) {
    final version = part.version;
    if (version == null) return null;
    final versionRef = part.versionRef?.trim();
    final alias = part.aliases.length == 1 ? part.aliases.single.trim() : null;
    final account = work.scope.account.trim();
    final persona = work.scope.persona.trim();
    final workId = work.workId.trim();
    if (part.allowedLibraryIds.length == 1) {
      final libraryId = part.allowedLibraryIds.single.trim();
      final logicalKey = 'library:$libraryId';
      final ref = WorkRequirementsReviewService._optionRef(<Object?>[
        'library',
        account,
        persona,
        workId,
        libraryId,
        version,
        versionRef ?? '',
      ]);
      final existing = choices[ref];
      if (existing != null && existing.logicalKey == logicalKey) {
        return existing;
      }
      return _MaterialChoice(
        ref: ref,
        fileName: alias == null || alias.isEmpty ? libraryId : alias,
        sourceLabel: '当前要求 · 第 $version 版',
        materialId: WorkRequirementsReviewService._materialId(work, logicalKey),
        logicalKey: logicalKey,
        libraryId: libraryId,
        version: version,
        versionRef: versionRef,
      );
    }
    if (alias != null && alias.isNotEmpty && version == 1) {
      final matches = choices.values
          .where(
            (choice) =>
                choice.logicalKey.startsWith('attachment:') &&
                choice.fileName == alias &&
                choice.versionRef == versionRef,
          )
          .toList();
      if (matches.length == 1) return matches.single;
    }
    return null;
  }

  WorkRequirementsDraftInput _draftFromPart(
    WorkRequirementKind kind,
    WorkRequirementPart part,
    String materialRef,
  ) {
    final rule = part.rule;
    if (kind == WorkRequirementKind.table && rule is TableRuleSpec) {
      return WorkRequirementsDraftInput(
        kind: kind,
        materialRef: materialRef,
        expectedRows: '${rule.expectedRows}',
        requiredColumns: rule.requiredColumns.join('、'),
        amountColumn: rule.amountColumn ?? '',
        expectedTotal: rule.expectedTotal ?? '',
      );
    }
    if (kind == WorkRequirementKind.text && rule is TextRuleSpec) {
      final section = rule.sections.length == 1 ? rule.sections.single : null;
      return WorkRequirementsDraftInput(
        kind: kind,
        materialRef: materialRef,
        textHeading: section?.label ?? '',
        minimumCharacters: section == null
            ? ''
            : '${section.minimumCharacters}',
        requiredContents: section?.requiredTokens.join('、') ?? '',
      );
    }
    return WorkRequirementsDraftInput(kind: kind, materialRef: materialRef);
  }
}

final class _ReviewContext {
  const _ReviewContext({
    required this.bridge,
    required this.verified,
    required this.access,
    required this.original,
    required this.attachments,
  });

  final WorkDeliveryBridge bridge;
  final VerifiedWorkBinding verified;
  final TrustedWorkAccess access;
  final InputRef original;
  final List<PersistedChatAttachment> attachments;
}

final class _LoadedReview {
  const _LoadedReview.ready(this.context) : failure = null, message = null;

  const _LoadedReview.failed(this.failure, this.message) : context = null;

  final _ReviewContext? context;
  final WorkRequirementsReviewStatus? failure;
  final String? message;
}

final class _MaterialChoice {
  _MaterialChoice({
    required this.ref,
    required this.fileName,
    required this.sourceLabel,
    required this.materialId,
    required this.logicalKey,
    required this.version,
    required this.versionRef,
    this.libraryId,
  });

  final String ref;
  final String fileName;
  final String sourceLabel;
  final String materialId;
  final String logicalKey;
  final int version;
  final String? versionRef;
  final String? libraryId;
  final Set<String> candidateIds = <String>{};
}

final class _BuiltEditor {
  const _BuiltEditor({
    required this.options,
    required this.choices,
    required this.items,
    required this.preserved,
    required this.skippedOriginals,
  });

  final List<WorkRequirementMaterialOption> options;
  final Map<String, _MaterialChoice> choices;
  final List<WorkRequirementsDraftInput> items;
  final List<WorkRequirementPart> preserved;
  final int skippedOriginals;
}

final class _PreparedReview {
  const _PreparedReview.ready(this.requirements, this.used) : failure = null;

  _PreparedReview.failed(WorkRequirementsReviewStatus status, String message)
    : requirements = null,
      used = const [],
      failure = WorkRequirementsSaveResult(status: status, message: message);

  final TrustedWorkRequirements? requirements;
  final List<({_MaterialChoice choice, WorkRequirementPart part})> used;
  final WorkRequirementsSaveResult? failure;
}

final class _RuleBuildResult {
  const _RuleBuildResult.ready(this.rule) : error = null;

  const _RuleBuildResult.failed(this.error) : rule = null;

  final WorkRuleSpec? rule;
  final String? error;
}
