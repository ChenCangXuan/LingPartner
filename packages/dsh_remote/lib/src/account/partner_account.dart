part of 'remote_account.dart';

/// 个人版专属 host 身份对外可核对的描述，不包含私钥或令牌。
class PartnerHostDescriptor {
  const PartnerHostDescriptor({required this.serverUrl, required this.user, required this.device});

  final Uri serverUrl;
  final RemoteUser user;
  final AuthorizedPeer device;
}

/// DSHPartner 改动: 新增 host 身份 API，由包导出列表按需公开。
extension PartnerAccount on RemoteAccount {
  /// 按同一账户查询手机 client 的真实 device 描述，核对 id、公钥、角色与归属。
  /// 使用当前已认证 host token；服务端拒绝同角色查询时如实抛出，不吞异常当成功。
  Future<bool> authorizePartnerClient(String clientDeviceId, String clientIdentityKey) => _guard(() async {
    if (!partnerHost) {
      throw const RemoteConnectException(
        RemoteFailure('ACCOUNT_HOST_ONLY', 'A partner host account is required.', retryable: false),
      );
    }
    if (clientDeviceId.isEmpty || !identityKeyPattern.hasMatch(clientIdentityKey)) {
      throw const RemoteConnectException(
        RemoteFailure('INVALID_ARGUMENT', 'Invalid client device identity.', retryable: false),
      );
    }
    await _restore();
    final credentials = _credentials;
    if (credentials == null) {
      throw const RemoteConnectException(
        RemoteFailure('ACCOUNT_AUTH_REQUIRED', 'Sign in to the partner host account first.', retryable: false),
      );
    }
    final peer = await _withToken((token) => api.device(token, clientDeviceId));
    if (peer.deviceId != clientDeviceId ||
        peer.role != 'client' ||
        peer.identityKey != clientIdentityKey ||
        !identityKeyPattern.hasMatch(peer.identityKey) ||
        peer.membershipId.isEmpty) {
      throw const RemoteConnectException(
        RemoteFailure(
          'PEER_IDENTITY_MISMATCH',
          'The client identity does not match the host account.',
          retryable: false,
        ),
      );
    }
    return true;
  });

  /// 仅在 client 模式使用已认证 api.device 明确选定对方 host 公钥与平台，
  /// 共用账号传输的网络偏好、直连冷却、TURN 及中继退避。
  Future<SecureChannel> connectPartnerDesktop({required String hostDeviceId, required String hostIdentityKey}) =>
      _guard(() async {
        if (partnerHost) {
          throw const RemoteConnectException(
            RemoteFailure(
              'ACCOUNT_HOST_ONLY',
              'connectPartnerDesktop is only available in client mode.',
              retryable: false,
            ),
          );
        }
        if (hostDeviceId.isEmpty || !identityKeyPattern.hasMatch(hostIdentityKey)) {
          throw const RemoteConnectException(
            RemoteFailure('INVALID_ARGUMENT', 'Invalid host device identity.', retryable: false),
          );
        }
        await _restore();
        final identity = _identity;
        if (identity == null || _credentials == null) {
          throw const RemoteConnectException(
            RemoteFailure('ACCOUNT_AUTH_REQUIRED', 'Sign in to the remote Server first.', retryable: false),
          );
        }
        final peer = await _withToken((token) => api.device(token, hostDeviceId));
        if (peer.deviceId != hostDeviceId ||
            peer.role != 'host' ||
            peer.platform != RemoteAccount.partnerHostPlatform ||
            peer.identityKey != hostIdentityKey ||
            !identityKeyPattern.hasMatch(peer.identityKey)) {
          throw const RemoteConnectException(
            RemoteFailure(
              'PEER_IDENTITY_MISMATCH',
              'The desktop host identity does not match the Server descriptor.',
              retryable: false,
            ),
          );
        }
        if (peer.online == false) {
          throw const RemoteConnectException(RemoteFailure('HOST_OFFLINE', 'The Host is offline.', retryable: true));
        }
        var token = await accessToken();
        bool isCancelled() => _closed || partnerHost || !identical(_identity, identity);
        _TransportSelection selection;
        try {
          selection = await _connectTransport(token, hostDeviceId, isCancelled);
        } on RemoteTransportException catch (error) {
          if (error.code != 'AUTH_INVALID' && error.code != 'TOKEN_EXPIRED') rethrow;
          token = await accessToken(forceRefresh: true);
          selection = await _connectTransport(token, hostDeviceId, isCancelled);
        }
        final transport = selection.transport;
        if (isCancelled()) {
          await transport.close();
          throw const RemoteTransportException('CLIENT_CLOSED', 'The connection owner closed.', retryable: false);
        }
        try {
          final channel = await SecureChannel.establish(
            transport: transport,
            clientDeviceId: identity.deviceId,
            clientPrivateKey: identity.privateKey,
            clientPublicKey: identity.publicKey,
            hostDeviceId: hostDeviceId,
            hostIdentityKey: peer.identityKey,
          );
          if (transport is LeaseAwareTransport) transport.markSecureReady();
          return channel;
        } on Object {
          await transport.close();
          rethrow;
        }
      });
}
