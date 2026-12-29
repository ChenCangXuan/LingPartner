import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:uuid/uuid.dart';

import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_link_guard.dart';
import 'partner_link_identity.dart';
import 'partner_link_transport.dart';
import 'partner_result_origin.dart';
import 'partner_work_preview.dart';

part 'partner_work_action_models.dart';

const _prefix = 'lingpartner.work.action.v1 ';
const _timeout = Duration(seconds: 6);
String _hash(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

/// 与查看工作共用已保存的配对地址、Noise IK 握手和工作读取权限。
/// 电脑的本机确认不属于此协议。对端不能选择本机方法、目录或执行人。
final class PartnerWorkActions {
  const PartnerWorkActions(this.preview);

  final PartnerWorkPreview preview;
  PartnerLinkCredential get _credential => preview.credential;

  // 两端渠道名、安装身份顺序不同。用本次共同配对绑定手机保存的请求。
  String get pair => _hash([
    _prefix,
    _credential.sessionId,
    _credential.account,
    _credential.origin,
    [_credential.localDeviceId, _credential.peerDeviceId]..sort(),
    [_credential.localPublicKey, _credential.peerPublicKey]..sort(),
  ]);

  WorkActionRequest create(String text) =>
      _draft(WorkActionKind.create, null, text);
  WorkActionRequest update(WorkPreviewDetail detail, String text) =>
      _draft(WorkActionKind.update, detail, text);
  WorkActionRequest pause(WorkPreviewDetail detail) =>
      _draft(WorkActionKind.pause, detail, null);

  /// 手机主动基于一份已接收成品提出修订，电脑仍须单独审核。
  WorkActionRequest reviseFile({
    required PartnerResultOrigin origin,
    required String digest,
    required String text,
  }) => WorkActionRequest.parse({
    'id': const Uuid().v4(),
    'pair': pair,
    'kind': WorkActionKind.update.name,
    'workId': origin.workId,
    'version': origin.version,
    'rev': origin.rev,
    'text': text,
    'originalDigest': digest,
  });

  WorkActionRequest _draft(
    WorkActionKind kind,
    WorkPreviewDetail? detail,
    String? text,
  ) => WorkActionRequest.parse({
    'id': const Uuid().v4(),
    'pair': pair,
    'kind': kind.name,
    'workId': ?detail?.item.workId,
    'version': ?detail?.version,
    'rev': ?detail?.rev,
    'text': ?text,
  });

  Future<WorkActionReceipt> submit(
    PartnerLinkTransportConnector connector,
    WorkActionRequest request,
  ) => _exchange(connector, request, request.submitFrame());

  Future<WorkActionReceipt> read(
    PartnerLinkTransportConnector connector,
    WorkActionRequest request,
  ) => _exchange(connector, request, request.readFrame());

  /// 同一检查也用于电脑窗口打开提案、确认前与写入事务结束前。
  Future<void> checkCurrent() async {
    final service = preview.service;
    final c = _credential;
    if (c.channel != service.appChannel ||
        !c.scopes.contains(PartnerLinkScope.work)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '未授权查看工作。',
      );
    }
    final current = await service.current(
      account: c.account,
      origin: c.origin,
      accountProvider: preview.accountProvider,
    );
    if (current == null || !current.isSameCredential(c)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '配对已变化，请重新打开。',
      );
    }
    final now = DateTime.now();
    final verdict = await checkPartnerLinkAccess(
      credential: current,
      request: PartnerLinkRequest(
        peerDeviceId: c.peerDeviceId,
        peerIdentityKey: c.peerPublicKey,
        sessionId: c.sessionId,
        account: c.account,
        origin: c.origin,
        scope: PartnerLinkScope.work,
        access: PartnerLinkAccess.read,
        issuedAtMs: now.millisecondsSinceEpoch,
        offline: false,
      ),
      ledger: service.ledgerFor(
        PartnerLinkStorageScope(
          account: c.account,
          origin: c.origin,
          deviceId: c.localDeviceId,
          channel: c.channel,
        ),
      ),
      now: now,
    );
    if (!verdict.allowed) {
      throw PartnerLinkRefusal(
        verdict.code ?? PartnerLinkCode.scopeNotGranted,
        '无法核实工作查看权限。',
      );
    }
  }

  Future<WorkActionReceipt> _exchange(
    PartnerLinkTransportConnector connector,
    WorkActionRequest request,
    String frame,
  ) async {
    if (request.pair != pair) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '请求属于另一次配对。',
      );
    }
    final reply = await _transmit(connector, frame);
    return WorkActionReceipt.parse(reply, request);
  }

  /// 仅供手机交办进度协议使用，不接受其他前缀或超长帧。
  Future<Object?> exchangePhoneWorkProgress(
    PartnerLinkTransportConnector connector,
    String frame,
  ) {
    if (!frame.startsWith(partnerPhoneWorkProgressPrefix) ||
        utf8.encode(frame).length > partnerLinkMaxFrameBytes) {
      partnerLinkInvalid();
    }
    return _transmit(connector, frame);
  }

  Future<Object?> _transmit(
    PartnerLinkTransportConnector connector,
    String frame,
  ) async {
    await checkCurrent();
    return preview.withChannel(connector, (channel) async {
      await checkCurrent();
      await channel.send(frame).timeout(_timeout);
      final reply = await channel.receive(_timeout);
      await checkCurrent();
      return decodePartnerLinkJson(reply);
    });
  }

  /// 在 PartnerWorkPreview.serve 完成握手并解密首帧后调用。
  /// false 交回原列表/详情处理。识别出的坏帧直接拒绝，不尝试其他协议。
  Future<bool> respond(
    PartnerLinkChannel channel,
    String raw,
    Future<WorkActionReceipt> Function(WorkActionFrame) handle,
  ) async {
    if (!raw.startsWith(_prefix)) return false;
    final peer = channel.peerStatic;
    if (!channel.isReady ||
        channel.isClosed ||
        peer == null ||
        partnerLinkEncodeKey(peer) != _credential.peerPublicKey) {
      throw const PartnerLinkRefusal(PartnerLinkCode.peerMismatch, '手机身份未核实。');
    }
    final frame = WorkActionFrame.parse(raw);
    if (frame.request != null && frame.request!.pair != pair) {
      partnerLinkInvalid();
    }
    await checkCurrent();
    final receipt = await handle(frame).timeout(_timeout);
    if (receipt.id != frame.id || receipt.fingerprint != frame.fingerprint) {
      partnerLinkInvalid();
    }
    await checkCurrent();
    await channel.send(jsonEncode(receipt.toJson())).timeout(_timeout);
    return true;
  }
}
