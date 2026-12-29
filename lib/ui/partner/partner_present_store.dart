import 'dart:convert';

import '../../business/record_domain_executor.dart';
import '../../business/record_repository.dart';
import '../../business/task_domain_executor.dart';
import '../../business/task_repository.dart';
import '../../core/partner/present_result.dart';
import '../../data/partner_data_layer.dart';
import '../../writechain/proposal_store.dart';
import '../../writechain/write_chain.dart';

/// Read receipts only. The repositories here are short-lived so previews
/// cannot satisfy the read-before-edit checks on an assistant's write port.
abstract final class PartnerPresentStore {
  static Future<List<PresentResult>> notes(
    PartnerDataLayer? layer,
    List<SavedNoteRef> refs,
  ) async {
    if (layer == null || refs.isEmpty) return const [];
    final repository = RecordRepository(database: layer.recordsDatabase);
    return [
      for (final ref in refs) ?await _note(repository, ref.id, ref.afterPlans),
    ];
  }

  static Future<PresentResult?> _note(
    RecordRepository repository,
    String id,
    int position,
  ) async {
    try {
      final row = await repository.readRecord(id);
      if (row != null && (row.typeKey != 'note' || row.source == 'seed')) {
        return null;
      }
      return PresentResult(
        source: PresentSource.phone,
        kind: PresentKind.note,
        id: id,
        title: row?.title ?? '笔记已删除或无权查看',
        available: row != null,
        folder: row?.folderPath,
        preview: presentPreview(row?.content ?? ''),
        afterPlans: position,
      );
    } on Object {
      return PresentResult(
        source: PresentSource.phone,
        kind: PresentKind.note,
        id: id,
        title: '笔记暂时无法读取',
        available: false,
        afterPlans: position,
      );
    }
  }

  static Future<PresentResult?> _task(
    TaskRepository repository,
    String id,
  ) async {
    final key = int.tryParse(id);
    if (key == null || key <= 0 || key.toString() != id) return null;
    final row = await repository.readTask(key);
    final active = row?.deletedAt == null ? row : null;
    final parentId = active?.parentTaskId;
    final parent = parentId == null
        ? null
        : await repository.readTask(parentId);
    return PresentResult(
      source: PresentSource.phone,
      kind: PresentKind.task,
      id: id,
      title: active?.title ?? '待办已删除',
      available: active != null,
      start: active?.plannedStart,
      parent: parent?.deletedAt == null ? parent?.title : null,
    );
  }

  /// The partner ledger stores one returned ID per committed step. Never zip a
  /// flattened ID list with all steps: a later domain may have failed or stopped.
  static Future<List<PresentResult>> committed({
    required ProposalStore store,
    required String planId,
    required String persona,
    required String session,
    required Map<String, DomainExecutor> domains,
  }) async {
    final items = <PresentResult>[];
    try {
      final plan = await store.findPlan(planId);
      if (plan == null ||
          plan.personaKey != persona ||
          plan.sessionId != session) {
        return const [];
      }
      final db = store.db;
      for (final step in await store.stepsOf(planId)) {
        if (step.status != 'committed' ||
            step.operation != 'create' ||
            step.operationId != 'plan:$planId:${step.stepIndex}') {
          continue;
        }
        final domain = domains[step.domain];
        final task =
            step.domain == TaskDomainExecutor.domainKey &&
            step.module == 'task' &&
            domain is TaskDomainExecutor;
        final note =
            step.domain == RecordDomainExecutor.domainKey &&
            step.module == 'records' &&
            domain is RecordDomainExecutor;
        if (!task && !note) continue;
        try {
          final ledger =
              await (db.select(db.writeLedgerPartner)
                    ..where((t) => t.operationId.equals(step.operationId)))
                  .getSingleOrNull();
          if (ledger?.status != 'committed') continue;
          final ids = jsonDecode(ledger!.recordIdsJson);
          if (ids case [final String id] when id.trim().isNotEmpty) {
            final item = domain is TaskDomainExecutor
                ? await _task(TaskRepository(database: domain.database), id)
                : await _note(
                    RecordRepository(
                      database: (domain as RecordDomainExecutor).database,
                    ),
                    id,
                    0,
                  );
            if (item != null) items.add(item);
          }
        } on Object {
          // A damaged receipt cannot suppress other completed steps.
          continue;
        }
      }
    } on Object {
      // Showing a receipt must never turn a successful write into a retry.
      return List.unmodifiable(items);
    }
    return List.unmodifiable(items);
  }
}
