import 'dart:async';

import '../remote/partner_link/partner_link_base.dart';
import '../remote/partner_link/partner_link_channel.dart';
import '../remote/partner_link/partner_link_identity.dart';
import '../remote/partner_link/partner_link_service.dart';
import '../remote/partner_link/partner_link_transport.dart';
import '../remote/partner_link/partner_work_preview.dart';
import 'local_rpc.dart';
import 'companion/desktop_phone_actions.dart';
import 'desktop_work_preview.dart';

export 'desktop_work_preview.dart' show desktopWorkSummary;

/// An authenticated desktop account can accept work even if its old private
/// address is no longer assigned. Pairing and per-method checks still apply.
abstract interface class PartnerWorkIngress {
  Stream<PartnerLinkTransport> get connections;
  bool get listening;
  Future<void> close();
}

/// Only the background owner can project the existing local work board.
/// A phone cannot supply an RPC method or choose the account or directory.
final class DesktopWorkShare {
  DesktopWorkShare(
    this.service,
    this.read, {
    this.onConnect,
    this.listenRemote,
  });
  final Future<PartnerWorkIngress?> Function(PartnerLinkCredential pairing)?
  listenRemote;
  PartnerWorkIngress? _remote;
  bool _remoteStarting = false;
  final DesktopPhoneActions Function(PartnerWorkPreview)? onConnect;
  DesktopPhoneActions? _inbox;
  final PartnerLinkService service;
  final Future<RpcValues> Function() read;
  PartnerWorkListener? _listener;
  PartnerLinkCredential? _credential;
  int _generation = 0;
  // 每个握手、只读请求及传输均独立。写操作进入业务层后按对应资源串行。
  final _channels = <PartnerLinkChannel>{};
  Future<void> _boardReads = Future<void>.value();

  // 旧版列表和详情共用一次性工作快照，沿用它的顺序读取与撤销语义。
  // 新版会话、目录、配对和心跳不排在这个队列里。
  Future<RpcValues> _board(int generation, PartnerLinkChannel channel) {
    final result = _boardReads.then((_) {
      if (generation != _generation || channel.isClosed) partnerLinkInvalid();
      return read();
    });
    _boardReads = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void>? _opening;

  bool get available => _listener != null || _remote?.listening == true;
  bool get remoteAvailable => _remote?.listening == true;

  Future<void> resume(
    PartnerLinkCredential credential, {
    PartnerLinkEndpoint? endpoint,
  }) async {
    if (!credential.scopes.contains(PartnerLinkScope.work)) {
      await close();
      return;
    }
    final opening = _opening;
    if (opening != null) {
      final generation = _generation;
      await opening;
      if (generation != _generation) {
        return;
      }
    }
    if (_credential?.isSameCredential(credential) == true) {
      if (_remoteStarting || _remote != null) {
        return;
      }
      if (_listener != null) {
        final remote = listenRemote;
        if (remote != null) {
          unawaited(
            _listenPeer(
              remote,
              _generation,
              PartnerWorkPreview(service, credential),
            ),
          );
        }
        return;
      }
    }
    final task = _open(credential, endpoint);
    _opening = task;
    try {
      await task;
    } finally {
      if (identical(_opening, task)) {
        _opening = null;
      }
    }
  }

  Future<void> _open(
    PartnerLinkCredential credential,
    PartnerLinkEndpoint? endpoint,
  ) async {
    final generation = ++_generation;
    await _release();
    if (generation != _generation) {
      return;
    }
    try {
      final preview = PartnerWorkPreview(service, credential);
      if (endpoint != null) {
        await preview.remember(endpoint);
      }
      final target = await preview.address();
      if (generation != _generation) {
        return;
      }
      _inbox = onConnect?.call(preview);
      _credential = credential;
      if (target != null) {
        try {
          final listener = await PartnerWorkListener.bind(target);
          if (generation != _generation) {
            await listener.close();
            return;
          }
          _listener = listener;
          void lost() {
            if (generation != _generation || !identical(_listener, listener)) {
              return;
            }
            _listener = null;
            unawaited(listener.close());
          }

          listener.connections.listen(
            (t) => unawaited(_serve(t, generation, preview)),
            onDone: lost,
            onError: (Object _) => lost(),
            cancelOnError: true,
          );
        } on Object {
          // A stale DHCP address does not invalidate the paired phone.
          if (generation != _generation) {
            return;
          }
        }
      }
      final remote = listenRemote;
      if (remote != null && generation == _generation) {
        unawaited(_listenPeer(remote, generation, preview));
      }
    } on Object {
      if (generation == _generation) {
        await _release();
      }
    }
  }

  Future<void> _listenPeer(
    Future<PartnerWorkIngress?> Function(PartnerLinkCredential) start,
    int generation,
    PartnerWorkPreview preview,
  ) async {
    if (_remoteStarting || _remote != null) {
      return;
    }
    _remoteStarting = true;
    PartnerWorkIngress? ingress;
    try {
      final peer = await start(preview.credential);
      if (peer == null) {
        return;
      }
      if (generation != _generation) {
        await peer.close();
        return;
      }
      ingress = peer;
      _remote = peer;
      _remoteStarting = false;
      await for (final transport in peer.connections) {
        if (generation != _generation) {
          await transport.close();
          return;
        }
        unawaited(_serve(transport, generation, preview));
      }
    } on Object {
      // A lost internet link must not retire a working direct connection.
    } finally {
      if (identical(_remote, ingress)) {
        _remote = null;
      }
      if (generation == _generation) {
        _remoteStarting = false;
        if (ingress != null) {
          await ingress.close();
        }
      }
    }
  }

  Future<void> _serve(
    PartnerLinkTransport transport,
    int generation,
    PartnerWorkPreview preview,
  ) async {
    final channel = PartnerLinkChannel(transport);
    try {
      if (generation != _generation) return;
      // 未认证的 TCP 套接字不能无限占用握手内存。已验证会话不占握手预算。
      if (_channels.where((c) => !c.isReady).length >= 64) return;
      _channels.add(channel);
      await preview.serve(channel, () async {
        if (generation != _generation) {
          partnerLinkInvalid();
        }
        final data = await _board(generation, channel);
        if (generation != _generation) {
          partnerLinkInvalid();
        }
        final items = (data['items'] as List)
            .cast<RpcValues>()
            .where((item) => item['group'] != 'history')
            .take(PartnerWorkPreview.limit + 1);
        return [for (final item in items) project(preview.credential, item)];
      }, onRequest: _inbox?.handleFrame);
    } on Object {
      // Do not expose a rejected peer's content or interrupt other work.
    } finally {
      _channels.remove(channel);
      await channel.close();
    }
  }

  static WorkPreviewDetail project(
    PartnerLinkCredential credential,
    RpcValues row,
  ) => projectDesktopWork(credential, row);

  Future<void> _release() async {
    final listener = _listener;
    final remote = _remote;
    _remote = null;
    _remoteStarting = false;
    final channels = _channels.toList();
    _channels.clear();
    _boardReads = Future<void>.value();
    _listener = null;
    _credential = null;
    _inbox?.close();
    _inbox = null;
    await Future.wait([
      if (listener != null) listener.close(),
      if (remote != null) remote.close(),
      for (final channel in channels) channel.close(),
    ]);
  }

  Future<void> close() async {
    _generation++;
    await _release();
  }
}
