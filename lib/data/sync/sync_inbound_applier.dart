/// 入站变化的落地端口。
///
/// 链路层只负责按设备、代次与可见范围有序推进，不认识具体业务；
/// 具体业务由各自的数据服务实现这个端口。
library;

import 'sync_change_models.dart';

/// 一条入站变化的落地结果。
enum SyncApplyOutcome {
  /// 已写入本地。
  applied,

  /// 本地已是同一结果，不重复写。
  idempotent,

  /// 两端各有不同结果，保留两份等待本人处理。
  conflict,

  /// 明确不写（对象不存在、已退休、未知色等）。
  rejected,

  /// 本端暂不认识这条变化，暂停它与后续依赖，不确认。
  blocked,
}

/// 待落地的一条入站变化。
final class SyncApplyRequest {
  const SyncApplyRequest({
    required this.workspace,
    required this.sourceDevice,
    required this.generation,
    required this.seq,
    required this.changeId,
    required this.kind,
    required this.subject,
    required this.envelopeJson,
    required this.bodyDigest,
  });

  final String workspace;
  final String sourceDevice;
  final int generation;
  final int seq;
  final String changeId;
  final String kind;
  final String subject;
  final String envelopeJson;
  final String bodyDigest;
}

/// 落地结果连同两份候选正文。
final class SyncApplyResult {
  const SyncApplyResult(
    this.outcome, {
    this.localJson,
    this.remoteJson,
    this.detail,
  });

  final SyncApplyOutcome outcome;

  /// 本端当前结果，冲突时与 [remoteJson] 一起留档。
  final String? localJson;

  /// 对端送来的结果。
  final String? remoteJson;

  /// 冲突或拒绝的稳定原因，写入冲突台账。
  final String? detail;
}

/// 入站落地端口。
abstract interface class SyncInboundApplier {
  /// 本端当前可处理的变化类型。
  Set<String> get supportedKinds;

  /// 在授权仍然有效的前提下落地一条变化。
  ///
  /// [authority] 与 [grant] 在落库事务里重新读取。实现必须凭它们核对
  /// 「这台设备能不能把这种变化写进这个范围」，只配对读权限的对端一律不写，
  /// 不得采信信封里的署名。实现也不得按设备时钟在两份结果之间挑选。
  Future<SyncApplyResult> apply(
    SyncApplyRequest request, {
    required SyncAuthority authority,
    required SyncPeerGrant grant,
  });
}

/// 入站落地结果是否已有定论，可以推进确认位置。
bool syncOutcomeDecided(SyncApplyOutcome outcome) =>
    outcome != SyncApplyOutcome.blocked;
