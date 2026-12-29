import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';

import '../remote/remote_peer_connector.dart';
import '../remote/partner_link/partner_link_base.dart';
import '../remote/partner_link/partner_link_channel.dart';
import '../remote/partner_link/partner_link_identity.dart';
import '../remote/partner_link/partner_peer_stream.dart';
import '../remote/partner_link/partner_online_pairing.dart';
import '../remote/partner_link/partner_link_service.dart';
import 'desktop_account.dart';
import 'desktop_work_share.dart';

/// One account listener for the paired computer. Connections are never
/// redirected to a harness. Every work stream goes through DesktopWorkShare.
final class DesktopPartnerGateway implements PartnerWorkIngress {
  DesktopPartnerGateway._(
    this._account,
    this._owner,
    this._context, {
    this.service,
    this.afterPairing,
    this.boundSession,
  });

  final PartnerLinkService? service;
  final String? boundSession;
  final Future<void> Function()? afterPairing;
  bool _enrolling = false;
  bool get active => !_closed;

  static Future<DesktopPartnerGateway?> register(
    DesktopAccount owner,
    PartnerLinkService service,
    PartnerLinkAccountContext context,
    Future<void> Function() afterPairing,
  ) async {
    if (context.nearby) {
      return null;
    }
    final account = await owner.partnerHostClient();
    if (account == null) {
      return null;
    }
    final gateway = DesktopPartnerGateway._(
      account,
      owner,
      context,
      service: service,
      afterPairing: afterPairing,
    );
    try {
      if (await gateway._current() && await gateway._permitted()) {
        unawaited(gateway._run());
        return gateway;
      }
    } on Object {
      await account.close();
      rethrow;
    }
    await account.close();
    return null;
  }

  Future<bool> _permitted() async {
    final user = await _account.currentUser();
    return user != null &&
        await _owner.read('phoneEnrollment') == user.deviceId;
  }

  final RemoteAccount _account;
  final DesktopAccount _owner;
  final PartnerLinkAccountContext _context;
  final _streams = StreamController<PartnerLinkTransport>();
  final _shutdown = Completer<void>();
  final _sessions = <PartnerPeerStream>{};
  PartnerRelayHost? _host;
  int _accepted = 0;
  bool _closed = false;

  static Future<DesktopPartnerGateway?> listen(
    DesktopAccount owner,
    PartnerLinkCredential pairing,
  ) async {
    if (!pairing.scopes.contains(PartnerLinkScope.work)) {
      return null;
    }
    final account = await owner.partnerHostClient();
    if (account == null) {
      return null;
    }
    final user = await account.currentUser();
    if (user == null ||
        (pairing.origin != nearbyDeviceOrigin &&
            (user.account != pairing.account ||
                user.serverUrl.origin != pairing.origin))) {
      await account.close();
      return null;
    }
    final gateway = DesktopPartnerGateway._(
      account,
      owner,
      PartnerLinkAccountContext(
        account: user.account,
        origin: user.serverUrl.origin,
      ),
      boundSession: pairing.origin == nearbyDeviceOrigin
          ? pairing.sessionId
          : null,
    );
    if (!await gateway._current()) {
      await account.close();
      return null;
    }
    unawaited(gateway._run());
    return gateway;
  }

  @override
  bool get listening => !_closed && _host?.isClosed == false;

  @override
  Stream<PartnerLinkTransport> get connections => _streams.stream;

  Future<bool> _current() async {
    final user = await _account.currentUser();
    final latest = await _owner.currentPartnerHostUser();
    return !_closed &&
        user != null &&
        latest != null &&
        user.account == _context.account &&
        user.serverUrl.origin == _context.origin &&
        latest.deviceId == user.deviceId &&
        latest.account == user.account &&
        latest.serverUrl.origin == user.serverUrl.origin;
  }

  Future<void> _run() async {
    var failures = 0;
    try {
      while (!_closed) {
        PartnerRelayHost? host;
        final began = DateTime.now();
        try {
          if (!await _current()) {
            return;
          }
          final active = host = await _account.listenForPartnerPhones(
            answerer: flutterPeerConnector,
            matchesPhone: boundSession == null
                ? null
                : (id, key) async {
                    final active = await _account.currentUser();
                    return active != null &&
                        await _owner.matchesBoundPhone(
                          boundSession!,
                          active.deviceId,
                          id,
                          key,
                        );
                  },
          );
          if (_closed || !await _current()) {
            return;
          }
          _host = active;
          await for (final incoming in active.incoming) {
            // 只约束尚未完成身份核验的握手，已认证连接内部可并行承载多项工作。
            if (_closed || _accepted - _sessions.length >= 4) {
              await incoming.close();
              continue;
            }
            _accepted++;
            unawaited(_accept(active, incoming));
          }
        } on RemoteTransportException catch (error) {
          if (!error.retryable) {
            return;
          }
        } on RemoteConnectException catch (error) {
          if (!error.failure.retryable) {
            return;
          }
        } on Object {
          // Transient disconnection. Never replay an earlier business request.
        } finally {
          _host = null;
          await host?.close();
        }
        if (_closed) {
          return;
        }
        if (DateTime.now().difference(began) > const Duration(minutes: 1)) {
          failures = 0;
        }
        final delay = Duration(seconds: 1 << failures);
        if (failures < 5) {
          failures++;
        }
        await _shutdown.future.timeout(delay, onTimeout: () {});
      }
    } finally {
      await close();
    }
  }

  Future<void> _accept(
    PartnerRelayHost owner,
    SecureHandshakeTransport incoming,
  ) async {
    PartnerPeerStream? peer;
    try {
      final channel = await _account.acceptPartnerPhone(incoming);
      final link = peer = PartnerPeerStream.desktop(channel);
      final remoteId = channel.info.remoteDeviceId;
      if (!await _account.isPartnerPhone(remoteId, _owner.channel)) {
        return;
      }
      if (!identical(_host, owner) || !await _current()) {
        return;
      }
      _sessions.add(link);
      await for (final request in link.incoming) {
        if (!identical(_host, owner) || !await _current()) {
          await request.transport.close();
          return;
        }
        if (request.pairing) {
          final registration = service;
          if (_enrolling ||
              registration == null ||
              !await _permitted() ||
              !await _owner.mayEnrollOnline(remoteId)) {
            await request.transport.close();
            return;
          }
          _enrolling = true;
          try {
            await _owner.write('enrolledPhone', remoteId);
            await PartnerOnlinePairing.host(
              service: registration,
              account: _context,
              transport: request.transport,
              authorized: () async =>
                  identical(owner, _host) &&
                  await _current() &&
                  await _permitted() &&
                  await _owner.mayEnrollOnline(remoteId) &&
                  await _account.isPartnerPhone(remoteId, _owner.channel),
            );
            await _owner.delete('phoneEnrollment');
            await afterPairing?.call();
          } finally {
            _enrolling = false;
          }
          return;
        }
        if (service != null) {
          await request.transport.close();
          return;
        }
        _streams.add(request.transport);
      }
    } on Object {
      // One unverified or departed phone cannot bring down the listener.
    } finally {
      _accepted--;
      _sessions.remove(peer);
      await peer?.close();
      await incoming.close();
    }
  }

  @override
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _shutdown.complete();
    final sessions = _sessions.toList();
    _sessions.clear();
    unawaited(_streams.close());
    await Future.wait([
      if (_host case final host?) host.close(),
      for (final peer in sessions) peer.close(),
    ]);
    await _account.close();
  }
}
