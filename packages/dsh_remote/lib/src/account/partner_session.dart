part of 'remote_account.dart';

// DSHPartner 改动: Keep the host device secret inside the account library.
// This endpoint accepts paired LingPartner streams only. It does not create
// a DSH client, proxy a harness method or grant workspace access.
extension PartnerHostSession on RemoteAccount {
  /// Public installation data for an already authenticated owner channel.
  Future<DeviceDescriptor> partnerDescriptor() => _guard(() async {
    await _restore();
    final device = _descriptor(await _ensureIdentity());
    device.validate();
    return device;
  });

  Future<void> acceptPartnerRegistration({
    required DeviceDescriptor device,
    required String owner,
    required DeviceTokenPair grant,
  }) => _guard(() async {
    await _restore();
    final identity = _identity;
    if (_closed ||
        identity == null ||
        identity.deviceId != device.deviceId ||
        identity.publicKey != device.identityKey ||
        device.role != role ||
        _descriptor(identity).platform != device.platform ||
        owner.trim().isEmpty ||
        owner.length > 320 ||
        !grant.accessTokenExpiresAt.isAfter(DateTime.now()) ||
        !grant.refreshTokenExpiresAt.isAfter(grant.accessTokenExpiresAt) ||
        (_credentials != null && _credentials!.account != owner)) {
      throw _unavailable();
    }
    await _saveCredentials(_Credentials.fromTokens(device.deviceId, owner, grant), signIn: true);
  });

  Future<DeviceTokenPair> registerPartnerPhone(DeviceDescriptor phone) => _guard(() async {
    if (!partnerHost || _closed || phone.role != 'client') throw _unavailable();
    final epoch = _storageState.signInEpoch;
    final token = await accessToken();
    if (_closed || epoch != _storageState.signInEpoch) throw _unavailable();
    // Registration rotates credentials. Do not retry an ambiguous response.
    return api.registerPartnerPhone(phone, token);
  });

  /// The device descriptor is read from the authenticated account service,
  /// never from a business frame supplied by a handset.
  Future<bool> isPartnerPhone(String deviceId, String edition) async {
    if (!partnerHost || _closed || !const {'personal', 'community'}.contains(edition)) return false;
    final epoch = _storageState.signInEpoch;
    final peer = await _withToken((token) => api.device(token, deviceId));
    return !_closed &&
        _storageState.signInEpoch == epoch &&
        peer.deviceId == deviceId &&
        peer.role == 'client' &&
        peer.membershipId.isNotEmpty &&
        peer.platform == 'lingpartner-android-$edition';
  }

  Future<PartnerRelayHost> listenForPartnerPhones({RemotePeerConnector? answerer, PartnerRelayAuthorizer? matchesPhone}) async {
    final user = await currentUser();
    if (!partnerHost || user == null || _closed) throw _unavailable();
    final epoch = _storageState.signInEpoch;
    bool current() =>
        !_closed &&
        _storageState.signInEpoch == epoch &&
        _credentials?.deviceId == user.deviceId &&
        _identity?.deviceId == user.deviceId;
    Future<PartnerRelayHost> open(bool refresh) async {
      final token = await accessToken(forceRefresh: refresh);
      if (!current()) throw _unavailable();
      return PartnerRelayHost.connect(
        url: controlSocketUrl(serverUrl),
        deviceId: user.deviceId,
        accessToken: token,
        connector: _socketConnector,
        tracer: controlTracer,
        answerer: answerer,
        iceServers: (id) => _withToken((token) => api.turnCredentials(token, id)),
        authorize: (id, key) async => current() && (matchesPhone==null || await matchesPhone(id,key)) && await authorizePartnerClient(id, key) && current(),
      );
    }

    PartnerRelayHost host;
    try {
      host = await open(false);
    } on RemoteTransportException catch (error) {
      if (!current() || !const {'TOKEN_EXPIRED', 'AUTH_INVALID'}.contains(error.code)) rethrow;
      host = await open(true);
    }
    if (!current()) {
      await host.close();
      throw _unavailable();
    }
    return host;
  }

  Future<SecureChannel> acceptPartnerPhone(SecureHandshakeTransport incoming) async {
    final epoch = _storageState.signInEpoch;
    try {
      final user = await currentUser();
      final identity = _identity;
      final info = incoming.info;
      if (!partnerHost ||
          user == null ||
          identity == null ||
          _closed ||
          user.deviceId != info.localDeviceId ||
          identity.deviceId != user.deviceId) {
        throw _unavailable();
      }
      final peer = await _withToken((t) => api.device(t, info.remoteDeviceId));
      if (peer.role != 'client' ||
          peer.deviceId != info.remoteDeviceId ||
          _closed ||
          _storageState.signInEpoch != epoch ||
          !identical(identity, _identity)) {
        throw _unavailable();
      }
      final channel = await SecureChannel.accept(
        transport: incoming,
        hostDeviceId: identity.deviceId,
        hostPrivateKey: identity.privateKey,
        hostPublicKey: identity.publicKey,
        clientDeviceId: peer.deviceId,
        clientIdentityKey: peer.identityKey,
      );
      if (_closed || _storageState.signInEpoch != epoch || !identical(identity, _identity)) {
        await channel.close();
        throw _unavailable();
      }
      return channel;
    } on Object {
      await incoming.close();
      rethrow;
    }
  }

  RemoteTransportException _unavailable() =>
      const RemoteTransportException('AUTH_INVALID', 'The signed-in computer has changed.', retryable: false);
}
