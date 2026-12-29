/// 连接页后端窄口、实时连接实现、失败诊断与本机连接日志模型。
part of '../remote_connection_page.dart';

/// 供测试注入的连接页后端窄口。
abstract class RemoteConnectionBackend {
  Future<RelayUser?> currentUser();
  Future<RelayUser> loginWithPassword(String email, String password);
  Future<RelayLoginSession> login({String? providerId});
  Future<void> logout();
  Future<bool> supportsPairing();
  Future<RelayPairingOffer> resolvePairing(String scanned);
  Future<RelayPairingSession> claimPairing(RelayPairingOffer offer);
  Future<List<RelayHost>> listHosts({bool refresh = false});
  void approveHost(RelayHost host);
  Future<void> forgetHost(RelayHost host);
  Future<void> connectHost(RelayHost host);
  Future<RemoteNetworkStatus?> inspectNetwork();
  bool reconnect();
}

class _LiveConnectionBackend implements RemoteConnectionBackend {
  _LiveConnectionBackend(this._backend, this._portProvider);

  final RemoteRelayBackend _backend;
  final RemoteSessionPort? Function() _portProvider;

  @override
  Future<RelayUser?> currentUser() => _backend.currentUser();

  @override
  Future<RelayUser> loginWithPassword(String email, String password) =>
      _backend.loginWithPassword(email, password);

  @override
  Future<RelayLoginSession> login({String? providerId}) =>
      _backend.login(providerId: providerId);

  @override
  Future<void> logout() => _backend.logout();

  @override
  Future<bool> supportsPairing() => _backend.supportsPairing();

  @override
  Future<RelayPairingOffer> resolvePairing(String scanned) =>
      _backend.resolvePairing(scanned);

  @override
  Future<RelayPairingSession> claimPairing(RelayPairingOffer offer) =>
      _backend.claimPairing(offer);

  @override
  Future<List<RelayHost>> listHosts({bool refresh = false}) =>
      _backend.listHosts(refresh: refresh);

  @override
  void approveHost(RelayHost host) => _backend.approveHost(host);

  @override
  Future<void> forgetHost(RelayHost host) => _backend.forgetHost(host);

  @override
  Future<void> connectHost(RelayHost host) async {
    final RemoteSessionPort? port = _portProvider();
    if (port != null &&
        port.settings.serverUrl.origin == _backend.serverUrl.origin) {
      await port.connectHost(HostRef.relay(host.id, name: host.name));
      return;
    }
    await _backend.connectHost(host);
  }

  @override
  Future<RemoteNetworkStatus?> inspectNetwork() async {
    final client = _portProvider()?.client;
    if (client == null) return null;
    return await _backend.inspectNetwork(client) ?? _backend.networkOf(client);
  }

  @override
  bool reconnect() {
    final client = _portProvider()?.client;
    if (client == null) return false;
    return _backend.reconnect(client);
  }

  Future<void> close() => _backend.close();
}

extension _RemoteConnectionDiagnostics on _RemoteConnectionPageState {
  Widget _buildFailureEmptyState(PartnerTokenColors tokens) {
    final _ConnectFailure? failure = _lastFailure;
    // 调试取证：强制进 failed 态时可能还没有真实失败记录，用一句通用结论占位。
    final bool forced =
        widget.debugEmptyState == _EmptyStateKind.failed.name;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppEmptyState(
          icon: AppIcons.unplug,
          title: '这次没连上',
          description: failure?.reason ?? (forced ? '电脑没开机或不在线' : null),
          actionLabel: '再试一次',
          onAction: failure?.retry ?? _retryConnect,
        ),
        Center(
          child: MinTouchTarget(
            tooltip: '查看原因',
            child: AppInlineTapTarget(
              onTap: () => unawaited(_showFailureReason()),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.sm,
                  vertical: AppSpacing.xs,
                ),
                child: Text(
                  '查看原因',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    fontWeight: FontWeight.w600,
                    color: tokens.primaryText,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 「查看原因」：结论 + 传输方式 + 最近几条链路记录，不给原始异常串。
  Future<void> _showFailureReason() async {
    final _ConnectFailure? failure = _lastFailure;
    if (failure == null) return;
    final List<RemoteLogRecord> records =
        _port?.diagnostics.records ?? const <RemoteLogRecord>[];
    await AppBottomSheet.show<void>(
      context,
      title: '这次没连上的原因',
      subtitle: '先看结论，下面是最近几条链路记录',
      child: Builder(
        builder: (BuildContext sheetContext) {
          final PartnerTokenColors tokens = sheetContext.tokenColors;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                failure.reason,
                style: TextStyle(
                  fontSize: PartnerTypography.bodyMedium,
                  fontWeight: FontWeight.w600,
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                failure.hint,
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Text(
                '传输方式：${formatRemotePathDescription(_linkPath)}（'
                    '${formatRemotePathBadge(_linkPath)}）',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              if (records.isEmpty)
                Text(
                  '还没有链路记录。',
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textTertiary,
                  ),
                )
              else
                for (final RemoteLogRecord record in records.take(5))
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                    child: Text(
                      '${_clock(record.at)}  ${record.event.wire}  ${record.result}',
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        color: tokens.textTertiary,
                      ),
                    ),
                  ),
              const SizedBox(height: AppSpacing.lg),
              AppButton(
                label: '关闭',
                variant: AppButtonVariant.neutral,
                width: AppButtonWidth.fill,
                corner: AppButtonCorner.dialog,
                onPressed: () => Navigator.of(sheetContext).pop(),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 把连接失败翻译成人话，只留分类与下一步，不留原始异常。
  void _markLinkFailure(RelayHost host, Object error) {
    if (!mounted) return;
    final _ConnectFailure failure;
    if (error is HostLinkError) {
      failure = switch (error.kind) {
        HostLinkErrorKind.hostOffline ||
        HostLinkErrorKind.notConfigured => _ConnectFailure(
          _ConnectFailureKind.hostOffline,
          retry: () => unawaited(_connectHost(host)),
          hint: '先确认电脑端的 DSH 已经打开并在线，再点一次「再试一次」。',
        ),
        HostLinkErrorKind.incompatible ||
        HostLinkErrorKind.identityMismatch => _ConnectFailure(
          _ConnectFailureKind.incompatible,
          retry: () => unawaited(_connectHost(host)),
          hint: '两边版本或身份记录对不上，把电脑端更新到同一版本后再连。',
        ),
        HostLinkErrorKind.unreachable ||
        HostLinkErrorKind.authRequired ||
        HostLinkErrorKind.other => _ConnectFailure(
          _ConnectFailureKind.network,
          retry: () => unawaited(_connectHost(host)),
          hint: '换一个网络再试，或者稍等一会儿再连。',
        ),
      };
    } else if (error is RelayLinkError) {
      failure = switch (error.kind) {
        RelayLinkErrorKind.hostOffline ||
        RelayLinkErrorKind.unavailable => _ConnectFailure(
          _ConnectFailureKind.hostOffline,
          retry: () => unawaited(_connectHost(host)),
          hint: '先确认电脑端的 DSH 已经打开并在线，再点一次「再试一次」。',
        ),
        RelayLinkErrorKind.hostKeyMismatch ||
        RelayLinkErrorKind.hostKeyUnverified => _ConnectFailure(
          _ConnectFailureKind.incompatible,
          retry: () => unawaited(_connectHost(host)),
          hint: '这台电脑的身份记录变了，重新配对一次就能恢复。',
        ),
        RelayLinkErrorKind.authFailed ||
        RelayLinkErrorKind.notLoggedIn ||
        RelayLinkErrorKind.unreachable ||
        RelayLinkErrorKind.other => _ConnectFailure(
          _ConnectFailureKind.network,
          retry: () => unawaited(_connectHost(host)),
          hint: '换一个网络再试，或者稍等一会儿再连。',
        ),
      };
    } else {
      failure = _ConnectFailure(
        _ConnectFailureKind.network,
        retry: () => unawaited(_connectHost(host)),
        hint: '换一个网络再试，或者稍等一会儿再连。',
      );
    }
    _updateState(() => _lastFailure = failure);
  }

  // ------------------------------------------------------------ 主机行辅助

  String _clock(DateTime at) {
    final String hour = at.hour.toString().padLeft(2, '0');
    final String minute = at.minute.toString().padLeft(2, '0');
    return '$hour:$minute';
  }

  void _openNetworkDetails({VoidCallback? restoreFocus}) {
    final port = _matchingConnectionPort;
    final backend = _backend;
    final originRoute = ModalRoute.of(context);
    final link = _currentConnectionLink;
    bool ownerCurrent() =>
        mounted && originRoute?.isActive == true &&
        identical(_matchingConnectionPort, port);
    bool backendCurrent() => ownerCurrent() && identical(_backend, backend);
    void projectCurrentPort() {
      if (ownerCurrent()) _updateState(_syncPortSnapshot);
    }

    unawaited(
      showRemoteNetworkDetailsSheet(
        context,
        hostLabel: _confirmedHostLabel(link),
        linkState: link?.phase ?? HostLinkState.idle,
        rawPath: link?.currentPath ?? '',
        records: port?.diagnostics.records ?? const <RemoteLogRecord>[],
        restoreFocus: restoreFocus,
        source: port == null ? null : RemoteNetworkDetailsSource(
          owner: port,
          probe: () => RemoteNetworkDetailsLink.fromPort(port),
          isCurrent: ownerCurrent,
          ownerChanges: widget.portProvider == null
              ? AppRuntimeContainer.instance.remoteSessionPortNotifier : null,
          states: port.stateChanges,
          confirmations: RemoteNetworkDetailsLink.transitions(port),
          read: backend == null ? null : () async {
            if (!backendCurrent()) return null;
            final result = await backend.inspectNetwork();
            return backendCurrent() ? result : null;
          },
          reconnect: (request) async {
            if (backendCurrent() && backend != null &&
                request.tryCarrier(backend.reconnect)) {
              return true;
            }
            if (port.isHostConnected) return false;
            try {
              return await request.connectPort(port, hostLabel: port.activeHostLabel);
            } finally {
              // The transport may have sent "connected" before the port
              // installed its client. That enum notification is deduplicated.
              projectCurrentPort();
            }
          },
        ),
      ).whenComplete(projectCurrentPort),
    );
  }
}

enum _EmptyStateKind {
  none,
  notConfigured,
  failed,
  addedNotConnected,
  connectedNoSessions,
}

enum _ConnectFailureKind { hostOffline, network, incompatible }

/// 一次连接或配对失败：只留分类、下一步与一句人话建议。
@immutable
class _ConnectFailure {
  const _ConnectFailure(this.kind, {required this.retry, required this.hint});

  final _ConnectFailureKind kind;
  final VoidCallback retry;
  final String hint;

  String get reason => switch (kind) {
    _ConnectFailureKind.hostOffline => '电脑没开机或不在线',
    _ConnectFailureKind.network => '网络不通',
    _ConnectFailureKind.incompatible => '版本不匹配',
  };
}

/// 本机记录的「最近连接时间」：只存 hostId 到毫秒时间戳，不上报。
class _HostConnectionLog {
  static const String prefsKey = 'remote.host.lastConnectedAt.v1';

  static Map<String, int> read(SharedPreferences? prefs) {
    if (prefs == null) return const <String, int>{};
    final String? raw = prefs.getString(prefsKey);
    if (raw == null || raw.isEmpty) return const <String, int>{};
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return const <String, int>{};
      final Map<String, int> out = <String, int>{};
      for (final MapEntry<dynamic, dynamic> entry in decoded.entries) {
        final Object? key = entry.key;
        final Object? value = entry.value;
        if (key is String && value is int) out[key] = value;
      }
      return out;
    } on Object {
      return const <String, int>{};
    }
  }

  static Future<void> record(
    SharedPreferences? prefs,
    String hostId,
    DateTime at,
  ) async {
    if (prefs == null) return;
    final Map<String, int> next = <String, int>{
      ...read(prefs),
      hostId: at.millisecondsSinceEpoch,
    };
    try {
      await prefs.setString(prefsKey, jsonEncode(next));
    } on Object {
      // 记不上只影响「最近连接时间」一行，不打扰用户。
    }
  }
}
