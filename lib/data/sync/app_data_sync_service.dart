/// 应用数据的本地写入与待送登记：同一次业务写入里更新本地记录并登记待送。
library;

import 'dart:convert';

import 'app_data_sync_recorder.dart';
import 'change_store.dart';
import 'sync_app_data_store.dart';
import 'sync_change_models.dart';
import 'sync_envelope.dart';
import 'sync_payload_guard.dart';

enum AppDataWriteStatus { applied, reused, stale, skipped, denied }

final class AppDataWriteResult {
  const AppDataWriteResult({
    required this.status,
    this.record,
    this.changeId,
    this.outcome = SyncRecordOutcome.skipped,
  });

  final AppDataWriteStatus status;
  final AppDataRecord? record;
  final String? changeId;
  final SyncRecordOutcome outcome;
}

String appDataCollectionForKind(String kind, {String? targetKind}) {
  switch (kind) {
    case kLeadProfileChangedKind:
      return 'lead.profile';
    case kWorkChangedKind:
    case kWorkScheduleChangedKind:
    case kWorkCorrectedKind:
    case kQuestionAnsweredKind:
      return 'work';
    case kDialogueMessageKind:
    case kDialogueReplyDeltaKind:
      return 'dialogue';
    case kReceiptChangedKind:
      return 'receipt';
    case kRecordRetractedKind:
      return targetKind == null || targetKind.isEmpty ? 'work' : targetKind;
    case kControlStopKind:
      return 'control';
    default:
      return 'app';
  }
}

String appDataOrigin(int version, String changeId) => '$version|$changeId';

final class AppDataSyncService {
  AppDataSyncService({
    required this._store,
    required this._data,
    required this._recorder,
    required this._authority,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final SyncChangeStore _store;
  final SyncAppDataStore _data;
  final AppDataSyncRecorder _recorder;
  final SyncAuthorityPort _authority;
  final DateTime Function() _clock;

  SyncAppDataStore get data => _data;

  Future<AppDataWriteResult> applyLocal({
    required String workspace,
    required String kind,
    required String subject,
    required String actionId,
    int? expectedVersion,
    Map<String, Object?> fields = const <String, Object?>{},
    String? action,
    String? status,
    String? targetCollection,
    String? reason,
    List<String> supersedes = const <String>[],
    bool retract = false,
    String scope = 'private',
    List<String> needs = const <String>[],
  }) async {
    if (!kDeviceSyncKinds.contains(kind)) {
      return const AppDataWriteResult(status: AppDataWriteStatus.denied);
    }
    final Map<String, Object?> cleanFields = sanitizeSyncData(kind, fields);
    await _recorder.prepare();
    final DateTime occurredAt = _clock().toUtc();
    return _data.transaction<AppDataWriteResult>(() async {
      final String collection = retract || kind == kRecordRetractedKind
          ? (targetCollection ?? 'work')
          : appDataCollectionForKind(kind);
      final AppDataRecord? current = await _data.readRecord(
        workspace: workspace,
        collection: collection,
        subject: subject,
      );
      if (expectedVersion != null &&
          (current?.version ?? 0) != expectedVersion) {
        return AppDataWriteResult(
          status: AppDataWriteStatus.stale,
          record: current,
        );
      }
      final bool isRetract = retract || kind == kRecordRetractedKind;
      final String effectiveKind = isRetract ? kRecordRetractedKind : kind;
      final SyncOutboxEntry? prior = await _priorOutbox(
        workspace: workspace,
        actionId: actionId,
      );
      if (prior != null &&
          _matchesPrior(
            prior,
            kind: effectiveKind,
            subject: subject,
            collection: collection,
            fields: cleanFields,
            expectedVersion: expectedVersion,
            action: action,
            status: status,
            reason: reason,
            supersedes: supersedes,
            retract: isRetract,
          )) {
        return AppDataWriteResult(
          status: AppDataWriteStatus.reused,
          record: current,
          changeId: prior.changeId,
          outcome: SyncRecordOutcome.reused,
        );
      }
      final int nextVersion = (current?.version ?? 0) + 1;
      final Map<String, Object?> payload = <String, Object?>{
        'fields': cleanFields,
        'baseVersion': ?expectedVersion,
        'version': nextVersion,
        if (supersedes.isNotEmpty) 'supersedes': supersedes,
        'action': ?action,
        'status': ?status,
        if (isRetract) 'deleted': true,
        if (isRetract) 'targetKind': collection,
        if (isRetract) 'targetSubject': subject,
        'reason': ?reason,
      };
      final SyncOutboxDraft draft = AppDataSyncRecorder.draftFor(
        workspace: workspace,
        kind: isRetract ? kRecordRetractedKind : kind,
        subject: subject,
        actionId: actionId,
        occurredAt: occurredAt,
        data: payload,
        needs: needs,
        scope: scope,
      );
      final SyncRecordOutcome outcome = await _recorder.record(draft);
      if (outcome == SyncRecordOutcome.isolated) {
        return AppDataWriteResult(
          status: AppDataWriteStatus.denied,
          record: current,
          outcome: outcome,
        );
      }
      String changeId = 'local:$subject:$actionId';
      if (outcome == SyncRecordOutcome.recorded ||
          outcome == SyncRecordOutcome.reused) {
        final SyncAuthority? authority = await _authority.read();
        if (authority != null && authority.isUsable) {
          final SyncOutboxEntry? entry = await _store.outboxBySource(
            workspace: workspace,
            deviceId: authority.deviceId,
            generation: authority.generation,
            source: 'action:$actionId',
          );
          if (entry != null) changeId = entry.changeId;
        }
      }
      if (isRetract) {
        await _data.writeTombstone(
          workspace: workspace,
          collection: collection,
          subject: subject,
          changeId: changeId,
          kind: kRecordRetractedKind,
          reason: reason,
        );
        final AppDataRecord? next = current == null
            ? null
            : AppDataRecord(
                workspace: workspace,
                collection: collection,
                subject: subject,
                fields: current.fields,
                origins: current.origins,
                version: nextVersion,
                status: 'retracted',
                terminalChangeId: changeId,
                updatedAt: occurredAt,
              );
        if (next != null) await _data.writeRecord(next);
        return AppDataWriteResult(
          status: outcome == SyncRecordOutcome.reused
              ? AppDataWriteStatus.reused
              : AppDataWriteStatus.applied,
          record: next,
          changeId: changeId,
          outcome: outcome,
        );
      }
      if (kind == kDialogueReplyDeltaKind) {
        final String replyId = '${cleanFields['replyId'] ?? subject}';
        final int offset = _intOf(cleanFields['offset']) ?? 0;
        final String text = '${cleanFields['text'] ?? ''}';
        final bool finalText = cleanFields['final'] == true;
        final AppDataReply? currentReply = await _data.readReply(
          workspace: workspace,
          replyId: replyId,
        );
        final Map<int, String> fragments = <int, String>{
          ...?currentReply?.fragments,
        };
        if (finalText) {
          await _data.writeReply(
            workspace: workspace,
            replyId: replyId,
            fragments: fragments,
            finalText: text,
            finalOffset: offset,
            finalChangeId: changeId,
            finalSeq: nextVersion,
          );
        } else {
          if (currentReply?.isFinal != true) {
            fragments[offset] = text;
            await _data.writeReply(
              workspace: workspace,
              replyId: replyId,
              fragments: fragments,
              finalText: currentReply?.finalText,
              finalOffset: currentReply?.finalOffset,
              finalChangeId: currentReply?.finalChangeId,
              finalSeq: currentReply?.finalSeq,
            );
          }
        }
        final AppDataRecord record = AppDataRecord(
          workspace: workspace,
          collection: collection,
          subject: subject,
          fields: cleanFields,
          origins: <String, String>{
            'replyId': appDataOrigin(nextVersion, changeId),
          },
          version: nextVersion,
          status: 'active',
          updatedAt: occurredAt,
        );
        await _data.writeRecord(record);
        return AppDataWriteResult(
          status: outcome == SyncRecordOutcome.reused
              ? AppDataWriteStatus.reused
              : AppDataWriteStatus.applied,
          record: record,
          changeId: changeId,
          outcome: outcome,
        );
      }
      if (kind == kDialogueMessageKind) {
        final String messageId = '${cleanFields['messageId'] ?? actionId}';
        final String text = '${cleanFields['text'] ?? ''}';
        final AppDataMessage? existing = await _data.readMessage(
          workspace: workspace,
          dialogueId: subject,
          messageId: messageId,
        );
        if (existing != null && existing.text != text) {
          return AppDataWriteResult(
            status: AppDataWriteStatus.denied,
            record: current,
            changeId: changeId,
            outcome: outcome,
          );
        }
        await _data.insertMessage(
          workspace: workspace,
          dialogueId: subject,
          messageId: messageId,
          text: text,
          changeId: changeId,
        );
        cleanFields['messageId'] = messageId;
      }
      final Map<String, Object?> mergedFields = <String, Object?>{
        ...?current?.fields,
        ...cleanFields,
      };
      final Map<String, String> origins = <String, String>{
        ...?current?.origins,
        for (final String key in cleanFields.keys)
          key: appDataOrigin(nextVersion, changeId),
      };
      final bool terminalAction =
          action == 'cancel' || action == 'complete' || action == 'stop';
      final String nextStatus =
          status ??
          (action == 'cancel'
              ? 'cancelled'
              : action == 'complete'
              ? 'completed'
              : action == 'stop'
              ? 'stopped'
              : current?.status ?? 'active');
      final AppDataRecord record = AppDataRecord(
        workspace: workspace,
        collection: collection,
        subject: subject,
        fields: mergedFields,
        origins: origins,
        version: nextVersion,
        status: nextStatus,
        terminalChangeId: terminalAction
            ? changeId
            : current?.terminalChangeId,
        updatedAt: occurredAt,
      );
      await _data.writeRecord(record);
      return AppDataWriteResult(
        status: outcome == SyncRecordOutcome.reused
            ? AppDataWriteStatus.reused
            : outcome == SyncRecordOutcome.skipped
            ? AppDataWriteStatus.skipped
            : AppDataWriteStatus.applied,
        record: record,
        changeId: changeId,
        outcome: outcome,
      );
    });
  }

  Future<AppDataWriteResult> updateWork({
    required String workspace,
    required String workId,
    required String actionId,
    required Map<String, Object?> fields,
    int? expectedVersion,
    List<String> supersedes = const <String>[],
    String kind = kWorkChangedKind,
    String? action,
  }) => applyLocal(
    workspace: workspace,
    kind: kind,
    subject: workId,
    actionId: actionId,
    expectedVersion: expectedVersion,
    fields: fields,
    supersedes: supersedes,
    action: action,
  );

  Future<AppDataWriteResult> retractRecord({
    required String workspace,
    required String targetCollection,
    required String subject,
    required String actionId,
    String? reason,
  }) => applyLocal(
    workspace: workspace,
    kind: kRecordRetractedKind,
    subject: subject,
    actionId: actionId,
    targetCollection: targetCollection,
    reason: reason,
    retract: true,
  );

  Future<AppDataWriteResult> updateLeadProfile({
    required String workspace,
    required String leadId,
    required String actionId,
    required Map<String, Object?> fields,
    int? expectedVersion,
    List<String> supersedes = const <String>[],
  }) => applyLocal(
    workspace: workspace,
    kind: kLeadProfileChangedKind,
    subject: leadId,
    actionId: actionId,
    expectedVersion: expectedVersion,
    fields: fields,
    supersedes: supersedes,
  );

  Future<AppDataWriteResult> sendDialogueMessage({
    required String workspace,
    required String dialogueId,
    required String messageId,
    required String actionId,
    required String text,
    String? quoteRef,
    String? workRef,
    List<String> needs = const <String>[],
  }) => applyLocal(
    workspace: workspace,
    kind: kDialogueMessageKind,
    subject: dialogueId,
    actionId: actionId,
    fields: <String, Object?>{
      'messageId': messageId,
      'text': text,
      'quoteRef': ?quoteRef,
      'workRef': ?workRef,
    },
    needs: needs,
  );

  Future<AppDataWriteResult> applyReplyDelta({
    required String workspace,
    required String dialogueId,
    required String replyId,
    required int offset,
    required String text,
    required bool finalText,
    required String actionId,
  }) => applyLocal(
    workspace: workspace,
    kind: kDialogueReplyDeltaKind,
    subject: dialogueId,
    actionId: actionId,
    fields: <String, Object?>{
      'replyId': replyId,
      'offset': offset,
      'text': text,
      'final': finalText,
    },
  );

  Future<AppDataWriteResult> sendReceipt({
    required String workspace,
    required String receiptId,
    required String actionId,
    required Map<String, Object?> fields,
  }) => applyLocal(
    workspace: workspace,
    kind: kReceiptChangedKind,
    subject: receiptId,
    actionId: actionId,
    fields: fields,
  );

  static int? _intOf(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite) return raw.toInt();
    return null;
  }

  Future<SyncOutboxEntry?> _priorOutbox({
    required String workspace,
    required String actionId,
  }) async {
    final SyncAuthority? authority = await _authority.read();
    if (authority == null || !authority.isUsable) return null;
    return _store.outboxBySource(
      workspace: workspace,
      deviceId: authority.deviceId,
      generation: authority.generation,
      source: 'action:$actionId',
    );
  }

  bool _matchesPrior(
    SyncOutboxEntry prior, {
    required String kind,
    required String subject,
    required String collection,
    required Map<String, Object?> fields,
    required int? expectedVersion,
    required String? action,
    required String? status,
    required String? reason,
    required List<String> supersedes,
    required bool retract,
  }) {
    if (prior.kind != kind || prior.subject != subject) return false;
    final SyncEnvelope envelope;
    try {
      envelope = decodeSyncEnvelope(prior.payloadJson);
    } on Object {
      return false;
    }
    final Map<String, Object?> data = envelope.data;
    if (jsonEncode(data['fields'] ?? const <String, Object?>{}) !=
        jsonEncode(fields)) {
      return false;
    }
    if (_intOf(data['baseVersion']) != expectedVersion) return false;
    if (data['action'] != action) return false;
    if (data['status'] != status) return false;
    if (data['reason'] != reason) return false;
    if ((data['deleted'] == true) != retract) return false;
    if (retract &&
        (data['targetKind'] != collection || data['targetSubject'] != subject)) {
      return false;
    }
    final Object? priorSupersedes = data['supersedes'];
    final List<String> existing = priorSupersedes is List
        ? priorSupersedes.map((Object? item) => '$item').toList()
        : const <String>[];
    if (jsonEncode(existing) != jsonEncode(supersedes)) return false;
    return true;
  }
}
