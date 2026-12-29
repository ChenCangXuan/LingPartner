import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/session_history_store.dart';
import '../router/input_ref.dart';
import '../router/session_entry_json.dart';
import 'work_delivery_authority.dart';
import 'work_delivery_bridge.dart';
import 'work_delivery_registry.dart';
import 'work_original_rules.dart';
import 'work_requirements_review_models.dart';
import 'work_query.dart';
import 'work_runtime.dart';

part 'work_requirements_review_editor.dart';

final class WorkRequirementsReviewService
    implements WorkRequirementsReviewGateway {
  WorkRequirementsReviewService(this.database);

  final PartnerDatabase database;

  WorkDeliveryBridge? get _bridge => workDeliveryBridgeOf(database);

  WorkDeliveryAuthority? get _authority => workDeliveryAuthorityOf(database);

  @override
  Future<WorkRequirementsReviewSnapshot> open({
    required WorkKey work,
    int? expectedRev,
  }) async {
    final loaded = await _load(work);
    if (loaded.failure != null) {
      return WorkRequirementsReviewSnapshot(
        status: loaded.failure!,
        work: work,
        message: loaded.message,
      );
    }
    final context = loaded.context!;
    if (expectedRev != null && expectedRev != context.access.currentRev) {
      return WorkRequirementsReviewSnapshot(
        status: WorkRequirementsReviewStatus.stale,
        work: work,
        currentRev: context.access.currentRev,
        message: '这件工作已经更新，重新打开后再修改要求',
      );
    }
    final built = await _buildEditor(context, work);
    if (built == null) {
      return WorkRequirementsReviewSnapshot(
        status: WorkRequirementsReviewStatus.denied,
        work: work,
        currentRev: context.access.currentRev,
        message: '当前账号或这件工作的授权已经变化',
      );
    }
    final status = context.access.editable
        ? WorkRequirementsReviewStatus.ready
        : WorkRequirementsReviewStatus.frozen;
    final messages = <String>[
      if (status == WorkRequirementsReviewStatus.frozen)
        '这件工作已冻结，只能查看要求，暂时不能保存修改',
      if (built.skippedOriginals > 0) '有的原话附件只剩文件名或读不到原件，不能再作为核对原件；请重新选择可读原件',
    ];
    return WorkRequirementsReviewSnapshot(
      status: status,
      work: work,
      currentRev: context.access.currentRev,
      options: List.unmodifiable(built.options),
      items: List.unmodifiable(built.items),
      message: messages.isEmpty ? null : messages.join('。'),
    );
  }

  @override
  Future<WorkRequirementsSaveResult> save({
    required WorkKey work,
    required List<WorkRequirementsDraftInput> items,
    int? expectedRev,
  }) async {
    final authority = _authority;
    if (authority == null) {
      return const WorkRequirementsSaveResult(
        status: WorkRequirementsReviewStatus.unavailable,
        message: '当前没有可核对的正式委托，草稿仍保留',
      );
    }
    final loaded = await _load(work);
    if (loaded.failure != null) {
      return _loadFailureResult(loaded.failure!);
    }
    final context = loaded.context!;
    if (!context.access.editable) {
      return const WorkRequirementsSaveResult(
        status: WorkRequirementsReviewStatus.frozen,
        message: '这件工作已冻结，不能保存验收要求，草稿仍保留',
      );
    }
    final built = await _buildEditor(context, work);
    if (built == null || !context.verified.stillCurrent) {
      return const WorkRequirementsSaveResult(
        status: WorkRequirementsReviewStatus.denied,
        message: '当前账号、伙伴或工作的授权已经变化，草稿仍保留',
      );
    }
    final prepared = _prepare(context, built, items);
    if (prepared.failure != null) return prepared.failure!;
    final requirements = prepared.requirements!;
    final registry = await context.bridge.support.registry;
    final existing = registry.requirementsFor(
      work: work,
      rev: context.access.currentRev,
      sourceRef: context.access.currentSourceRef,
    );
    final repeated =
        existing != null &&
        workRequirementDigest(existing) == workRequirementDigest(requirements);
    if (expectedRev != null &&
        expectedRev != context.access.currentRev &&
        !repeated) {
      return const WorkRequirementsSaveResult(
        status: WorkRequirementsReviewStatus.stale,
        message: '这件工作刚刚有了新变化，草稿还在，刷新后再保存',
      );
    }
    if (repeated) {
      final associated = await _associateCandidates(
        authority,
        work,
        requirements,
        prepared.used,
      );
      return WorkRequirementsSaveResult(
        status: WorkRequirementsReviewStatus.duplicate,
        rev: context.access.currentRev,
        associationPending: !associated,
        message: associated
            ? '这版要求已经保存，原件已按当前要求核对'
            : '这版要求已经保存，原件关联暂未完成；再次保存会继续处理',
      );
    }
    final mutation = await authority.authorizeWorkRequirements(
      work: work,
      requirements: requirements,
      replayPending: false,
    );
    if (mutation.status != MutationStatus.applied &&
        mutation.status != MutationStatus.duplicate) {
      return _mutationFailure(mutation);
    }
    final associated = await _associateCandidates(
      authority,
      work,
      requirements,
      prepared.used,
    );
    return WorkRequirementsSaveResult(
      status: mutation.status == MutationStatus.applied
          ? WorkRequirementsReviewStatus.saved
          : WorkRequirementsReviewStatus.duplicate,
      rev: context.access.nextRev,
      associationPending: !associated,
      message: associated ? '已保存这版验收要求' : '验收要求已经保存，原件关联暂未完成；再次保存会继续处理',
    );
  }

  static WorkRequirementsSaveResult _loadFailureResult(
    WorkRequirementsReviewStatus status,
  ) {
    final message = switch (status) {
      WorkRequirementsReviewStatus.denied => '当前账号、伙伴或工作的授权已经变化，草稿仍保留',
      WorkRequirementsReviewStatus.unavailable => '当前没有可核对的正式委托，草稿仍保留',
      WorkRequirementsReviewStatus.frozen => '这件工作已冻结，草稿仍保留',
      _ => '当前不能保存，草稿仍保留',
    };
    return WorkRequirementsSaveResult(status: status, message: message);
  }

  static WorkRequirementsSaveResult _mutationFailure(Mutation mutation) {
    final status = switch (mutation.status) {
      MutationStatus.stale => WorkRequirementsReviewStatus.stale,
      MutationStatus.denied ||
      MutationStatus.conflict => WorkRequirementsReviewStatus.denied,
      MutationStatus.pending =>
        mutation.reason == 'work-frozen'
            ? WorkRequirementsReviewStatus.frozen
            : WorkRequirementsReviewStatus.pending,
      MutationStatus.unknown => WorkRequirementsReviewStatus.pending,
      _ => WorkRequirementsReviewStatus.invalid,
    };
    final message = switch (status) {
      WorkRequirementsReviewStatus.stale => '这件工作刚刚有了新变化，草稿还在，刷新后再保存',
      WorkRequirementsReviewStatus.denied => '当前账号、伙伴或工作的授权已经变化，草稿仍保留',
      WorkRequirementsReviewStatus.frozen => '这件工作已冻结，不能保存验收要求，草稿仍保留',
      _ => '这次没有保存成功，草稿仍保留',
    };
    return WorkRequirementsSaveResult(status: status, message: message);
  }

  Future<bool> _associateCandidates(
    WorkDeliveryAuthority authority,
    WorkKey work,
    TrustedWorkRequirements requirements,
    List<({_MaterialChoice choice, WorkRequirementPart part})> used,
  ) async {
    try {
      if (used.isNotEmpty) {
        final loaded = await _load(work);
        if (loaded.failure != null || loaded.context == null) return false;
        final context = loaded.context!;
        if (!context.access.editable || !context.verified.stillCurrent) {
          return false;
        }
        final registry = await context.bridge.support.registry;
        final current = registry.requirementsFor(
          work: work,
          rev: context.access.currentRev,
          sourceRef: context.access.currentSourceRef,
        );
        if (current == null ||
            workRequirementDigest(current) !=
                workRequirementDigest(requirements)) {
          return false;
        }
        for (final entry in used) {
          for (final candidateId in entry.choice.candidateIds) {
            await authority.authorizeDelivery(
              candidateId: candidateId,
              work: work,
              rev: context.access.currentRev,
              partId: entry.part.id,
              materialId: entry.choice.materialId,
              version: entry.choice.version,
              versionRef: entry.choice.versionRef,
              replayPending: false,
            );
          }
        }
      }
      await authority.processPending(work: work);
      return true;
    } on Object {
      return false;
    }
  }

  Future<_LoadedReview> _load(WorkKey work) async {
    final bridge = _bridge;
    if (bridge == null) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.unavailable,
        '当前没有可核对的正式委托',
      );
    }
    final verified = await bridge.verifiedBindingFor(work);
    if (verified == null) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.denied,
        '当前账号、伙伴或这件工作的授权无法核对',
      );
    }
    final access = await bridge.trustedWorkAccessFor(work);
    if (access == null ||
        !_sameBinding(access.binding, verified.binding) ||
        !verified.stillCurrent) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.denied,
        '当前账号、伙伴或这件工作的授权已经变化',
      );
    }
    final row = verified.binding;
    final payloads = await PartnerSessionHistoryStore(
      database,
    ).payloadsOf(row.scope);
    if (!verified.stillCurrent) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.denied,
        '当前账号或这件工作的授权已经变化',
      );
    }
    final original = InputRef.findMessage(
      payloads,
      messageId: row.messageId,
      persona: work.scope.persona,
      scope: row.scope,
    );
    if (original == null ||
        original.targetRefs.length > 1 ||
        _digest(original.toJson()) != row.messageDigest) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.denied,
        '原话或原话版本无法核对',
      );
    }
    Map<String, Object?>? payload;
    for (final candidate in payloads) {
      final parsed = InputRef.fromPayload(
        candidate,
        persona: work.scope.persona,
        scope: row.scope,
      );
      if (parsed == null ||
          parsed.messageId != row.messageId ||
          _digest(parsed.toJson()) != row.messageDigest) {
        continue;
      }
      if (payload != null) {
        return const _LoadedReview.failed(
          WorkRequirementsReviewStatus.denied,
          '原话不能唯一对应',
        );
      }
      payload = candidate;
    }
    if (payload == null) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.denied,
        '原话不能唯一对应',
      );
    }
    final attachments = attachmentsOfPayload(payload);
    if (attachments.length != original.materialVersions.length) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.denied,
        '原话附件和版本无法对应',
      );
    }
    final title = verified.assignment.title.trim();
    final goal = verified.assignment.description.trim();
    final labels = WorkLabels(
      title: title.isEmpty ? '工作' : title,
      goal: goal.isEmpty ? null : goal,
    );
    final reader = WorkRuntime.reader(
      database,
      work.scope,
      () => verified.stillCurrent,
      (key) => key == work ? labels : null,
    );
    final detail = await reader.query.detail(work);
    if (!verified.stillCurrent) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.denied,
        '当前账号或这件工作的授权已经变化',
      );
    }
    if (detail.state != WorkDetailState.available || detail.detail == null) {
      final status = detail.state == WorkDetailState.failed
          ? WorkRequirementsReviewStatus.unavailable
          : WorkRequirementsReviewStatus.denied;
      return _LoadedReview.failed(status, '这件工作当前不可核对');
    }
    if (detail.detail!.currentRev != access.currentRev) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.stale,
        '这件工作已经更新',
      );
    }
    final rechecked = await bridge.trustedWorkAccessFor(work);
    if (rechecked == null ||
        !_sameBinding(rechecked.binding, row) ||
        rechecked.currentRev != access.currentRev ||
        !verified.stillCurrent) {
      return const _LoadedReview.failed(
        WorkRequirementsReviewStatus.denied,
        '当前账号或这件工作的授权已经变化',
      );
    }
    return _LoadedReview.ready(
      _ReviewContext(
        bridge: bridge,
        verified: verified,
        access: rechecked,
        original: original,
        attachments: attachments,
      ),
    );
  }

  _PreparedReview _prepare(
    _ReviewContext context,
    _BuiltEditor built,
    List<WorkRequirementsDraftInput> items,
  ) {
    if (items.isEmpty && built.preserved.isEmpty) {
      return _PreparedReview.failed(
        WorkRequirementsReviewStatus.invalid,
        '请至少添加一项要核对的要求',
      );
    }
    final parts = <WorkRequirementPart>[];
    final used = <({_MaterialChoice choice, WorkRequirementPart part})>[];
    final materialRefs = <String>{};
    final aliases = <String>{};
    for (final item in items) {
      final ref = item.materialRef.trim();
      if (ref.isEmpty) {
        return _PreparedReview.failed(
          WorkRequirementsReviewStatus.invalid,
          '请先选择“要交什么”，草稿仍保留',
        );
      }
      final choice = built.choices[ref];
      if (choice == null) {
        return _PreparedReview.failed(
          WorkRequirementsReviewStatus.ambiguous,
          '选择的材料已经变化或无法唯一对应，草稿仍保留',
        );
      }
      if (!materialRefs.add(ref) || !aliases.add(choice.fileName)) {
        return _PreparedReview.failed(
          WorkRequirementsReviewStatus.ambiguous,
          '同一份材料不能同时对应两条要求，草稿仍保留',
        );
      }
      final rule = _buildRule(item);
      if (rule.error != null) {
        return _PreparedReview.failed(
          WorkRequirementsReviewStatus.invalid,
          rule.error!,
        );
      }
      final partId = _partId(item.kind, choice.fileName);
      final part = WorkRequirementPart(
        id: partId,
        textRef: 'message:${context.verified.binding.messageId}#$partId',
        materialId: choice.materialId,
        version: choice.version,
        versionRef: choice.versionRef,
        aliases: <String>[choice.fileName],
        allowedLibraryIds: <String>[
          if (choice.libraryId != null) choice.libraryId!,
        ],
        rule: rule.rule,
      );
      parts.add(part);
      used.add((choice: choice, part: part));
    }
    final binding = context.verified.binding;
    final originRef =
        'verified-input:${binding.authorityDigest}:${binding.messageDigest}';
    return _PreparedReview.ready(
      TrustedWorkRequirements(
        origin: WorkRequirementOrigin.explicitUser,
        originRef: originRef,
        parts: <WorkRequirementPart>[...built.preserved, ...parts],
      ),
      used,
    );
  }

  Future<_BuiltEditor?> _buildEditor(
    _ReviewContext context,
    WorkKey work,
  ) async {
    final registry = await context.bridge.support.registry;
    final row = context.verified.binding;
    final account = work.scope.account.trim();
    final persona = work.scope.persona.trim();
    final workId = work.workId.trim();
    final choices = <String, _MaterialChoice>{};
    final attachments = context.attachments;
    final attachmentRoot = await _privateAttachmentRoot(
      context.bridge.support.filesDir,
    );
    var skippedOriginals = 0;
    for (var i = 0; i < attachments.length; i++) {
      final fileName = attachments[i].name.trim();
      final versionRef = context.original.materialVersions[i].trim();
      if (fileName.isEmpty || versionRef.isEmpty) continue;
      if (!await _usableStoredAttachment(
        attachmentRoot,
        attachments[i].localPath,
      )) {
        skippedOriginals++;
        continue;
      }
      final logicalKey = 'attachment:${row.messageId}:$i';
      final ref = _optionRef(<Object?>[
        'attachment',
        account,
        persona,
        workId,
        row.messageId,
        i,
        versionRef,
      ]);
      choices[ref] = _MaterialChoice(
        ref: ref,
        fileName: fileName,
        sourceLabel: '原话附件',
        materialId: _materialId(work, logicalKey),
        logicalKey: logicalKey,
        version: 1,
        versionRef: versionRef,
      );
    }
    final candidates = await registry.candidates(
      statuses: const <String>{'pending', 'presented'},
      limit: null,
      work: work,
    );
    for (final candidate in candidates) {
      if (candidate.work != work ||
          candidate.assignmentId != row.assignmentId ||
          candidate.sessionId != context.verified.assignment.sessionId ||
          candidate.historical ||
          candidate.invalidHint) {
        continue;
      }
      final libraryId = candidate.libraryId?.trim();
      if (libraryId != null && libraryId.isNotEmpty) {
        final library = await context.bridge.support.libraryMaterial(libraryId);
        if (library == null || library.deleted) continue;
        final fileName = library.fileName.trim();
        final versionRef = library.versionRef.trim();
        if (fileName.isEmpty || versionRef.isEmpty) continue;
        final logicalKey = 'library:$libraryId';
        final ref = _optionRef(<Object?>[
          'library',
          account,
          persona,
          workId,
          libraryId,
          library.version,
          versionRef,
        ]);
        final choice = choices.putIfAbsent(
          ref,
          () => _MaterialChoice(
            ref: ref,
            fileName: fileName,
            sourceLabel: '已收到的文件 · 第 ${library.version} 版',
            materialId: _materialId(work, logicalKey),
            logicalKey: logicalKey,
            libraryId: libraryId,
            version: library.version,
            versionRef: versionRef,
          ),
        );
        choice.candidateIds.add(candidate.id);
        continue;
      }
      final index = _attachmentIndex(candidate, attachments);
      if (index == null) continue;
      final versionRef = context.original.materialVersions[index];
      final ref = _optionRef(<Object?>[
        'attachment',
        account,
        persona,
        workId,
        row.messageId,
        index,
        versionRef,
      ]);
      choices[ref]?.candidateIds.add(candidate.id);
    }
    final existing = registry.requirementsFor(
      work: work,
      rev: context.access.currentRev,
      sourceRef: context.access.currentSourceRef,
    );
    final preserved = <WorkRequirementPart>[];
    final items = <WorkRequirementsDraftInput>[];
    if (existing != null) {
      for (final part in existing.parts) {
        final kind = _kindFromPartId(part.id);
        if (kind == null || part.version == null) {
          preserved.add(part);
          continue;
        }
        final choice = _choiceForExisting(work, part, choices);
        if (choice == null) {
          preserved.add(part);
          continue;
        }
        choices[choice.ref] = choice;
        items.add(_draftFromPart(kind, part, choice.ref));
      }
    }
    final ordered = choices.values.toList()
      ..sort((left, right) {
        final byName = left.fileName.compareTo(right.fileName);
        if (byName != 0) return byName;
        final bySource = left.sourceLabel.compareTo(right.sourceLabel);
        if (bySource != 0) return bySource;
        final byVersion = left.version.compareTo(right.version);
        return byVersion != 0 ? byVersion : left.ref.compareTo(right.ref);
      });
    return _BuiltEditor(
      options: <WorkRequirementMaterialOption>[
        for (final choice in ordered)
          WorkRequirementMaterialOption(
            ref: choice.ref,
            fileName: choice.fileName,
            sourceLabel: choice.sourceLabel,
            version: choice.version,
          ),
      ],
      choices: choices,
      items: items,
      preserved: preserved,
      skippedOriginals: skippedOriginals,
    );
  }

  Future<Directory?> _privateAttachmentRoot(String filesDir) async {
    try {
      final realBase = await Directory(filesDir).resolveSymbolicLinks();
      final directory = Directory(p.join(realBase, 'partner_chat_attachments'));
      final type = await FileSystemEntity.type(
        directory.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.directory) return null;
      final real = await directory.resolveSymbolicLinks();
      return p.isWithin(realBase, real) ? Directory(real) : null;
    } on Object {
      return null;
    }
  }

  Future<bool> _usableStoredAttachment(Directory? root, String? rawPath) async {
    final path = rawPath?.trim();
    if (root == null || path == null || path.isEmpty) return false;
    try {
      final lexical = p.normalize(p.absolute(path));
      if (!p.isWithin(root.path, lexical)) return false;
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type != FileSystemEntityType.file) return false;
      final real = await File(path).resolveSymbolicLinks();
      if (!p.isWithin(root.path, real)) return false;
      final length = await File(path).length();
      return length > 0 && length <= 20 * 1024 * 1024;
    } on Object {
      return false;
    }
  }

  _RuleBuildResult _buildRule(WorkRequirementsDraftInput input) {
    if (input.kind == WorkRequirementKind.table) {
      return _buildTableRule(input);
    }
    return _buildTextRule(input);
  }

  _RuleBuildResult _buildTableRule(WorkRequirementsDraftInput input) {
    final rows = _positiveInt(input.expectedRows, '需要多少人');
    if (rows.error != null) return _RuleBuildResult.failed(rows.error!);
    final columns = _terms(input.requiredColumns);
    final amountColumn = input.amountColumn.trim();
    final expectedTotal = input.expectedTotal.trim();
    if (columns.length > 64 || columns.any((column) => column.length > 120)) {
      return const _RuleBuildResult.failed('列名太长了，请写清需要的几列');
    }
    if ((amountColumn.isEmpty) != (expectedTotal.isEmpty)) {
      return const _RuleBuildResult.failed('金额列和合计金额请一起填写，或都留空');
    }
    final hasRuleInput =
        input.expectedRows.trim().isNotEmpty ||
        columns.isNotEmpty ||
        amountColumn.isNotEmpty ||
        expectedTotal.isNotEmpty;
    if (!hasRuleInput) return const _RuleBuildResult.ready(null);
    if (rows.value == null || columns.isEmpty) {
      return const _RuleBuildResult.failed('核对表格时，请把“需要多少人”和“哪些列”一起填清');
    }
    return _RuleBuildResult.ready(
      TableRuleSpec(
        expectedRows: rows.value!,
        requiredColumns: columns,
        amountColumn: amountColumn.isEmpty ? null : amountColumn,
        expectedTotal: expectedTotal.isEmpty ? null : expectedTotal,
      ),
    );
  }

  _RuleBuildResult _buildTextRule(WorkRequirementsDraftInput input) {
    final heading = input.textHeading.trim();
    final minimum = _positiveInt(input.minimumCharacters, '至少写多少字');
    if (minimum.error != null) {
      return _RuleBuildResult.failed(minimum.error!);
    }
    final contents = _terms(input.requiredContents);
    if (heading.length > 120 ||
        contents.length > 32 ||
        contents.any((item) => item.length > 120)) {
      return const _RuleBuildResult.failed('说明的核对内容太长，请精简一些');
    }
    final hasRuleInput =
        heading.isNotEmpty || minimum.value != null || contents.isNotEmpty;
    if (!hasRuleInput) return const _RuleBuildResult.ready(null);
    if (heading.isEmpty) {
      return const _RuleBuildResult.failed('请填写说明里的小标题，才能核对说明内容');
    }
    return _RuleBuildResult.ready(
      TextRuleSpec(<RequiredTextSection>[
        RequiredTextSection(
          heading,
          minimumCharacters: minimum.value ?? 1,
          requiredTokens: contents,
        ),
      ]),
    );
  }

  static ({int? value, String? error}) _positiveInt(String raw, String label) {
    final text = raw.trim();
    if (text.isEmpty) return (value: null, error: null);
    final parsed = int.tryParse(text);
    if (parsed == null || parsed < 1 || parsed > 1000000) {
      return (value: null, error: '“$label”请填正整数');
    }
    return (value: parsed, error: null);
  }

  static List<String> _terms(String raw) {
    final seen = <String>{};
    final result = <String>[];
    for (final part in raw.split(RegExp(r'[、,，;；\n\r]+'))) {
      final value = part.trim();
      if (value.isEmpty || !seen.add(value)) continue;
      result.add(value);
    }
    return result;
  }

  static String _partId(WorkRequirementKind kind, String fileName) =>
      'user:${kind.name}:$fileName';

  static WorkRequirementKind? _kindFromPartId(String id) {
    if (id.startsWith('user:table:')) return WorkRequirementKind.table;
    if (id.startsWith('user:text:')) return WorkRequirementKind.text;
    return null;
  }

  static String _materialId(WorkKey work, String logicalKey) {
    final digest = sha256.convert(
      utf8.encode(
        jsonEncode(<Object?>[
          work.scope.account.trim(),
          work.scope.persona.trim(),
          work.workId.trim(),
          logicalKey,
        ]),
      ),
    );
    return 'um_$digest';
  }

  static String _optionRef(List<Object?> components) {
    final digest = sha256.convert(
      utf8.encode(
        jsonEncode(<Object?>['work-requirement-option', ...components]),
      ),
    );
    return 'uro_$digest';
  }

  static String _digest(Object value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  static bool _sameBinding(
    AssignmentWorkBindingRow left,
    AssignmentWorkBindingRow right,
  ) =>
      left.assignmentId == right.assignmentId &&
      left.requestId == right.requestId &&
      left.accountKey == right.accountKey &&
      left.personaKey == right.personaKey &&
      left.workId == right.workId &&
      left.provider == right.provider &&
      left.sourceAccount == right.sourceAccount &&
      left.device == right.device &&
      left.service == right.service &&
      left.scope == right.scope &&
      left.messageId == right.messageId &&
      left.authorityDigest == right.authorityDigest &&
      left.messageDigest == right.messageDigest &&
      left.revokedAtMicros == null &&
      right.revokedAtMicros == null;
}
