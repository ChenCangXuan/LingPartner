part of 'remote_session_port.dart';

extension _DefaultHostConnection on RemoteSessionPort {
  Future<DshClient> _connectDefaultOnce({
    Future<RemoteDefaultHostPreferences?>? openingPreferences,
    bool Function(RemoteHost selected)? approve,
    bool Function()? stillRequested,
    void Function()? onDispatch,
  }) async {
    final attempt = ++_connectingAttempt;
    final originHost = activeHostId;
    final originClient = _client;
    final generation = _generation;
    bool attemptIsCurrent() =>
        !_closed && _connectingAttempt == attempt &&
        _generation == generation && identical(_client, originClient) &&
        (stillRequested?.call() ?? true);
    bool unresolved() => attemptIsCurrent() && activeHostId == originHost;
    void require(bool value) {
      if (!value) {
        throw const HostLinkError(
          HostLinkErrorKind.notConfigured, '连接配置已变化',
          code: 'DEFAULT_SELECTION_SUPERSEDED',
        );
      }
    }

    require(unresolved() && (approve == null || originHost == null));
    final injectedWrite = _rememberHostId;
    final automatic = openingPreferences == null && injectedWrite == null
        ? RemoteDefaultHostPreferences.captureForAutomaticConnection()
        : null;
    final prefs = openingPreferences != null
        ? await openingPreferences
        : await automatic?.snapshot;
    require(openingPreferences == null || prefs != null);
    String? locallyWrittenHost;
    bool samePreferences() =>
        (automatic?.intentIsCurrent() ?? true) &&
        (prefs?.current(committedHost: locallyWrittenHost) ?? true);
    require(unresolved() && (prefs?.matchesServer(_settings.serverUrl) ?? true) &&
        samePreferences());
    final originalOwner = await currentUser();
    bool sameOwner(RemoteUser? current) =>
        current?.provider == originalOwner?.provider &&
        current?.account == originalOwner?.account &&
        current?.deviceId == originalOwner?.deviceId &&
        current?.serverUrl == originalOwner?.serverUrl;
    final wanted = prefs?.rawHost?.trim();
    final hosts = await listHosts();
    require(unresolved() && samePreferences());
    final remote = RemoteSessionPort.pickHost(hosts, wanted);
    require(approve?.call(remote) ?? true);
    final remember = RemoteSessionPort.wantsDefaultHost(hosts, wanted);

    // Recheck account identity before entering the local write lane. The
    // lane itself never awaits a network call.
    require(sameOwner(await currentUser()));
    require(unresolved() && samePreferences());
    if (remember) {
      if (injectedWrite != null) {
        await injectedWrite(remote.id);
      } else if (prefs != null) {
        final result = await prefs.remember(remote.id, stillCurrent: unresolved);
        require(result != RemoteDefaultRemember.superseded);
        if (prefs.current(committedHost: remote.id)) locallyWrittenHost = remote.id;
        if (result == RemoteDefaultRemember.unavailable) {
          // Keep the original in-memory fallback without falsely recording a
          // successful durable preference write.
          AppLogger.instance.w('默认宿主无法写入本机偏好，本次仅保留内存配置', tag: LogTag.ipc);
        }
      } else {
        AppLogger.instance.w('默认宿主偏好不可读取，本次仅保留内存配置', tag: LogTag.ipc);
      }
    }
    require(unresolved() && samePreferences());
    final owner = await currentUser();
    require(sameOwner(owner) && unresolved() && samePreferences());
    if (remember) _autoHostId = remote.id;
    return _connectHost(
      HostRef.relay(remote.id, name: remote.name),
      resolved: remote,
      preparedOwner: owner,
      preparedAttempt: attempt,
      beforeDispatch: () {
        if (!attemptIsCurrent() || !samePreferences()) return false;
        onDispatch?.call();
        return true;
      },
      afterDispatch: samePreferences,
    );
  }
}
