import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart' show RemoteTransportMode;

import 'partner_link_base.dart';
import 'partner_connection_pool.dart';
import 'partner_link_channel.dart';
import 'partner_link_identity.dart';
import 'partner_link_transport.dart';

/// 一次直连成功不代表这条链路经过测速。路径按实际协商结果记录。
enum PartnerWorkPath { privateTcp, lan, p2p, turn, relay, unmeasured }

/// 已按本次配对核实的在线对端。建立流不会自动获得任何操作权限。
abstract interface class PartnerWorkPeer {
  Future<PartnerLinkTransport> open();
  RemoteTransportMode? get mode;
}

/// 每次请求只选一条路径。直连失败可在请求发出前改用已验证的在线对端，
/// 一旦进入业务帧，断线或拒绝都原样返回，不在另一条路上重发。
final class PartnerWorkRoute {
  PartnerWorkRoute({
    required this.resolve,
    this.observed,
    this.onlineReady,
    this.pool,
    this.allowRemoteReuse,
    this.hasRemoteAccount,
    this.directWait = const Duration(milliseconds: 900),
    this.negotiationWait = const Duration(seconds: 55),
  });

  final Future<PartnerWorkPeer?> Function(PartnerLinkCredential pairing)
  resolve;
  final void Function(PartnerLinkCredential pairing, PartnerWorkPath mode)?
  observed;
  // 只在同一配对的在线通道已经建立或当前只有蜂窝网络时跳过私网探测。
  final bool Function(PartnerLinkCredential)? onlineReady;
  final bool Function()? hasRemoteAccount;
  final PartnerConnectionPool? pool;
  final bool Function()? allowRemoteReuse;
  final Duration directWait;
  // The two ICE stages and fallback are separate from a business frame's timeout.
  final Duration negotiationWait;
  ({String session, String device, PartnerWorkPath path})? _last;

  String? lastConnection(PartnerLinkCredential pairing) {
    final last = _last;
    if (last == null ||
        last.session != pairing.sessionId ||
        last.device != pairing.peerDeviceId) {
      return null;
    }
    return switch (last.path) {
      PartnerWorkPath.privateTcp || PartnerWorkPath.lan => '上次通过局域网直连',
      PartnerWorkPath.p2p => '上次通过点对点直连',
      PartnerWorkPath.turn => '上次通过 TURN 中转',
      PartnerWorkPath.relay => '上次通过服务器中继',
      PartnerWorkPath.unmeasured => '上次已连通，路径未测得',
    };
  }

  static const _unavailable = PartnerLinkRefusal(
    PartnerLinkCode.unavailable,
    '没有可用的电脑连接，请检查配对与电脑状态。',
  );

  Future<({PartnerLinkTransport transport, PartnerWorkPeer? peer})> connect(
    PartnerLinkCredential pairing,
    PartnerLinkEndpoint? endpoint,
    PartnerLinkTransportConnector local,
    Duration timeout,
  ) async {
    if (endpoint != null &&
        PartnerLinkEndpoint.tryParse(endpoint.toJson()) == null) {
      partnerLinkInvalid();
    }
    final preferRemote = onlineReady?.call(pairing) == true;
    if (endpoint != null && !preferRemote) {
      try {
        // 已有私网地址无需先等在线账号恢复，只有在发业务帧之前才可换路。
        final transport = await local.connect(
          endpoint,
          timeout: hasRemoteAccount?.call() == false || timeout < directWait
              ? timeout
              : directWait,
        );
        return (transport: transport, peer: null);
      } on PartnerLinkRefusal catch (error) {
        if (error.code != PartnerLinkCode.unavailable) rethrow;
      } on TimeoutException {
        if (hasRemoteAccount?.call() == false) throw _unavailable;
      }
    }
    PartnerWorkPeer? peer;
    try {
      peer = await resolve(pairing).timeout(timeout);
    } on PartnerLinkRefusal {
      rethrow;
    } on Object {
      throw _unavailable;
    }
    if (peer == null) {
      if (preferRemote && endpoint != null) {
        final transport = await local.connect(endpoint, timeout: timeout);
        return (transport: transport, peer: null);
      }
      throw _unavailable;
    }
    var expired = false;
    final transport = await peer
        .open()
        .then((stream) async {
          if (expired) await stream.close();
          return stream;
        })
        .timeout(
          negotiationWait,
          onTimeout: () {
            expired = true;
            throw const PartnerLinkRefusal(
              PartnerLinkCode.unavailable,
              '连接电脑超时，未发送请求。',
            );
          },
        );
    return (transport: transport, peer: peer);
  }

  static PartnerWorkPath measuredPath(PartnerWorkPeer? peer) =>
      switch (peer?.mode) {
        null =>
          peer == null
              ? PartnerWorkPath.privateTcp
              : PartnerWorkPath.unmeasured,
        RemoteTransportMode.lan => PartnerWorkPath.lan,
        RemoteTransportMode.p2p => PartnerWorkPath.p2p,
        RemoteTransportMode.turn => PartnerWorkPath.turn,
        RemoteTransportMode.relay => PartnerWorkPath.relay,
      };
  void connected(PartnerLinkCredential pairing, PartnerWorkPeer? peer) {
    final path = measuredPath(peer);
    _last = (
      session: pairing.sessionId,
      device: pairing.peerDeviceId,
      path: path,
    );
    observed?.call(pairing, path);
  }
}
