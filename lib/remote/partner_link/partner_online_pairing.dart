import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_link_frames.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';
import 'partner_link_session.dart';

const _mismatch = PartnerLinkRefusal(
  PartnerLinkCode.peerMismatch,
  '电脑身份不一致，请重新选择已验证的设备。',
);

/// A service device id and a partner installation id belong to separate
/// registries. A pin has meaning only for the exact accepted pairing.
class PartnerServerPin {
  const PartnerServerPin(
    this.phoneId,
    this.hostId,
    this.hostKey, {
    this.origin,
    this.owner,
  });
  final String? origin, owner;
  final String phoneId, hostId, hostKey;

  static String _key(PartnerLinkStorageScope scope) => scope.key('online');

  Future<void> save(PartnerLinkService service, PartnerLinkOffer offer) async {
    final scope = PartnerLinkStorageScope(
      account: offer.account,
      origin: offer.origin,
      deviceId: (await service.identity()).deviceId,
      channel: service.appChannel,
    );
    await _write(service.secretStore, scope, offer.sessionId);
  }

  Future<void> bind(
    PartnerLinkSecretStore store,
    PartnerLinkCredential credential,
  ) => _write(
    store,
    PartnerLinkStorageScope(
      account: credential.account,
      origin: credential.origin,
      deviceId: credential.localDeviceId,
      channel: credential.channel,
    ),
    credential.sessionId,
  );

  Future<void> _write(
    PartnerLinkSecretStore store,
    PartnerLinkStorageScope scope,
    String session,
  ) async {
    final key = _key(scope);
    final text = jsonEncode({
      'session': session,
      'origin': origin ?? scope.origin,
      'owner': owner ?? scope.account,
      'client': phoneId,
      'host': hostId,
      'publicKey': hostKey,
    });
    await store.write(key, text);
    if (await store.read(key) != text) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '无法保存电脑身份。');
    }
  }

  static Future<PartnerServerPin?> read(
    PartnerLinkSecretStore store,
    PartnerLinkCredential credential,
  ) async {
    final scope = PartnerLinkStorageScope(
      account: credential.account,
      origin: credential.origin,
      deviceId: credential.localDeviceId,
      channel: credential.channel,
    );
    final raw = await store.read(_key(scope));
    if (raw == null) {
      return null;
    }
    try {
      final m = jsonDecode(raw);
      if (m is! Map || m['session'] != credential.sessionId) {
        return null;
      }
      final phone = m['client'], host = m['host'], key = m['publicKey'];
      if (phone is! String ||
          phone.isEmpty ||
          host is! String ||
          host.isEmpty ||
          key is! String ||
          !isPartnerLinkIdentityKey(key)) {
        throw _mismatch;
      }
      final origin = normalizePartnerLinkOrigin(
        m['origin'] ?? credential.origin,
      );
      final owner = partnerLinkAccount(m['owner'] ?? credential.account);
      if (origin == null || owner == null) {
        throw _mismatch;
      }
      return PartnerServerPin(phone, host, key, origin: origin, owner: owner);
    } on FormatException {
      throw _mismatch;
    }
  }
}

/// Only called on a fully authenticated account channel. The phone has
/// selected this exact computer and the host has opted in to registration.
/// The pairing protocol then verifies both application installation keys.
abstract final class PartnerOnlinePairing {
  static Future<PartnerLinkResult> host({
    required PartnerLinkService service,
    required PartnerLinkAccountContext account,
    required PartnerLinkTransport transport,
    required Future<bool> Function() authorized,
  }) async {
    try {
      if (account.nearby || !await authorized()) {
        throw _mismatch;
      }
      final offer = await service.createOffer(
        account: account.account,
        origin: account.origin,
        scopes: PartnerLinkScopes.all,
        // The invitation format requires a private endpoint. No endpoint
        // from an online invitation is ever opened or remembered.
        endpoint: const PartnerLinkEndpoint('127.0.0.1', 1),
      );
      await transport.send(utf8.encode(offer.encode()));
      return await service.invite(
        transport,
        offer: offer,
        account: account.account,
        expectedOrigin: account.origin,
        scopes: PartnerLinkScopes.all,
        approved: true,
        manualApproval: (_, scopes) async =>
            scopes.containsAll(PartnerLinkScopes.all) && await authorized(),
      );
    } finally {
      await transport.close();
    }
  }

  static Future<PartnerLinkResult> phone({
    required PartnerLinkService service,
    required PartnerLinkAccountContext account,
    required PartnerLinkTransport transport,
    required PartnerServerPin selected,
    required Future<bool> Function() authorized,
  }) async {
    final incoming = _InvitedTransport(transport);
    try {
      if (account.nearby || !await authorized()) {
        throw _mismatch;
      }
      final bytes = await incoming.first.timeout(const Duration(seconds: 15));
      if (bytes.length > partnerLinkMaxFrameBytes) {
        throw _mismatch;
      }
      final offer = PartnerLinkOffer.parse(
        utf8.decode(bytes),
        now: DateTime.now(),
      );
      if (offer.account != account.account ||
          offer.origin != account.origin ||
          !offer.scopes.containsAll(PartnerLinkScopes.all)) {
        throw _mismatch;
      }
      return await service.accept(
        incoming,
        offer: offer,
        account: account.account,
        expectedOrigin: account.origin,
        scopes: PartnerLinkScopes.all,
        approved: true,
        manualApproval: (_, scopes) async {
          if (!scopes.containsAll(PartnerLinkScopes.all) ||
              !await authorized()) {
            return false;
          }
          await selected.save(service, offer);
          return await authorized();
        },
      );
    } finally {
      await incoming.close();
    }
  }
}

/// Consume only the invitation. The host may send its preamble immediately,
/// so keep the same subscription and preserve every subsequent frame.
class _InvitedTransport implements PartnerLinkTransport {
  _InvitedTransport(this._inner) {
    _subscription = _inner.incoming.listen(
      (data) {
        if (!_first.isCompleted) {
          _first.complete(data);
          _subscription.pause();
        } else {
          _rest.add(data);
        }
      },
      onError: (Object error) {
        if (!_first.isCompleted) {
          _first.completeError(error);
        } else {
          _rest.addError(error);
        }
      },
      onDone: () {
        if (!_first.isCompleted) {
          _first.completeError(_mismatch);
        }
        unawaited(_rest.close());
      },
    );
    _rest.onListen = () => _subscription.resume();
  }
  final PartnerLinkTransport _inner;
  final _rest = StreamController<Uint8List>();
  final _first = Completer<Uint8List>();
  late final StreamSubscription<Uint8List> _subscription;
  bool _closed = false;
  Future<Uint8List> get first => _first.future;
  @override
  Stream<Uint8List> get incoming => _rest.stream;
  @override
  Future<void> send(Uint8List bytes) => _inner.send(bytes);
  @override
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    await _subscription.cancel();
    unawaited(_rest.close());
    await _inner.close();
  }
}
