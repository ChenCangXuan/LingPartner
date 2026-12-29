/// 应用数据变化的待送登记：入队前过滤敏感字段，身份只来自授权端口。
library;

import 'dart:async';

import 'sync_change_models.dart';
import 'sync_envelope.dart';
import 'sync_payload_guard.dart';

final class AppDataSyncRecorder implements SyncOutboxRecorder {
  AppDataSyncRecorder({
    required this._authority,
    required this._prepareSchema,
    required this._append,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final SyncAuthorityPort _authority;
  final Future<void> Function() _prepareSchema;
  final Future<SyncRecordOutcome> Function({
      required SyncOutboxHeader header,
      required SyncPayloadEncoder encode,
  })
  _append;
  final DateTime Function() _clock;

  static final Object _suppressKey = Object();

  @override
  Future<void> prepare() => _prepareSchema();

  @override
  Future<T> withoutOutbound<T>(Future<T> Function() action) {
    return runZoned<Future<T>>(
      action,
      zoneValues: <Object?, Object?>{_suppressKey: true},
    );
  }

  bool get _suppressed => Zone.current[_suppressKey] == true;

  @override
  Future<SyncRecordOutcome> record(SyncOutboxDraft draft) async {
    if (_suppressed) return SyncRecordOutcome.skipped;
    final SyncAuthority? authority = await _authority.read();
    if (authority == null || !authority.isUsable) {
      return SyncRecordOutcome.skipped;
    }
    if (SyncWorkspace.parse(draft.workspace) == null) {
      return SyncRecordOutcome.skipped;
    }
    if (!kDeviceSyncKinds.contains(draft.kind)) {
      return SyncRecordOutcome.skipped;
    }
    final Map<String, Object?> data = sanitizeSyncData(draft.kind, draft.data);
    final DateTime occurredAt = draft.occurredAt.toUtc();
    final DateTime observedAt = _clock().toUtc();
    return _append(
      header: SyncOutboxHeader(
        deviceId: authority.deviceId,
        generation: authority.generation,
        workspace: draft.workspace,
        subject: draft.subject,
        kind: draft.kind,
        scope: draft.scope,
        source: draft.source,
        occurredAt: occurredAt,
        observedAt: observedAt,
        needs: draft.needs,
        data: data,
      ),
      encode: (String changeId) => encodeSyncEnvelope(
        changeId: changeId,
        subject: draft.subject,
        workspace: draft.workspace,
        kind: draft.kind,
        actor: 'owner',
        scope: draft.scope,
        source: draft.source,
        occurred: occurredAt.toIso8601String(),
        observed: observedAt.toIso8601String(),
        needs: draft.needs,
        data: data,
      ),
    );
  }

  static SyncOutboxDraft draftFor({
    required String workspace,
    required String kind,
    required String subject,
    required String actionId,
    required DateTime occurredAt,
    Map<String, Object?> data = const <String, Object?>{},
    List<String> needs = const <String>[],
    String scope = 'private',
    String? source,
  }) {
    return SyncOutboxDraft(
      workspace: workspace,
      subject: subject,
      kind: kind,
      source: source ?? 'action:$actionId',
      occurredAt: occurredAt,
      scope: scope,
      needs: needs,
      data: sanitizeSyncData(kind, data),
    );
  }
}
