/// 负责人头像选色的待送登记（计划 22 第一条真实业务变更）。
///
/// 只在业务写入的同一个事务里登记待送变化：
/// * 未配置授权或该范围无权时返回 [SyncRecordOutcome.skipped]，不进跨端流程；
/// * 登记失败时抛出，由调用方回滚整个事务，不会留下「改了本地没记账」；
/// * 身份与代次只来自 [SyncAuthorityPort]，调用参数与消息内容不得伪造。
library;

import 'dart:async';

import 'sync_change_models.dart';
import 'sync_envelope.dart';

/// 头像选色变化的事件名。
const String kLeadAvatarChangedKind = 'lead.avatar.changed';

/// 头像选色的待送登记器。
///
/// [observedAt] 只影响登记时间与信封里的观察时间，不进入内容摘要；
/// 缺省时取登记当时的时钟。
final class LeadAvatarSyncRecorder implements SyncOutboxRecorder {
  LeadAvatarSyncRecorder({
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
    // 按异步上下文压住出站登记，不影响同一时刻其他入口的本地写入。
    return runZoned<Future<T>>(
      action,
      zoneValues: <Object?, Object?>{_suppressKey: true},
    );
  }

  bool get _suppressed => Zone.current[_suppressKey] == true;

  @override
  Future<SyncRecordOutcome> record(SyncOutboxDraft draft) async {
    // 入站落地期间不再登记待送变化，避免收到的记录被原样送回对端。
    if (_suppressed) return SyncRecordOutcome.skipped;
    final SyncAuthority? authority = await _authority.read();
    if (authority == null || !authority.isUsable) {
      return SyncRecordOutcome.skipped;
    }
    final SyncScopePair? scope = SyncWorkspace.parse(draft.workspace);
    if (scope == null) return SyncRecordOutcome.skipped;
    final String deviceId = authority.deviceId;
    final int generation = authority.generation;
    final DateTime occurredAt = draft.occurredAt.toUtc();
    final String occurred = occurredAt.toIso8601String();
    final DateTime observedAt = _clock().toUtc();
    return _append(
      header: SyncOutboxHeader(
        deviceId: deviceId,
        generation: generation,
        workspace: draft.workspace,
        subject: draft.subject,
        kind: draft.kind,
        scope: draft.scope,
        source: draft.source,
        occurredAt: occurredAt,
        observedAt: observedAt,
        needs: draft.needs,
        data: draft.data,
      ),
      encode: (String changeId) => encodeSyncEnvelope(
        changeId: changeId,
        subject: draft.subject,
        workspace: draft.workspace,
        kind: draft.kind,
        actor: 'owner',
        scope: draft.scope,
        source: draft.source,
        occurred: occurred,
        observed: observedAt.toIso8601String(),
        needs: draft.needs,
        data: draft.data,
      ),
    );
  }

  /// 组装头像选色的待送草稿。
  ///
  /// [baseAvatarRev] 是这条变化基于的色号版本；对端据此判断是否同一版本上的
  /// 并发改色。
  static SyncOutboxDraft draftFor({
    required String account,
    required String persona,
    required String leadId,
    required String actionId,
    required int baseAvatarRev,
    required int nextAvatarRev,
    required String paletteKey,
    required DateTime occurredAt,
  }) {
    return SyncOutboxDraft(
      workspace: SyncWorkspace.keyFor(account, persona),
      subject: leadId,
      kind: kLeadAvatarChangedKind,
      source: 'action:$actionId',
      occurredAt: occurredAt,
      scope: 'private',
      data: <String, Object?>{
        'baseAvatarRev': baseAvatarRev,
        'avatarRev': nextAvatarRev,
        'paletteKey': paletteKey,
      },
    );
  }
}
