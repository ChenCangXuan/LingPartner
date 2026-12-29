/// 应用数据（工作、往来、回执、负责人资料、撤回与流式回答）的入站落地。
library;

import 'dart:convert';

import '../../../data/sync/sync_app_data_store.dart';
import '../../../data/sync/app_data_sync_service.dart';
import '../../../data/sync/sync_change_models.dart';
import '../../../data/sync/sync_envelope.dart';
import '../../../data/sync/sync_inbound_applier.dart';
import '../../../data/sync/sync_payload_guard.dart';
import '../domain/lead_models.dart';
import 'partner_lead_registry.dart';

const Set<String> _metaKeys = <String>{
  'fields',
  'recordId',
  'baseVersion',
  'version',
  'supersedes',
  'action',
  'status',
  'reason',
  'deleted',
  'retracted',
  'targetKind',
  'targetSubject',
  'stopId',
  'replyId',
  'offset',
  'text',
  'final',
  'messageId',
  'quoteRef',
  'quote',
  'workRef',
  'replyTo',
  'originalQuestion',
  'answer',
  'actionId',
  'state',
  'occurredAt',
  'observedAt',
  'occurred',
  'observed',
  'leadId',
  'baseMandateRev',
  'mandateRev',
  'baseAvatarRev',
  'avatarRev',
  'paletteKey',
};

final class AppDataSyncApplier implements SyncInboundApplier {
  AppDataSyncApplier({
    required this._store,
    this._registry,
  });

  final SyncAppDataStore _store;
  final PartnerLeadRegistry? _registry;

  @override
  Set<String> get supportedKinds => kAppSyncKinds.toSet();

  @override
  Future<SyncApplyResult> apply(
    SyncApplyRequest request, {
    required SyncAuthority authority,
    required SyncPeerGrant grant,
  }) async {
    if (!authority.isUsable ||
        grant.deviceId != request.sourceDevice ||
        grant.generation != request.generation ||
        !grant.canWrite(request.workspace, request.kind)) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final SyncScopePair? scope = SyncWorkspace.parse(request.workspace);
    if (scope == null) return const SyncApplyResult(SyncApplyOutcome.rejected);
    final SyncEnvelope envelope;
    try {
      envelope = decodeSyncEnvelope(request.envelopeJson);
    } on Object {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final Map<String, Object?> data = Map<String, Object?>.from(
      envelope.data,
    );
    final List<String> supersedes = _stringList(data['supersedes']);
    final String? action = data['action'] is String
        ? data['action']! as String
        : null;
    final Map<String, Object?> fields = _fieldsOf(request.kind, data);
    if (request.kind == kDialogueReplyDeltaKind) {
      return _applyReply(fields, request);
    }
    if (request.kind == kDialogueMessageKind) {
      return _applyMessage(fields: fields, data: data, request: request);
    }
    final String? targetKind = data['targetKind'] is String
        ? data['targetKind']! as String
        : null;
    final String? targetSubject = data['targetSubject'] is String
        ? data['targetSubject']! as String
        : null;
    final String collection = request.kind == kRecordRetractedKind
        ? (targetKind ?? 'work')
        : appDataCollectionForKind(request.kind);
    final String subject = request.kind == kRecordRetractedKind
        ? (targetSubject ?? request.subject)
        : request.subject;
    final AppDataTombstone? tombstone = await _store.readTombstone(
      workspace: request.workspace,
      collection: collection,
      subject: subject,
    );
    if (tombstone != null &&
        request.changeId != tombstone.changeId &&
        !supersedes.contains(tombstone.changeId)) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    if (await _store.isSuperseded(request.workspace, request.changeId)) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    if (request.kind == kRecordRetractedKind) {
      await _store.writeTombstone(
        workspace: request.workspace,
        collection: collection,
        subject: subject,
        changeId: request.changeId,
        kind: request.kind,
        reason: data['reason'] is String ? data['reason']! as String : null,
      );
      final AppDataRecord? current = await _store.readRecord(
        workspace: request.workspace,
        collection: collection,
        subject: subject,
      );
      if (current != null) {
        await _store.writeRecord(
          AppDataRecord(
            workspace: request.workspace,
            collection: collection,
            subject: subject,
            fields: current.fields,
            origins: current.origins,
            version: _maxInt(
              current.version,
              _intOf(data['version']) ?? current.version,
            ),
            status: 'retracted',
            terminalChangeId: request.changeId,
            updatedAt: DateTime.now().toUtc(),
          ),
        );
      }
      await _recordSupersedes(request.workspace, supersedes, request.changeId);
      return SyncApplyResult(
        SyncApplyOutcome.applied,
        localJson: jsonEncode(<String, Object?>{
          'subject': subject,
          'status': 'retracted',
        }),
        remoteJson: request.envelopeJson,
      );
    }
    if (request.kind == kControlStopKind) {
      final String stopId = '${data['stopId'] ?? request.subject}';
      final AppDataRecord record = AppDataRecord(
        workspace: request.workspace,
        collection: 'control',
        subject: stopId,
        fields: <String, Object?>{
          if (data['reason'] is String) 'reason': data['reason'],
        },
        origins: <String, String>{
          'stopId': _encodeOrigin(_intOf(data['version']) ?? 1, request.changeId),
        },
        version: _intOf(data['version']) ?? 1,
        status: 'stopped',
        terminalChangeId: request.changeId,
        updatedAt: DateTime.now().toUtc(),
      );
      await _store.writeRecord(record);
      return SyncApplyResult(
        SyncApplyOutcome.applied,
        localJson: jsonEncode(record.toJson()),
        remoteJson: request.envelopeJson,
      );
    }
    return _applyRecord(
      request: request,
      scope: scope,
      collection: collection,
      subject: subject,
      fields: fields,
      data: data,
      action: action,
      supersedes: supersedes,
    );
  }

  Future<SyncApplyResult> _applyReply(
    Map<String, Object?> fields,
    SyncApplyRequest request,
  ) async {
    final String replyId = '${fields['replyId'] ?? ''}'.trim();
    if (replyId.isEmpty) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final int? offset = _intOf(fields['offset']);
    final Object? rawText = fields['text'];
    if (offset == null || offset < 0 || rawText is! String) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final bool isFinal = fields['final'] == true;
    final AppDataReply? current = await _store.readReply(
      workspace: request.workspace,
      replyId: replyId,
    );
    if (current?.isFinal == true && !isFinal) {
      // 终稿优先于迟到旧片段，不改动已定稿内容。
      return const SyncApplyResult(SyncApplyOutcome.idempotent);
    }
    if (isFinal) {
      final AppDataReply? duplicate = current;
      if (duplicate?.isFinal == true && duplicate?.finalText == rawText) {
        return const SyncApplyResult(SyncApplyOutcome.idempotent);
      }
      await _store.writeReply(
        workspace: request.workspace,
        replyId: replyId,
        fragments: <int, String>{...?current?.fragments},
        finalText: rawText,
        finalOffset: offset,
        finalChangeId: request.changeId,
        finalSeq: request.seq,
      );
      return const SyncApplyResult(SyncApplyOutcome.applied);
    }
    final Map<int, String> fragments = <int, String>{
      ...?current?.fragments,
      offset: rawText,
    };
    await _store.writeReply(
      workspace: request.workspace,
      replyId: replyId,
      fragments: fragments,
    );
    return const SyncApplyResult(SyncApplyOutcome.applied);
  }

  Future<SyncApplyResult> _applyMessage({
    required Map<String, Object?> fields,
    required Map<String, Object?> data,
    required SyncApplyRequest request,
  }) async {
    final String messageId = '${fields['messageId'] ?? request.subject}'.trim();
    final Object? rawText = fields['text'];
    if (messageId.isEmpty || rawText is! String) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final AppDataMessage? existing = await _store.readMessage(
      workspace: request.workspace,
      dialogueId: request.subject,
      messageId: messageId,
    );
    if (existing != null) {
      if (existing.text == rawText) {
        return const SyncApplyResult(SyncApplyOutcome.idempotent);
      }
      return SyncApplyResult(
        SyncApplyOutcome.conflict,
        localJson: jsonEncode(<String, Object?>{
          'messageId': messageId,
          'text': existing.text,
        }),
        remoteJson: jsonEncode(<String, Object?>{
          'messageId': messageId,
          'text': rawText,
        }),
        detail: 'message-conflict',
      );
    }
    await _store.insertMessage(
      workspace: request.workspace,
      dialogueId: request.subject,
      messageId: messageId,
      text: rawText,
      changeId: request.changeId,
    );
    await _store.writeRecord(
      AppDataRecord(
        workspace: request.workspace,
        collection: 'dialogue',
        subject: request.subject,
        fields: <String, Object?>{
          'messageId': messageId,
          'text': rawText,
          if (fields['quoteRef'] is String) 'quoteRef': fields['quoteRef'],
          if (fields['workRef'] is String) 'workRef': fields['workRef'],
        },
        origins: <String, String>{
          'lastMessage': _encodeOrigin(
            _intOf(data['version']) ?? 1,
            request.changeId,
          ),
        },
        version: _intOf(data['version']) ?? 1,
        status: 'active',
        updatedAt: DateTime.now().toUtc(),
      ),
    );
    return SyncApplyResult(
      SyncApplyOutcome.applied,
      localJson: jsonEncode(<String, Object?>{
        'dialogueId': request.subject,
        'messageId': messageId,
      }),
      remoteJson: request.envelopeJson,
    );
  }

  Future<SyncApplyResult> _applyRecord({
    required SyncApplyRequest request,
    required SyncScopePair scope,
    required String collection,
    required String subject,
    required Map<String, Object?> fields,
    required Map<String, Object?> data,
    required String? action,
    required List<String> supersedes,
  }) async {
    final AppDataRecord? current = await _store.readRecord(
      workspace: request.workspace,
      collection: collection,
      subject: subject,
    );
    final int remoteVersion = _intOf(data['version']) ?? 1;
    final int? baseVersion = _intOf(data['baseVersion']);
    final bool hasScheduleField = fields.keys.any(
      (String key) => key == 'date' || key == 'due' || key == 'nextCheck',
    );
    if (current != null && current.isTerminal) {
      final String? terminalId = current.terminalChangeId;
      final bool supersedesTerminal =
          terminalId != null && supersedes.contains(terminalId);
      if (!supersedesTerminal &&
          (hasScheduleField ||
              action == 'reschedule' ||
              request.kind == kWorkScheduleChangedKind)) {
        return const SyncApplyResult(SyncApplyOutcome.rejected);
      }
    }
    final Map<String, Object?> localFields = <String, Object?>{
      ...?current?.fields,
    };
    final Map<String, String> origins = <String, String>{
      ...?current?.origins,
    };
    final Map<String, Object?> conflictingLocal = <String, Object?>{};
    final Map<String, Object?> conflictingRemote = <String, Object?>{};
    bool changed = false;
    for (final MapEntry<String, Object?> entry in fields.entries) {
      final String key = entry.key;
      final Object? remoteValue = entry.value;
      final bool same =
          localFields.containsKey(key) && _sameValue(localFields[key], remoteValue);
      if (same) continue;
      final String? localOrigin = origins[key];
      final String localOriginChange = _originChangeId(localOrigin);
      final int localOriginVersion = _originVersion(localOrigin);
      final bool supersededByRemote =
          localOrigin != null &&
          (supersedes.contains(localOriginChange) ||
              supersedes.contains(localOrigin));
      if (localFields.containsKey(key) &&
          localOrigin != null &&
          !supersededByRemote) {
        if (current != null && current.version > remoteVersion) {
          // 旧改动不能盖掉本地更新后的值，静默保留本地。
          continue;
        }
        if (baseVersion != null && localOriginVersion <= baseVersion) {
          // 本字段自对端基线以来未在本地改过，直接采用对端字段值。
          localFields[key] = remoteValue;
          origins[key] = _encodeOrigin(remoteVersion, request.changeId);
          changed = true;
          continue;
        }
        final bool sequential =
            current != null &&
            baseVersion != null &&
            baseVersion == current.version;
        if (!sequential && current != null) {
          conflictingLocal[key] = localFields[key];
          conflictingRemote[key] = remoteValue;
          continue;
        }
      }
      localFields[key] = remoteValue;
      origins[key] = _encodeOrigin(remoteVersion, request.changeId);
      changed = true;
    }
    final bool terminalAction =
        action == 'cancel' || action == 'complete' || action == 'stop';
    final String nextStatus = terminalAction
        ? (action == 'cancel'
              ? 'cancelled'
              : action == 'complete'
              ? 'completed'
              : 'stopped')
        : current?.status ?? 'active';
    final int nextVersion = _maxInt(current?.version ?? 0, remoteVersion);
    final AppDataRecord record = AppDataRecord(
      workspace: request.workspace,
      collection: collection,
      subject: subject,
      fields: localFields,
      origins: origins,
      version: nextVersion,
      status: nextStatus,
      terminalChangeId: terminalAction
          ? request.changeId
          : current?.terminalChangeId,
      updatedAt: DateTime.now().toUtc(),
    );
    final bool statusChanged =
        current == null ||
        current.status != record.status ||
        current.terminalChangeId != record.terminalChangeId;
    if (changed || statusChanged) {
      await _store.writeRecord(record);
      if (collection == 'lead.profile') {
        await _applyLeadProfile(scope, subject, localFields, request);
      }
    }
    await _recordSupersedes(request.workspace, supersedes, request.changeId);
    if (conflictingLocal.isNotEmpty) {
      return SyncApplyResult(
        SyncApplyOutcome.conflict,
        localJson: jsonEncode(<String, Object?>{
          'workspace': request.workspace,
          'subject': subject,
          'fields': conflictingLocal,
          'record': record.toJson(),
        }),
        remoteJson: request.envelopeJson,
        detail: 'field-conflict:${conflictingLocal.keys.join(',')}',
      );
    }
    return SyncApplyResult(
      changed || statusChanged
          ? SyncApplyOutcome.applied
          : SyncApplyOutcome.idempotent,
      localJson: jsonEncode(record.toJson()),
      remoteJson: request.envelopeJson,
    );
  }

  Future<void> _applyLeadProfile(
    SyncScopePair scope,
    String leadId,
    Map<String, Object?> fields,
    SyncApplyRequest request,
  ) async {
    final PartnerLeadRegistry? registry = _registry;
    if (registry == null) return;
    await registry.applyInbound<Object?>(() async {
      final LeadScope leadScope = LeadScope(
        account: scope.account,
        persona: scope.persona,
      );
      final Lead? current = await registry.readLead(leadScope, leadId);
      if (current == null || current.isRetired) return null;
      final String name = _stringField(fields, 'name') ?? current.name;
      final String mandate = _stringField(fields, 'mandate') ?? current.mandate;
      final String exclusions =
          _stringField(fields, 'exclusions') ?? current.exclusions;
      final List<String> workspaces = _stringListField(
        fields,
        'workspaceRefs',
      ) ??
          current.workspaceRefs;
      final List<String> skills =
          _stringListField(fields, 'skillRefs') ?? current.skillRefs;
      final String? engine = fields.containsKey('defaultEngine')
          ? (fields['defaultEngine'] is String
                ? fields['defaultEngine']! as String
                : null)
          : current.defaultEngine;
      await registry.reviseLead(
        leadScope,
        leadId: leadId,
        actionId: 'sync:${request.changeId}',
        expectedMandateRev: current.mandateRev,
        name: name,
        mandate: mandate,
        exclusions: exclusions,
        workspaceRefs: workspaces,
        skillRefs: skills,
        defaultEngine: engine,
      );
      return null;
    });
  }

  Future<void> _recordSupersedes(
    String workspace,
    List<String> supersedes,
    String supersedingId,
  ) async {
    for (final String superseded in supersedes) {
      if (superseded.trim().isEmpty) continue;
      await _store.recordSupersede(
        workspace: workspace,
        supersededId: superseded,
        supersedingId: supersedingId,
      );
    }
  }

  Map<String, Object?> _fieldsOf(
    String kind,
    Map<String, Object?> data,
  ) {
    final Map<String, Object?> out = <String, Object?>{};
    if (kind == kWorkChangedKind ||
        kind == kWorkScheduleChangedKind ||
        kind == kWorkCorrectedKind ||
        kind == kQuestionAnsweredKind) {
      // 样例把 date、zone 等字段直接放在 data 顶层，这里同样接收。
      for (final MapEntry<String, Object?> entry in data.entries) {
        if (_metaKeys.contains(entry.key)) continue;
        out[entry.key] = entry.value;
      }
    } else if (kind == kLeadProfileChangedKind) {
      for (final String key in <String>[
        'name',
        'mandate',
        'exclusions',
        'workspaceRefs',
        'skillRefs',
        'defaultEngine',
      ]) {
        if (data.containsKey(key)) out[key] = data[key];
      }
    } else if (kind == kReceiptChangedKind) {
      for (final String key in <String>[
        'actionId',
        'state',
        'occurredAt',
        'observedAt',
        'reason',
        'workRef',
      ]) {
        if (data.containsKey(key)) out[key] = data[key];
      }
    } else if (kind == kDialogueReplyDeltaKind ||
        kind == kDialogueMessageKind) {
      for (final String key in <String>[
        'replyId',
        'offset',
        'text',
        'final',
        'messageId',
        'quoteRef',
        'workRef',
      ]) {
        if (data.containsKey(key)) out[key] = data[key];
      }
    }
    final Object? nested = data['fields'];
    if (nested is Map) {
      for (final MapEntry<Object?, Object?> entry in nested.entries) {
        final String key = '${entry.key}';
        if (isForbiddenSyncKey(key)) continue;
        out[key] = entry.value;
      }
    }
    // 业务字段再经过一次敏感过滤，绝不因嵌套而漏出。
    return sanitizeSyncData(kind, out);
  }

  static bool _sameValue(Object? left, Object? right) {
    if (identical(left, right)) return true;
    return jsonEncode(left) == jsonEncode(right);
  }

  static int? _intOf(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite) return raw.toInt();
    return null;
  }

  static int _maxInt(int left, int right) => left > right ? left : right;

  static String _encodeOrigin(int version, String changeId) =>
      '$version|$changeId';

  static int _originVersion(String? origin) {
    if (origin == null) return 0;
    final int separator = origin.indexOf('|');
    if (separator <= 0) return 0;
    return int.tryParse(origin.substring(0, separator)) ?? 0;
  }

  static String _originChangeId(String? origin) {
    if (origin == null) return '';
    final int separator = origin.indexOf('|');
    if (separator < 0) return origin;
    return origin.substring(separator + 1);
  }

  static List<String> _stringList(Object? raw) {
    if (raw is! List) return const <String>[];
    return raw
        .map((Object? item) => '$item'.trim())
        .where((String item) => item.isNotEmpty)
        .toList(growable: false);
  }

  static String? _stringField(Map<String, Object?> fields, String key) =>
      fields[key] is String ? fields[key]! as String : null;

  static List<String>? _stringListField(
    Map<String, Object?> fields,
    String key,
  ) {
    if (fields[key] is! List) return null;
    return _stringList(fields[key]);
  }
}

/// 按变化类型分派的落地器：负责人头像沿用原落地，其余走应用数据落地。
final class CompositeSyncApplier implements SyncInboundApplier {
  CompositeSyncApplier({
    required SyncInboundApplier avatar,
    required SyncInboundApplier appData,
  }) : _byKind = <String, SyncInboundApplier>{
         'lead.avatar.changed': avatar,
         for (final String kind in kAppSyncKinds) kind: appData,
       };

  final Map<String, SyncInboundApplier> _byKind;

  @override
  Set<String> get supportedKinds => _byKind.keys.toSet();

  @override
  Future<SyncApplyResult> apply(
    SyncApplyRequest request, {
    required SyncAuthority authority,
    required SyncPeerGrant grant,
  }) async {
    final SyncInboundApplier? target = _byKind[request.kind];
    if (target == null) return const SyncApplyResult(SyncApplyOutcome.blocked);
    return target.apply(request, authority: authority, grant: grant);
  }
}
