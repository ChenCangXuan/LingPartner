part of 'desktop_phone_actions.dart';

const _phoneWorkProgressTimeout = Duration(seconds: 6);
const _phoneWorkStages = {'open', 'done', 'cancelled'};
const _phoneWorkPhases = {
  'active',
  'waiting',
  'paused',
  'stopping',
  'stopped',
  'cancelling',
  'cancelled',
};
const _phoneWorkGroups = {'decisions', 'risk', 'active', 'waiting', 'history'};

extension on DesktopPhoneActions {
  Future<bool> _handlePhoneWorkProgress(
    PartnerLinkChannel channel,
    String raw,
  ) async {
    if (!raw.startsWith(partnerPhoneWorkProgressPrefix)) return false;
    final peer = channel.peerStatic;
    if (!channel.isReady ||
        channel.isClosed ||
        peer == null ||
        partnerLinkEncodeKey(peer) != _link.preview.credential.peerPublicKey) {
      throw const PartnerLinkRefusal(PartnerLinkCode.peerMismatch, '手机身份未核实。');
    }
    final request = PartnerPhoneWorkProgressRequest.parseFrame(raw);
    if (request.pair != _link.pair) partnerLinkInvalid();
    await _check();
    final rows = <PartnerPhoneWorkStatus>[];
    for (final receipt in request.receipts) {
      if (channel.isClosed) throw LocalRpcError.unavailable;
      rows.add(await _readPhoneWorkProgress(receipt));
      await _check();
    }
    final reply = PartnerPhoneWorkProgressReply.create(request, rows);
    await _check();
    if (channel.isClosed) throw LocalRpcError.unavailable;
    await channel
        .send(jsonEncode(reply.toJson()))
        .timeout(_phoneWorkProgressTimeout);
    return true;
  }

  Future<PartnerPhoneWorkStatus> _readPhoneWorkProgress(
    PartnerPhoneWorkReceiptRef reference,
  ) async {
    final planId = _plans.idFor(reference.requestId);
    final plan = await _plans.store.findPlan(planId);
    if (plan == null) throw LocalRpcError.denied;
    final saved = await _plans.load(plan);
    final request = saved.request;
    if (request.kind != WorkActionKind.create ||
        request.id != reference.requestId ||
        request.fingerprint != reference.fingerprint ||
        request.pair != _link.pair) {
      throw LocalRpcError.denied;
    }
    final receipt = await _plans.result(plan, saved);
    if (receipt.status != WorkActionStatus.applied ||
        receipt.workId != reference.workId) {
      throw LocalRpcError.denied;
    }
    final local = _plans.target(saved);
    if (_plans.reference(local) != reference.workId) {
      throw LocalRpcError.denied;
    }
    final work = await _work.handle(_owner, 'work.read', {'workId': local});
    if (work['found'] != true || work['workId'] != local) {
      throw LocalRpcError.conflict;
    }
    final stage = work['stage'];
    final phase = work['phase'];
    final group = work['group'];
    final version = _phoneWorkPositive(work['version']);
    final rev = _phoneWorkPositive(work['rev']);
    final updatedAt = work['updatedAt'];
    if (stage is! String ||
        !_phoneWorkStages.contains(stage) ||
        phase is! String ||
        !_phoneWorkPhases.contains(phase) ||
        group is! String ||
        !_phoneWorkGroups.contains(group) ||
        updatedAt is! int ||
        updatedAt < 0) {
      throw LocalRpcError.invalidResult;
    }
    final completed = stage == 'done';
    final pending =
        completed &&
        await outbox.hasPendingFor(outbox.originFor(local, version, rev));
    return PartnerPhoneWorkStatus(
      workId: reference.workId,
      title: '',
      phase: completed
          ? PartnerPhoneWorkPhase.completed
          : PartnerPhoneWorkPhase.active,
      rev: rev,
      status: _phoneWorkProgressSummary(
        work,
        stage: stage,
        phase: phase,
        group: group,
      ),
      updatedAt: updatedAt,
      hasPendingResult: pending,
    );
  }
}

int _phoneWorkPositive(Object? raw) {
  if (raw is! int || raw < 1 || raw > 0x7fffffff) {
    throw LocalRpcError.invalidResult;
  }
  return raw;
}

int _phoneWorkCount(RpcValues work, String key) {
  final raw = work[key];
  if (raw is! int || raw < 0 || raw > 0x7fffffff) {
    throw LocalRpcError.invalidResult;
  }
  return raw;
}

String _phoneWorkProgressSummary(
  RpcValues work, {
  required String stage,
  required String phase,
  required String group,
}) {
  final blocked = work['blocked'];
  if (blocked is! bool) throw LocalRpcError.invalidResult;
  final questions = _phoneWorkCount(work, 'questions');
  final pending = _phoneWorkCount(work, 'pendingOperations');
  final missing = _phoneWorkCount(work, 'missing');
  final checking = _phoneWorkCount(work, 'checking');
  final rejected = _phoneWorkCount(work, 'rejected');
  final String label;
  if (stage == 'done') {
    label = '已完成';
  } else if (stage == 'cancelled' || phase == 'cancelled') {
    label = '已取消';
  } else if (phase == 'paused') {
    label = '已暂停';
  } else if (phase == 'stopped') {
    label = '已停止';
  } else if (phase == 'stopping') {
    label = '正在停止';
  } else if (phase == 'cancelling') {
    label = '正在取消';
  } else if (group == 'decisions') {
    label = '等你决定';
  } else if (group == 'risk') {
    label = '需要留意';
  } else if (group == 'waiting') {
    label = '等待中';
  } else {
    label = '进行中';
  }
  final parts = <String>[
    label,
    if (questions > 0) '$questions 个问题待答',
    if (pending > 0) '$pending 项操作待确认',
  ];
  if (stage == 'open' && questions + pending == 0) {
    if (rejected > 0) {
      parts.add('$rejected 项未通过');
    } else if (checking > 0) {
      parts.add('$checking 项待核对');
    } else if (missing > 0) {
      parts.add('还缺 $missing 项材料');
    }
  }
  final summary = parts.join(' · ');
  return blocked ? '$summary · 受阻' : summary;
}
