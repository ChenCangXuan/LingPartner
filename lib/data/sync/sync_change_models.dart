/// 两端应用数据同步的本地值类型（计划 22 第一条真实业务变更：负责人头像选色）。
///
/// 范围限定：只描述本机记录与游标，不联网、不存凭据、不做设备发现。
/// 身份与代次只能来自已验证的授权端口，不得由消息内容或调用参数提供。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

/// 可见范围拆出的账户与伙伴。
final class SyncScopePair {
  const SyncScopePair(this.account, this.persona);

  final String account;
  final String persona;

  @override
  bool operator ==(Object other) =>
      other is SyncScopePair &&
      other.account == account &&
      other.persona == persona;

  @override
  int get hashCode => Object.hash(account, persona);
}

/// 可见范围键：把账户与伙伴拼成稳定、可逆的一串，用于分流与确认。
abstract final class SyncWorkspace {
  static String keyFor(String account, String persona) =>
      jsonEncode(<String>[account, persona]);

  static SyncScopePair? parse(String key) {
    try {
      final Object? decoded = jsonDecode(key);
      if (decoded is! List || decoded.length != 2) return null;
      final Object? account = decoded[0];
      final Object? persona = decoded[1];
      if (account is! String || persona is! String) return null;
      if (account.trim().isEmpty || persona.trim().isEmpty) return null;
      return SyncScopePair(account, persona);
    } on FormatException {
      return null;
    }
  }
}

/// 变化编号的组成。
final class SyncChangeIdParts {
  const SyncChangeIdParts({
    required this.deviceId,
    required this.generation,
    required this.seq,
  });

  final String deviceId;
  final int generation;
  final int seq;
}

String syncChangeId(String deviceId, int generation, int seq) =>
    '$deviceId:$generation:$seq';

/// 解析变化编号。设备身份本身可能含冒号，末两段固定为代次与序号。
SyncChangeIdParts? parseSyncChangeId(String id) {
  final List<String> parts = id.split(':');
  if (parts.length < 3) return null;
  final int? generation = int.tryParse(parts[parts.length - 2]);
  final int? seq = int.tryParse(parts[parts.length - 1]);
  final String deviceId = parts.sublist(0, parts.length - 2).join(':');
  if (generation == null || seq == null) return null;
  if (deviceId.trim().isEmpty || generation < 1 || seq < 1) return null;
  return SyncChangeIdParts(
    deviceId: deviceId,
    generation: generation,
    seq: seq,
  );
}

/// 登记待送变化的结果。
enum SyncRecordOutcome {
  /// 已按序登记一条待送变化。
  recorded,

  /// 同一来源编号已有同内容记录，直接复用。
  reused,

  /// 同一来源编号已有异内容记录，隔离到冲突表，不进有序流。
  isolated,

  /// 未配置或无权进入跨端流程，不登记。
  skipped,
}

/// 入站记录的分流结果。
enum SyncStageOutcome { staged, reused, isolated, overflow }

/// 对端确认的处理结果。
enum SyncAckOutcome {
  accepted,
  refusedUnknownStream,
  refusedRegress,
  refusedUnsent,
  refusedGap,
}

/// 出站记录的表头（不含编号，编号由台账按序分配）。
final class SyncOutboxHeader {
  const SyncOutboxHeader({
    required this.deviceId,
    required this.generation,
    required this.workspace,
    required this.subject,
    required this.kind,
    required this.scope,
    required this.source,
    required this.occurredAt,
    required this.observedAt,
    this.needs = const <String>[],
    this.data = const <String, Object?>{},
  });

  final String deviceId;
  final int generation;
  final String workspace;
  final String subject;
  final String kind;
  final String scope;
  final String source;
  final DateTime occurredAt;
  final DateTime observedAt;
  final List<String> needs;
  final Map<String, Object?> data;
}

/// 编码后的信封正文与内容摘要。
final class SyncPayload {
  const SyncPayload({
    required this.json,
    required this.bodyDigest,
    required this.bodyBytes,
  });

  final String json;
  final String bodyDigest;
  final int bodyBytes;
}

typedef SyncPayloadEncoder = SyncPayload Function(String changeId);

/// 业务侧给出的待送变化草稿。
final class SyncOutboxDraft {
  const SyncOutboxDraft({
    required this.workspace,
    required this.subject,
    required this.kind,
    required this.source,
    required this.occurredAt,
    this.scope = 'private',
    this.needs = const <String>[],
    this.data = const <String, Object?>{},
  });

  final String workspace;
  final String subject;
  final String kind;
  final String source;
  final DateTime occurredAt;
  final String scope;
  final List<String> needs;
  final Map<String, Object?> data;
}

/// 业务写入在同一个事务里登记待送变化的端口。
///
/// [prepare] 必须在业务事务之外调用：它建表，不允许在写事务里做。
/// [withoutOutbound] 圈住入站落地：期间的本地写入不再登记待送变化，
/// 避免收到的记录被原样重发回对端。
abstract interface class SyncOutboxRecorder {
  Future<void> prepare();

  Future<T> withoutOutbound<T>(Future<T> Function() action);

  Future<SyncRecordOutcome> record(SyncOutboxDraft draft);
}

/// 一条待送变化。
final class SyncOutboxEntry {
  const SyncOutboxEntry({
    required this.seq,
    required this.changeId,
    required this.deviceId,
    required this.generation,
    required this.workspace,
    required this.subject,
    required this.kind,
    required this.source,
    required this.payloadJson,
    required this.bodyDigest,
    required this.bodyBytes,
    required this.occurredAt,
    required this.observedAt,
  });

  final int seq;
  final String changeId;
  final String deviceId;
  final int generation;
  final String workspace;
  final String subject;
  final String kind;
  final String source;
  final String payloadJson;
  final String bodyDigest;
  final int bodyBytes;
  final DateTime occurredAt;
  final DateTime observedAt;

  static SyncOutboxEntry? fromRow(QueryRow row) {
    final Object? seq = row.data['seq'];
    final Object? changeId = row.data['change_id'];
    final Object? deviceId = row.data['device_id'];
    final Object? generation = row.data['generation'];
    final Object? workspace = row.data['workspace'];
    final Object? subject = row.data['subject'];
    final Object? kind = row.data['kind'];
    final Object? source = row.data['source'];
    final Object? payload = row.data['payload_json'];
    final Object? digest = row.data['body_digest'];
    final Object? bytes = row.data['body_bytes'];
    final Object? occurred = row.data['occurred_at'];
    final Object? observed = row.data['observed_at'];
    if (seq is! int ||
        changeId is! String ||
        deviceId is! String ||
        generation is! int ||
        workspace is! String ||
        subject is! String ||
        kind is! String ||
        source is! String ||
        payload is! String ||
        digest is! String ||
        bytes is! int ||
        occurred is! int ||
        observed is! int) {
      return null;
    }
    return SyncOutboxEntry(
      seq: seq,
      changeId: changeId,
      deviceId: deviceId,
      generation: generation,
      workspace: workspace,
      subject: subject,
      kind: kind,
      source: source,
      payloadJson: payload,
      bodyDigest: digest,
      bodyBytes: bytes,
      occurredAt: DateTime.fromMicrosecondsSinceEpoch(occurred, isUtc: true),
      observedAt: DateTime.fromMicrosecondsSinceEpoch(observed, isUtc: true),
    );
  }
}

/// 一条入站记录。
final class SyncInboxEntry {
  const SyncInboxEntry({
    required this.rowId,
    required this.seq,
    required this.changeId,
    required this.kind,
    required this.subject,
    required this.bodyDigest,
    required this.payloadJson,
    required this.state,
    required this.detail,
  });

  final int rowId;
  final int seq;
  final String changeId;
  final String kind;
  final String subject;
  final String bodyDigest;
  final String payloadJson;
  final String state;
  final String? detail;
}

/// 对端在本范围内的送达与确认位置。
final class SyncPeerCursor {
  const SyncPeerCursor({required this.sentSeq, required this.ackedSeq});

  final int sentSeq;
  final int ackedSeq;
}

/// 保留两份、等待本人处理的冲突。
final class SyncConflictEntry {
  const SyncConflictEntry({
    required this.rowId,
    required this.workspace,
    required this.subject,
    required this.kind,
    required this.changeId,
    required this.origin,
    required this.localJson,
    required this.remoteJson,
    required this.detail,
    required this.createdAt,
  });

  final int rowId;
  final String workspace;
  final String subject;
  final String kind;
  final String changeId;
  final String origin;
  final String localJson;
  final String remoteJson;
  final String? detail;
  final DateTime createdAt;

  static SyncConflictEntry? fromRow(QueryRow row) {
    final Object? rowId = row.data['row_id'];
    final Object? workspace = row.data['workspace'];
    final Object? subject = row.data['subject'];
    final Object? kind = row.data['kind'];
    final Object? changeId = row.data['change_id'];
    final Object? origin = row.data['origin'];
    final Object? local = row.data['local_json'];
    final Object? remote = row.data['remote_json'];
    final Object? detail = row.data['detail'];
    final Object? created = row.data['created_at'];
    if (rowId is! int ||
        workspace is! String ||
        subject is! String ||
        kind is! String ||
        changeId is! String ||
        origin is! String ||
        local is! String ||
        remote is! String ||
        created is! int) {
      return null;
    }
    return SyncConflictEntry(
      rowId: rowId,
      workspace: workspace,
      subject: subject,
      kind: kind,
      changeId: changeId,
      origin: origin,
      localJson: local,
      remoteJson: remote,
      detail: detail is String ? detail : null,
      createdAt: DateTime.fromMicrosecondsSinceEpoch(created, isUtc: true),
    );
  }
}

/// 已验证的对端授权。
///
/// 读与写分开给：只配对读权限的设备不能改本端任何东西。写入授权必须同时
/// 明确三件事——哪台设备（[deviceId] 与 [generation]）、哪些范围
/// （[writableWorkspaces]）、哪些变化类型（[inboundKinds]）。三项都不设默认值，
/// 缺一项就是没有授权。
///
/// [generation] 是本端授权端口记录的该对端代次，不接受对端自报；设备重装后
/// 代次变化，旧代次的连接与旧游标一律作废。
final class SyncPeerGrant {
  const SyncPeerGrant({
    required this.deviceId,
    required this.generation,
    required this.readableWorkspaces,
    required this.writableWorkspaces,
    required this.inboundKinds,
  });

  final String deviceId;
  final int generation;

  /// 本端可以把这些范围的变化送给该对端。
  final Set<String> readableWorkspaces;

  /// 该对端可以把变化写进本端的这些范围。
  final Set<String> writableWorkspaces;

  /// 该对端可以写入的变化类型。
  final Set<String> inboundKinds;

  bool canRead(String workspace) => readableWorkspaces.contains(workspace);

  bool canWrite(String workspace, String kind) =>
      writableWorkspaces.contains(workspace) && inboundKinds.contains(kind);
}

/// 已验证的本端安装身份、代次与对端授权。
///
/// 只能由 [SyncAuthorityPort] 给出。撤权后 [revoked] 为真，本端立即停止
/// 新交付并拒收旧连接。
final class SyncAuthority {
  const SyncAuthority({
    required this.deviceId,
    required this.generation,
    required this.sessionId,
    required this.peers,
    this.revoked = false,
  });

  final String deviceId;
  final int generation;
  final String sessionId;
  final Map<String, SyncPeerGrant> peers;
  final bool revoked;

  bool get isUsable =>
      !revoked &&
      deviceId.trim().isNotEmpty &&
      generation > 0 &&
      sessionId.trim().isNotEmpty;

  SyncPeerGrant? grantFor(String peerDeviceId) {
    if (!isUsable) return null;
    return peers[peerDeviceId];
  }
}

/// 已验证身份与授权的读取端口。
///
/// 生产实现必须落在真实配对与系统密钥存储上；本批不实现配对，也不得用
/// 消息内容或调用参数伪造。
abstract interface class SyncAuthorityPort {
  Future<SyncAuthority?> read();
}
