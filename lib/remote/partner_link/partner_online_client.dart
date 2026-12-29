import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';

import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_link_identity.dart';
import 'partner_peer_stream.dart';
import 'partner_online_pairing.dart';
import 'partner_network_preferences.dart';
import 'partner_link_service.dart';
import 'partner_work_route.dart';

const _offline = PartnerLinkRefusal(
  PartnerLinkCode.unavailable,
  '电脑暂时连不上。请检查电脑上的灵伙伴是否在线。',
);

/// The account locates a computer. Its name or its presence in a directory
/// never grants access. Every stream still has to prove the saved pairing.
final class PartnerOnlineClient {
  PartnerOnlineClient(this.account, this.store);
  final PartnerLinkSecretStore Function() store;
  bool _selecting = false;

  Future<void> enroll(PartnerLinkService service, RemoteHost host) async {
    if (_selecting) {
      throw _offline;
    }
    _selecting = true;
    try {
      await _enroll(service, host);
    } finally {
      _selecting = false;
    }
  }

  Future<void> _enroll(PartnerLinkService service, RemoteHost host) async {
    final generation = _generation;
    final client = account();
    final key = host.identityKey;
    if (client == null ||
        !host.online ||
        host.platform != RemoteAccount.partnerHostPlatform ||
        key == null ||
        host.trust == RemoteHostTrust.keyChanged ||
        host.trust == RemoteHostTrust.unknown) {
      throw _offline;
    }
    final user = await client.currentUser();
    if (user == null || user.serverUrl.origin != client.serverUrl.origin) {
      throw _offline;
    }
    final context = PartnerLinkAccountContext(
      account: user.account,
      origin: user.serverUrl.origin,
    );
    if (await service.current(account: user.account, origin: context.origin) !=
        null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.alreadyLinked,
        '已有配对，请先核实原来的电脑。',
      );
    }
    final channel = await client.connectPartnerDesktop(
      hostDeviceId: host.id,
      hostIdentityKey: key,
    );
    final peer = PartnerPeerStream.phone(channel);
    try {
      Future<bool> current() async {
        final latest = await client.currentUser();
        return generation == _generation &&
            identical(client, account()) &&
            !channel.isClosed &&
            channel.info.localDeviceId == user.deviceId &&
            channel.info.remoteDeviceId == host.id &&
            latest?.deviceId == user.deviceId &&
            latest?.account == user.account &&
            latest?.serverUrl.origin == context.origin;
      }

      if (!await current()) {
        throw _offline;
      }
      await PartnerOnlinePairing.phone(
        service: service,
        account: context,
        transport: await peer.open(pairing: true),
        selected: PartnerServerPin(user.deviceId, host.id, key),
        authorized: current,
      );
    } finally {
      await peer.close();
    }
  }

  final RemoteAccount? Function() account;
  _PhonePeer? _current;
  int _generation = 0;

  bool connected(PartnerLinkCredential pairing) {
    final peer = _current;
    return peer != null &&
        !peer._closed &&
        identical(account(), peer.account) &&
        peer.pairing.isSameCredential(pairing) &&
        (peer._link != null || peer._dial != null);
  }

  Future<PartnerWorkPeer?> resolve(PartnerLinkCredential pairing) async {
    final generation = _generation;
    final client = account();
    if (client == null) {
      return null;
    }
    final user = await client.currentUser();
    if (generation != _generation ||
        !identical(client, account()) ||
        user == null ||
        (pairing.origin != nearbyDeviceOrigin &&
            (user.account != pairing.account ||
                user.serverUrl.origin != pairing.origin))) {
      return null;
    }
    final previous = _current;
    if (previous != null &&
        identical(previous.account, client) &&
        previous.device == user.deviceId &&
        previous.pairing.isSameCredential(pairing)) {
      return previous;
    }
    final pin = await PartnerServerPin.read(store(), pairing);
    if (pin == null ||
        pin.origin != user.serverUrl.origin ||
        pin.owner != user.account ||
        pin.phoneId != user.deviceId ||
        generation != _generation ||
        !identical(client, account())) {
      return null;
    }
    // 并发首次访问可能在读设备凭据时交错，不能互相替换已经建立的同一连接。
    final live = _current;
    if (live != null &&
        identical(live.account, client) &&
        live.device == user.deviceId &&
        live.pairing.isSameCredential(pairing) &&
        !live._closed) {
      return live;
    }
    if (!identical(previous, live)) throw _offline;
    final next = _PhonePeer(client, user.deviceId, pairing, pin);
    _current = next;
    await previous?.close();
    if (!identical(next, _current)) {
      throw _offline;
    }
    return next;
  }

  Future<void> close() async {
    _generation++;
    final old = _current;
    _current = null;
    await old?.close();
  }
}

final class _PhonePeer implements PartnerWorkPeer {
  _PhonePeer(this.account, this.device, this.pairing, this.pin);
  final PartnerServerPin pin;

  final RemoteAccount account;
  final String device;
  final PartnerLinkCredential pairing;
  bool _closed = false;
  PartnerPeerStream? _link;
  Future<PartnerPeerStream>? _dial;

  @override
  RemoteTransportMode? get mode => _link?.measuredMode;

  Future<bool> _valid() async {
    final user = await account.currentUser();
    return !_closed &&
        user != null &&
        user.deviceId == device &&
        user.account == pin.owner &&
        user.serverUrl.origin == pin.origin;
  }

  Future<PartnerPeerStream> _connect() async {
    if (!await _valid()) {
      throw _offline;
    }
    // connectPartnerDesktop 直接按绑定标识核对在线状态、平台和公钥。
    // 不先拉取所有设备；任何不匹配都不得换到别的电脑。
    final channel = await account.connectPartnerDesktop(
      hostDeviceId: pin.hostId,
      hostIdentityKey: pin.hostKey,
    );
    try {
      if (!await _valid() ||
          channel.isClosed ||
          channel.info.localDeviceId != device ||
          channel.info.remoteDeviceId != pin.hostId) {
        throw _offline;
      }

      final peer = PartnerPeerStream.phone(
        channel,
        preferences: PartnerNetworkPreferences.current,
      );
      _link = peer;
      unawaited(
        peer.done.whenComplete(() {
          if (identical(_link, peer)) {
            _link = null;
          }
        }),
      );
      return peer;
    } on Object {
      await channel.close();
      rethrow;
    }
  }

  @override
  Future<PartnerLinkTransport> open() async {
    try {
      final peer =
          _link ??
          await (_dial ??= _connect().whenComplete(() => _dial = null));
      if (!await _valid() || !identical(peer, _link)) {
        throw _offline;
      }
      return await peer.open();
    } on PartnerLinkRefusal {
      rethrow;
    } on Object {
      throw _offline;
    }
  }

  Future<void> close() async {
    _closed = true;
    final peer = _link;
    _link = null;
    await peer?.close();
  }
}
