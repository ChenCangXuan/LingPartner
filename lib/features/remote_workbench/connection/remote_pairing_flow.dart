/// 连接页扫码配对向导、调试取证入口与相机扫码面板。
part of '../remote_connection_page.dart';

extension _RemoteConnectionPairingFlow on _RemoteConnectionPageState {
  /// 配对入口：把扫码、识图、粘贴、确认与测速收进六步向导。
  Future<void> _openPairingWizard() async {
    if (_backend == null) {
      _updateState(() => _statusMessage = '请先设置服务器地址');
      return;
    }
    _pairingOffer = null;
    _pairingSession = null;
    _pairedHost = null;
    final PairingStep? startAt = _debugPairingStep();
    final RemotePairingHost? seeded = startAt == null
        ? null
        : const RemotePairingHost(
            hostId: 'debug-host',
            name: 'THE-CHOSEN-ONE-3',
            platform: 'win32',
            address: '192.168.1.24:8443',
          );
    final bool linked = await showRemotePairingSheet(
      context,
      widget: RemotePairingSheet(
        onScan: _scanPairingPayload,
        onVerifyHost: _resolvePairingHost,
        onConfirmCode: _confirmPairingCode,
        onLink: _linkPairingHost,
        onProbe: _probePairingHost,
        relaySupportsPairing: _supportsPairing,
        initialStep: startAt ?? PairingStep.scan,
        debugHost: seeded,
        debugProbe: startAt == null
            ? null
            : const RemotePairingProbe(latencyMs: 12, pathLabel: 'LAN'),
      ),
    );
    final RelayPairingSession? pending = _pairingSession;
    _pairingSession = null;
    if (pending != null && !linked) {
      unawaited(pending.cancel());
    }
    if (!mounted || !linked) return;
    await _loadAll(preserveMessage: false);
    if (!mounted) return;
    AppToast.show(context, message: '已连上电脑');
  }

  /// 调试构建下的取证入口：四空态各一页 + 配对向导六步各一帧。
  void _openDebugEvidence() {
    final NavigatorState navigator = Navigator.of(context);
    unawaited(
      AppBottomSheet.show<void>(
        context,
        title: '四空态与配对六步取证',
        subtitle: '仅调试构建可见',
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (final _EmptyStateKind kind in _EmptyStateKind.values)
                if (kind != _EmptyStateKind.none)
                  PartnerActionRow(
                    title: '空态：${_emptyStateLabel(kind)}',
                    onTap: () {
                      navigator.pop();
                      unawaited(
                        navigator.push(
                          MaterialPageRoute<void>(
                            builder: (_) => RemoteConnectionPage(
                              portProvider: widget.portProvider,
                              prefs: widget.prefs,
                              backendFactory: widget.backendFactory,
                              onOpenWorkbench: () => navigator.pop(),
                              debugEmptyState: kind.name,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
              for (final PairingStep step in PairingStep.values)
                PartnerActionRow(
                  title: '配对：${_pairingStepLabel(step)}',
                  onTap: () {
                    navigator.pop();
                    unawaited(_openPairingAt(step));
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _emptyStateLabel(_EmptyStateKind kind) => switch (kind) {
    _EmptyStateKind.notConfigured => '还没有配置电脑',
    _EmptyStateKind.failed => '这次没连上',
    _EmptyStateKind.addedNotConnected => '电脑还没连上',
    _EmptyStateKind.connectedNoSessions => '电脑已连上，还没有会话',
    _EmptyStateKind.none => '无',
  };

  String _pairingStepLabel(PairingStep step) => switch (step) {
    PairingStep.scan => '第一步 扫码或粘贴',
    PairingStep.verifyHost => '第二步 确认是这台电脑',
    PairingStep.confirmCode => '第三步 输入配对码',
    PairingStep.link => '第四步 正在建立链路',
    PairingStep.probe => '第五步 正在测速',
    PairingStep.done => '第六步 配对完成',
    PairingStep.failed => '失败终态',
  };

  /// 直接从配对向导的某一步打开（仅取证用，回调给空实现）。
  Future<void> _openPairingAt(PairingStep step) async {
    const RemotePairingHost host = RemotePairingHost(
      hostId: 'debug-host',
      name: 'THE-CHOSEN-ONE-3',
      platform: 'win32',
      address: '192.168.1.24:8443',
    );
    final bool done = await showRemotePairingSheet(
      context,
      widget: RemotePairingSheet(
        onScan: () async => 'dsh://pair?host=debug-host&code=123456',
        onVerifyHost: (String payload) async => host,
        onConfirmCode: (RemotePairingHost h, String code) async => true,
        onLink: (RemotePairingHost h) async {},
        onProbe: (RemotePairingHost h) async =>
            const RemotePairingProbe(latencyMs: 12, pathLabel: 'LAN'),
        relaySupportsPairing: _supportsPairing,
        initialStep: step,
        debugHost: host,
        debugProbe: step == PairingStep.probe || step == PairingStep.done
            ? const RemotePairingProbe(latencyMs: 12, pathLabel: 'LAN')
            : null,
      ),
    );
    if (!mounted || !done) return;
    AppToast.show(context, message: '已连上电脑');
  }

  /// 调试构建下把 [RemoteConnectionPage.debugPairingStep] 翻成枚举；其余返回 null。
  PairingStep? _debugPairingStep() {
    if (!kDebugMode) return null;
    final String? raw = widget.debugPairingStep;
    if (raw == null || raw.isEmpty) return null;
    for (final PairingStep step in PairingStep.values) {
      if (step.name == raw) return step;
    }
    return null;
  }

  /// 先翻相册（不用对准），拿不到再开相机。
  Future<String?> _scanPairingPayload() async {
    if (RemoteConnectionPage.debugForceCameraPaneOnly) {
      if (!mounted) return null;
      return _payloadFromCamera();
    }
    final String? fromGallery = await _payloadFromGallery();
    if (fromGallery != null && fromGallery.isNotEmpty) return fromGallery;
    if (!mounted) return null;
    return _payloadFromCamera();
  }

  Future<String?> _payloadFromGallery() async {
    try {
      final XFile? file = await _imagePicker.pickImage(
        source: ImageSource.gallery,
      );
      if (file == null) return null;
      final BarcodeCapture? capture = await MobileScannerController()
          .analyzeImage(file.path);
      final List<Barcode> codes = capture?.barcodes ?? const <Barcode>[];
      if (codes.isEmpty) return null;
      final String? raw = codes.first.rawValue;
      if (raw == null || raw.isEmpty) return null;
      return raw;
    } on Object {
      return null;
    }
  }

  Future<String?> _payloadFromCamera() {
    return AppBottomSheet.show<String>(
      context,
      title: '扫描电脑二维码',
      subtitle: '对准电脑端显示的配对二维码',
      child: _QrCameraPane(
        onDetected: (String code) => Navigator.of(context).pop(code),
      ),
    );
  }

  /// 把扫到或粘贴来的串解析成电脑身份；失败时记下原因给空态用。
  Future<RemotePairingHost?> _resolvePairingHost(String payload) async {
    final RemoteConnectionBackend? backend = _backend;
    if (backend == null) return null;
    try {
      final RelayPairingOffer offer = await backend.resolvePairing(payload);
      _pairingOffer = offer;
      _pairingSession = null;
      _pairedHost = null;
      return RemotePairingHost(
        hostId: _hostIdOf(offer),
        name: offer.hostName,
        platform: offer.hostPlatform,
        address: offer.server,
      );
    } on Object catch (error) {
      _markPairingFailure(error);
      return null;
    }
  }

  String _hostIdOf(RelayPairingOffer offer) {
    final Object token = offer.token;
    return token is String ? token : token.toString();
  }

  /// 确认这一步：本工程的码由手机展示、电脑端输入，这里等电脑端确认结果。
  Future<bool> _confirmPairingCode(RemotePairingHost host, String code) async {
    final RemoteConnectionBackend? backend = _backend;
    final RelayPairingOffer? offer = _pairingOffer;
    if (backend == null || offer == null) return false;
    if (code.trim().isEmpty) return false;
    if (_hostIdOf(offer) != host.hostId) return false;
    try {
      RelayPairingSession? session = _pairingSession;
      if (session == null) {
        session = await backend.claimPairing(offer);
        _pairingSession = session;
      }
      final RelayHost paired = await session.completed.timeout(
        _pairingConfirmTimeout,
      );
      _pairedHost = paired;
      return true;
    } on TimeoutException {
      return false;
    } on Object catch (error) {
      _pairingSession = null;
      _markPairingFailure(error);
      return false;
    }
  }

  /// 向导判定「已连上」以链路状态为准；没连上就让向导如实报失败。
  Future<void> _linkPairingHost(RemotePairingHost host) async {
    RelayHost? known = _pairedHost;
    if (known == null || known.id != host.hostId) {
      known = null;
      for (final RelayHost candidate in _hosts) {
        if (candidate.id == host.hostId) {
          known = candidate;
          break;
        }
      }
    }
    final RelayHost target =
        known ??
        RelayHost(
          id: host.hostId,
          name: host.name,
          online: true,
          platform: host.platform,
        );
    await _connectHost(target);
    if (!mounted) return;
    if (_linkState != HostLinkState.connected) {
      throw StateError('pairing link did not open');
    }
  }

  /// 测速：拿不到往返时间就返回 null，让向导显示「没测出来」。
  Future<RemotePairingProbe?> _probePairingHost(RemotePairingHost host) async {
    final RemoteConnectionBackend? backend = _backend;
    if (backend == null) return null;
    try {
      final RemoteNetworkStatus? status = await backend.inspectNetwork();
      final Duration? rtt = status?.roundTripTime;
      if (rtt == null) return null;
      final String rawPath = status?.path?.name ?? _linkPath;
      return RemotePairingProbe(
        latencyMs: rtt.inMilliseconds,
        pathLabel: formatRemotePathBadge(rawPath),
      );
    } on Object {
      return null;
    }
  }

  void _markPairingFailure(Object error) {
    if (!mounted) return;
    final _ConnectFailureKind kind;
    if (error is RelayPairingError) {
      if (error.kind == RelayPairingErrorKind.cancelled) return;
      kind = switch (error.kind) {
        RelayPairingErrorKind.unsupported ||
        RelayPairingErrorKind.otherServer ||
        RelayPairingErrorKind.identityMismatch ||
        RelayPairingErrorKind.accountConflict =>
          _ConnectFailureKind.incompatible,
        RelayPairingErrorKind.invalidCode ||
        RelayPairingErrorKind.expired ||
        RelayPairingErrorKind.codeRejected ||
        RelayPairingErrorKind.cancelled ||
        RelayPairingErrorKind.network ||
        RelayPairingErrorKind.other => _ConnectFailureKind.network,
      };
    } else {
      kind = _ConnectFailureKind.network;
    }
    final String hint;
    if (error is RelayPairingError &&
        error.kind == RelayPairingErrorKind.expired) {
      hint = '配对码有时效，让电脑端重新生成一个再扫。';
    } else if (kind == _ConnectFailureKind.incompatible) {
      hint = '两边版本对不上，先把电脑端更新到同一版本，再重新配对。';
    } else {
      hint = '重新扫一次电脑上的配对码，或者让电脑端重新生成一个。';
    }
    _updateState(() {
      _lastFailure = _ConnectFailure(
        kind,
        retry: () => unawaited(_openPairingWizard()),
        hint: hint,
      );
    });
  }

  Widget _buildPairingCard(PartnerTokenColors tokens) {
    final bool needsServer = _serverUrl.isEmpty;
    final String copy;
    if (needsServer) {
      copy = '请先设置服务器地址，再配对电脑。';
    } else if (!_supportsPairing) {
      copy = '当前服务器不支持扫码配对。你仍可在下方通过账号登录或切换服务器来连接电脑。';
    } else {
      copy = '在电脑端打开配对页，手机扫一扫或粘贴配对链接，按向导一步步走完即可。';
    }
    return RemotePaperItem(
      divided: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '配对一台电脑',
            style: TextStyle(
              fontSize: PartnerTypography.bodyLarge,
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            copy,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          // 同一动作只有一种呈现（契约 §8.12g.9）：需要先填服务器时它是
          // 这一屏唯一的主推进动作；已配好时它退到菜单里，不再与主按钮并排。
          if (needsServer)
            AppButton(
              label: '设置服务器地址',
              icon: AppIcons.remoteHost,
              width: AppButtonWidth.fill,
              onPressed: _busy ? null : () => unawaited(_editServer()),
            )
          else
            AppButton(
              label: '配对一台电脑',
              icon: AppIcons.scan,
              variant: _hosts.isEmpty
                  ? AppButtonVariant.primary
                  : AppButtonVariant.neutral,
              width: AppButtonWidth.fill,
              onPressed: (_backend == null || _busy)
                  ? null
                  : () => unawaited(_openPairingWizard()),
            ),
        ],
      ),
    );
  }
}

class _QrCameraPane extends StatefulWidget {
  const _QrCameraPane({required this.onDetected});

  final ValueChanged<String> onDetected;

  @override
  State<_QrCameraPane> createState() => _QrCameraPaneState();
}

class _QrCameraPaneState extends State<_QrCameraPane> {
  final MobileScannerController _controller = MobileScannerController();
  bool _done = false;

  @override
  void dispose() {
    unawaited(_controller.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ClipSmoothRect(
      borderRadius: BorderRadius.circular(context.shape.dialogInnerBlock),
      child: AspectRatio(
        aspectRatio: 1,
        child: MobileScanner(
          controller: _controller,
          onDetect: (BarcodeCapture capture) {
            if (_done) return;
            final String? value = capture.barcodes.firstOrNull?.rawValue;
            if (value == null || value.trim().isEmpty) return;
            _done = true;
            widget.onDetected(value.trim());
          },
        ),
      ),
    );
  }
}

/// 配对向导等待电脑端确认的上限：超时就当这一步没通过。
const Duration _pairingConfirmTimeout = Duration(seconds: 120);
