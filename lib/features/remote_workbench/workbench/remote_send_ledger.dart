/// 远控输入栏的统一动作发送簿：把直发接入 `BoundActionDispatcher`。
///
/// 生产注入真实数据库上的 [BoundActionDispatcher]；纯组件测试没有数据库时
/// 使用同语义的内存簿，保证动作号去重、同号异内容拒绝、明确拒绝可重试与
/// 未知锁定在测试里也是同一套行为。
library;

import '../../../worker/assignment_request_claim.dart'
    show UnconfirmedSubmission;
import '../../../worker/bound_action_dispatcher.dart';
import '../../../worker/delivery_selector.dart' show DeliveryPlacement;

/// 远控发送来源标识：与工作线派活、原生手开会话分开记账。
const String kRemoteComposerSendSource = 'remote-composer';

/// 稳定散列（FNV-1a 64 位，双种子拼 32 位十六进制）。
String stableRemoteHash(String input) {
  String run(String value, String seed) {
    BigInt hash = BigInt.parse(seed);
    final BigInt prime = BigInt.parse('1099511628211');
    final BigInt mask = BigInt.parse('ffffffffffffffff', radix: 16);
    for (final int unit in value.codeUnits) {
      hash = (hash ^ BigInt.from(unit)) & mask;
      hash = (hash * prime) & mask;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  return '${run(input, '14695981039346656037')}'
      '${run('v2:$input', '14695981039346656037')}';
}

/// 草稿版次：同一目标会话里的正文与附件内容指纹。
String remoteDraftRevision({
  required String text,
  required List<String> imageSignatures,
  required List<String> attachmentPaths,
}) {
  final StringBuffer buffer = StringBuffer();
  buffer
    ..write(text)
    ..write('\u0001');
  for (final String image in imageSignatures) {
    buffer
      ..write(image)
      ..write('\u0002');
  }
  buffer.write('\u0001');
  for (final String path in attachmentPaths) {
    buffer
      ..write(path)
      ..write('\u0002');
  }
  return stableRemoteHash(buffer.toString());
}

/// 一次发送意图的稳定动作号：来源身份 + 目标会话 + 草稿版次。
String remoteSendActionId({
  required String hostId,
  required String sessionId,
  required String draftRevision,
  int attemptNonce = 0,
}) {
  final String identity = attemptNonce <= 0
      ? '$hostId\u0000$sessionId\u0000$draftRevision'
      : '$hostId\u0000$sessionId\u0000$draftRevision\u0000$attemptNonce';
  return 'dshp:remote-send:v1:${stableRemoteHash(identity)}';
}

class _MemoryRecord {
  _MemoryRecord({
    required this.actionId,
    required this.fingerprint,
    required this.sessionId,
    required this.source,
    required this.text,
    required this.hostId,
    required this.draftRevision,
    required this.status,
  });

  final String actionId;
  final String fingerprint;
  final String sessionId;
  final String source;
  final String text;
  final String? hostId;
  final String? draftRevision;
  String status;
  String? requestId;
}

/// 远控输入栏使用的发送簿：优先落到统一动作簿，未装配数据库时用内存簿。
class RemoteSendLedger {
  RemoteSendLedger({this.dispatcherProvider});

  final BoundActionDispatcher? Function()? dispatcherProvider;
  final Map<String, _MemoryRecord> _memory = <String, _MemoryRecord>{};

  Future<SubmitResult> submit(
    BoundAction action, {
    required BoundActionSender sender,
  }) async {
    final BoundActionDispatcher? dispatcher = dispatcherProvider?.call();
    if (dispatcher != null) {
      return dispatcher.submit(
        action,
        sender: sender,
        sourceOf: () => action.source ?? kRemoteComposerSendSource,
      );
    }
    return _memorySubmit(action, sender);
  }

  Future<SubmitResult> lookup(String actionId) async {
    final BoundActionDispatcher? dispatcher = dispatcherProvider?.call();
    if (dispatcher != null) return dispatcher.lookup(actionId);
    final _MemoryRecord? record = _memory[actionId];
    if (record == null) {
      return SubmitResult(
        status: SubmitResultStatus.rejected,
        actionId: actionId,
        reason: 'proven-absent',
      );
    }
    return SubmitResult(
      status: _statusOf(record.status),
      actionId: record.actionId,
      requestId: record.requestId,
      reason: record.status == 'unknown' ? 'unknown' : null,
      message: record.status == 'unknown' ? '原动作尚未确认送达，请核对后再继续' : null,
    );
  }

  Future<SubmitResult> settle(
    String actionId, {
    required SubmitResultStatus status,
    String? placement,
  }) async {
    final BoundActionDispatcher? dispatcher = dispatcherProvider?.call();
    if (dispatcher != null) {
      return dispatcher.settle(actionId, status: status, placement: placement);
    }
    final _MemoryRecord? record = _memory[actionId];
    if (record != null &&
        (record.status == 'pending' || record.status == 'unknown') &&
        (status == SubmitResultStatus.started ||
            status == SubmitResultStatus.queued ||
            status == SubmitResultStatus.accepted)) {
      record.status = status.name;
      record.requestId = actionId;
    }
    return lookup(actionId);
  }

  Future<List<BoundActionOpenRecord>> openActions({
    required String source,
    String? hostId,
  }) async {
    final BoundActionDispatcher? dispatcher = dispatcherProvider?.call();
    if (dispatcher != null) {
      return dispatcher.openActions(source: source, hostId: hostId);
    }
    return <BoundActionOpenRecord>[
      for (final _MemoryRecord record in _memory.values)
        if (record.source == source &&
            (hostId == null || hostId.isEmpty || record.hostId == hostId) &&
            (record.status == 'unknown' || record.status == 'pending'))
          BoundActionOpenRecord(
            actionId: record.actionId,
            sessionId: record.sessionId,
            status: record.status,
            source: record.source,
            text: record.text,
            hostId: record.hostId,
            draftRevision: record.draftRevision,
          ),
    ];
  }

  Future<SubmitResult> _memorySubmit(
    BoundAction action,
    BoundActionSender sender,
  ) async {
    final String actionId = action.actionId.trim();
    final String source = action.source ?? kRemoteComposerSendSource;
    if (actionId.isEmpty ||
        action.sessionId.trim().isEmpty ||
        action.text.trim().isEmpty) {
      return SubmitResult(
        status: SubmitResultStatus.rejected,
        actionId: actionId,
        reason: 'bad_argument',
        message: '发送身份、目标会话或正文不能为空',
      );
    }
    if (action.mode != 'queue' && action.mode != 'steer') {
      return SubmitResult(
        status: SubmitResultStatus.rejected,
        actionId: actionId,
        reason: 'bad_argument',
        message: '不支持的投递方式：${action.mode}',
      );
    }
    final _MemoryRecord? existing = _memory[actionId];
    if (existing != null) {
      if (existing.fingerprint != action.fingerprint) {
        return SubmitResult(
          status: SubmitResultStatus.rejected,
          actionId: actionId,
          reason: 'conflicting-action',
          duplicate: true,
          conflict: true,
          message: '同一动作不能携带不同内容重发',
        );
      }
      if (existing.status == 'rejected') {
        existing.status = 'pending';
      } else {
        final SubmitResultStatus replayStatus = _statusOf(existing.status);
        return SubmitResult(
          status: replayStatus == SubmitResultStatus.rejected
              ? SubmitResultStatus.unknown
              : replayStatus,
          actionId: actionId,
          requestId: existing.requestId,
          duplicate: true,
          reason: replayStatus == SubmitResultStatus.unknown ? 'unknown' : null,
          message: replayStatus == SubmitResultStatus.unknown
              ? '原动作尚未确认送达，请核对后再继续'
              : null,
        );
      }
    } else {
      _memory[actionId] = _MemoryRecord(
        actionId: actionId,
        fingerprint: action.fingerprint,
        sessionId: action.sessionId,
        source: source,
        text: action.text,
        hostId: action.hostId,
        draftRevision: action.draftRevision,
        status: 'pending',
      );
    }
    final _MemoryRecord record = _memory[actionId]!;
    try {
      final DeliveryPlacement placement = await sender(action);
      final SubmitResultStatus status = switch (placement) {
        DeliveryPlacement.nextStep ||
        DeliveryPlacement.claimed => SubmitResultStatus.started,
        DeliveryPlacement.nextTurn => SubmitResultStatus.queued,
        DeliveryPlacement.absent ||
        DeliveryPlacement.unknown => SubmitResultStatus.unknown,
      };
      record.status = status.name;
      record.requestId = actionId;
      return SubmitResult(
        status: status,
        actionId: actionId,
        requestId: actionId,
        reason: status == SubmitResultStatus.unknown ? placement.wire : null,
        message: status == SubmitResultStatus.unknown
            ? '尚未确认送达，原动作已锁定，请核对后再继续'
            : null,
      );
    } on BoundActionRejectedException catch (error) {
      record.status = 'rejected';
      return SubmitResult(
        status: SubmitResultStatus.rejected,
        actionId: actionId,
        reason: error.reason.isEmpty ? error.runtimeType.toString() : error.reason,
        retryable: true,
        message: '明确拒绝或证实未送达，请保留原文纠正后再发',
      );
    } on UnconfirmedSubmission {
      record.status = 'unknown';
      return SubmitResult(
        status: SubmitResultStatus.unknown,
        actionId: actionId,
        reason: 'unconfirmed',
        message: '尚未确认送达，原动作已锁定，请核对后再继续',
      );
    } catch (error) {
      record.status = 'unknown';
      return SubmitResult(
        status: SubmitResultStatus.unknown,
        actionId: actionId,
        reason: error.runtimeType.toString(),
        message: '尚未确认送达，原动作已锁定，请核对后再继续',
      );
    }
  }

  static SubmitResultStatus _statusOf(String status) {
    return switch (status) {
      'queued' => SubmitResultStatus.queued,
      'started' => SubmitResultStatus.started,
      'accepted' => SubmitResultStatus.accepted,
      'rejected' => SubmitResultStatus.rejected,
      'pending' || 'unknown' => SubmitResultStatus.unknown,
      _ => SubmitResultStatus.unknown,
    };
  }
}
