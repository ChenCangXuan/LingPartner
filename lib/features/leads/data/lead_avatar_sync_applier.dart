/// 负责人头像选色的入站落地（计划 22 第一条真实业务变更）。
///
/// 规则：
/// * 未知色键不写入，直接拒绝并留档；
/// * 本地已是同一颜色时幂等，不抬版本号、不再登记待送变化；
/// * 本地色号版本与变化所基于的版本不一致，说明两端在离线期间各改了一次，
///   保留两份等待本人处理，不按设备时钟挑选；
/// * 落地期间压住出站登记，收到后不回环重发。
library;

import 'dart:convert';

import '../../../data/sync/sync_change_models.dart';
import '../../../data/sync/sync_inbound_applier.dart';
import '../domain/lead_models.dart';
import '../domain/lead_palette.dart';
import 'partner_lead_registry.dart';

/// 头像选色的入站落地器。
final class LeadAvatarSyncApplier implements SyncInboundApplier {
  LeadAvatarSyncApplier(this._registry);

  final PartnerLeadRegistry _registry;

  @override
  Set<String> get supportedKinds => const <String>{'lead.avatar.changed'};

  @override
  Future<SyncApplyResult> apply(
    SyncApplyRequest request, {
    required SyncAuthority authority,
    required SyncPeerGrant grant,
  }) async {
    if (request.kind != 'lead.avatar.changed') {
      return const SyncApplyResult(SyncApplyOutcome.blocked);
    }
    // 只配对读权限、或授权范围不含本范围与本变化类型的对端不能改本端颜色。
    // 授权来自落库事务里重新读取的端口，不采信信封里的署名。
    if (!authority.isUsable ||
        grant.deviceId != request.sourceDevice ||
        grant.generation != request.generation ||
        !grant.canWrite(request.workspace, request.kind)) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final SyncScopePair? scope = SyncWorkspace.parse(request.workspace);
    if (scope == null) return const SyncApplyResult(SyncApplyOutcome.rejected);
    Object? decoded;
    try {
      decoded = jsonDecode(request.envelopeJson);
    } on FormatException {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    if (decoded is! Map) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final Object? rawData = decoded['data'];
    if (rawData is! Map) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final String paletteKey = '${rawData['paletteKey'] ?? ''}'.trim();
    if (!LeadPaletteCatalog.contains(paletteKey)) {
      // 未知色键不写入本机。
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final int? baseRev = _int(rawData['baseAvatarRev']);
    final int? nextRev = _int(rawData['avatarRev']);
    if (baseRev == null || nextRev == null || nextRev <= baseRev) {
      return const SyncApplyResult(SyncApplyOutcome.rejected);
    }
    final LeadScope leadScope = LeadScope(
      account: scope.account,
      persona: scope.persona,
    );
    return _registry.applyInbound<SyncApplyResult>(() async {
      final Lead? current = await _registry.readLead(
        leadScope,
        request.subject,
      );
      if (current == null || current.isRetired) {
        return const SyncApplyResult(SyncApplyOutcome.rejected);
      }
      if (current.avatarKey == paletteKey) {
        // 两端同色：无论版本号是否对齐都幂等，不重复写。
        return SyncApplyResult(
          SyncApplyOutcome.idempotent,
          localJson: _describe(current),
          remoteJson: request.envelopeJson,
        );
      }
      if (current.avatarRev != baseRev) {
        // 两端基于同一版本各改一次：保留两份，等本人处理。
        return SyncApplyResult(
          SyncApplyOutcome.conflict,
          localJson: _describe(current),
          remoteJson: request.envelopeJson,
        );
      }
      final LeadCommandResult result = await _registry.setLeadAvatar(
        leadScope,
        leadId: request.subject,
        actionId: 'sync:${request.changeId}',
        expectedAvatarRev: baseRev,
        paletteKey: paletteKey,
      );
      switch (result.status) {
        case LeadCommandStatus.applied:
          return SyncApplyResult(
            SyncApplyOutcome.applied,
            localJson: result.lead == null ? null : _describe(result.lead!),
            remoteJson: request.envelopeJson,
          );
        case LeadCommandStatus.duplicate:
          return SyncApplyResult(
            SyncApplyOutcome.idempotent,
            localJson: result.lead == null ? null : _describe(result.lead!),
            remoteJson: request.envelopeJson,
          );
        case LeadCommandStatus.stale:
          return SyncApplyResult(
            SyncApplyOutcome.conflict,
            localJson: result.lead == null ? null : _describe(result.lead!),
            remoteJson: request.envelopeJson,
          );
        case LeadCommandStatus.conflict:
        case LeadCommandStatus.denied:
          return const SyncApplyResult(SyncApplyOutcome.rejected);
      }
    });
  }

  static String _describe(Lead lead) => jsonEncode(<String, Object?>{
    'leadId': lead.id,
    'avatarKey': lead.avatarKey,
    'avatarRev': lead.avatarRev,
    'avatarSource': lead.avatarSource.wireValue,
  });

  static int? _int(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite) return raw.toInt();
    return null;
  }
}
