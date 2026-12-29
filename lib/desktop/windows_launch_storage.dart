part of 'windows_launch.dart';

Duration? _controlWait(String action) => switch (action) {
  // Copying and verifying a large library can outlive a fixed deadline.
  // The pipe still detects a lost peer and bounds partial frames.
  'confirmMove' => null,
  'open' ||
  'create' ||
  'preview' ||
  'previewMove' ||
  'upgrade' ||
  'previewUpgrade' ||
  'workspacePreview' ||
  'workspaceConfirm' ||
  'workspaceResume' => const Duration(minutes: 5),
  _ => _timeout,
};

DirectoryPreview _directoryPreview(RpcValues data) => (
  destination: data['destination'] as String,
  available: data['available'] as int,
  peak: data['peak'] as int,
);

// The same versioned, read-only check is required for an interrupted switch.
const MigrationValidation _moveValidation = (
  id: 'windows-desktop-v1',
  check: checkDesktopDatabases,
);

/// One verified window owns the latest estimate. Never accept a location on
/// confirmation, even if the approval itself matches.
final class _MoveControl {
  _MoveControl(this.storage, this.sandbox);
  final DesktopStorage storage;
  final Directory? sandbox;
  ({String approval, StorageEstimate estimate})? _pending;

  Future<RpcValues> preview(RpcValues request, int clientPid) async {
    _pending = null;
    final parent = request['parent'];
    if (request.length != 2 || parent is! String) {
      return {'error': 'invalid-path'};
    }
    final folder = Directory(parent);
    // A smoke child cannot choose a path. In-process tests stay in their sandbox.
    if (sandbox != null &&
        (clientPid != pid || folder.parent.path != sandbox!.path)) {
      return {'error': 'invalid-path'};
    }
    try {
      final estimate = await storage.estimate(folder);
      final approval = _uuid.v4();
      _pending = (approval: approval, estimate: estimate);
      return {
        'approval': approval,
        'destination': estimate.destination.path,
        'available': estimate.availableBytes,
        'peak': estimate.peakBytes,
      };
    } on Object catch (error) {
      // A rejected target is retryable. If the source failed verification,
      // root throws and the owner must shut down before replying.
      storage.root;
      return {'error': error is StorageFailure ? error.code : 'path-unusable'};
    }
  }

  StorageEstimate take(RpcValues request) {
    final pending = _pending;
    _pending = null;
    if (pending == null ||
        request.length != 2 ||
        request['approval'] != pending.approval) {
      throw const StorageFailure('move-not-approved');
    }
    if (!pending.estimate.fits) throw const StorageFailure('space');
    return pending.estimate;
  }
}

Future<void> _stopped(
  WindowsNamedPipe control, {
  bool moved = false,
  String? error,
}) async {
  try {
    await _send(control, {
      'state': moved ? 'moved' : 'stopped',
      'error': ?error,
    });
    await control.readExact(1, const Duration(milliseconds: 600));
  } on PipeFailure {
    /* The initiating window closed. */
  }
}

Future<bool> _serveOpenStorage(
  WindowsNamedPipe control,
  DesktopStorage storage,
  String device,
  SmokePeers? peers,
  Directory? sandbox,
) async {
  StorageEstimate? move;
  DesktopCompanionHost? companion;
  DesktopPartnerLinkControl? phones;
  final notes = await DesktopNotes.open(storage);
  try {
    final leads = await DesktopLeads.open(storage);
    try {
      final DesktopAppIconRpc appIcons = await DesktopAppIconRpc.open(storage);
      final DesktopWorkspaces workspaces = DesktopWorkspaces.open(storage);
      final DesktopWork work = DesktopWork.open(
        database: leads.database,
        scope: (account: leads.scope.account, persona: leads.scope.persona),
        channel: desktopChannel,
        user: storage.userId,
        device: device,
      );
      try {
        companion = await DesktopCompanionHost.open(
          storage: storage,
          device: device,
          leads: leads,
          notes: notes,
          work: work,
          workspaces: workspaces,
        );
        if (peers == null) {
          phones = _phoneService(storage, leads, companion);
          unawaited(phones.restore());
        }
        while (true) {
          final exit = await _window(
            control,
            storage,
            notes,
            leads,
            appIcons,
            workspaces,
            work,
            companion,
            phones,
            peers,
            sandbox,
          );
          if (exit != null) {
            move = exit.move;
            break;
          }
          control.disconnect();
          if (!await _accept(control, peers, resident: true)) return false;
          final open = await _read(control, _timeout);
          if (open.length != 1 || open['action'] != 'open') {
            throw const StorageFailure('unexpected-request');
          }
        }
      } finally {
        await phones?.close();
        await companion?.close();
        await work.close();
        await workspaces.close();
      }
    } finally {
      await leads.close();
    }
  } finally {
    await notes.close();
  }
  if (move == null) return false;
  // Both listeners and every business database are closed. The storage
  // lease still belongs to runDesktopBackground until this callback returns.
  try {
    await storage.migrate(
      move.destination.parent,
      preview: move,
      quiesce: () async => !companion!.busy,
      validation: _moveValidation,
    );
    return true;
  } on FileSystemException {
    throw const StorageFailure('move-failed');
  }
}

// This identity belongs to the background service, never to a departed window.
DesktopPartnerLinkControl _phoneService(
  DesktopStorage storage,
  DesktopLeads leads,
  DesktopCompanionHost companion,
) {
  final identity = LocalRpcIdentity(
    channel: storage.channel,
    instanceId: _uuid.v4(),
    clientId: _uuid.v4(),
    serverPid: pid,
    clientPid: pid,
  );
  final partnerLinkStore = PlatformPartnerLinkSecretStore.device();
  final account = DesktopAccount(partnerLinkStore, desktopChannel.name);
  final online = remotePartnerLinkAccountProvider(
    account.currentPartnerHostUser,
  );
  late final NearbyDeviceLink nearby;
  Future<PartnerLinkAccountContext?> partnerLinkAccountProvider() async {
    // QR pairing establishes independent installation trust. A server
    // supplements that relationship and never replaces the local identity.
    if (await account.read('linkMode') == 'account') return online();
    return nearby.host();
  }

  final service = PartnerLinkService(
    store: partnerLinkStore,
    deviceLabel: Platform.localHostname,
    devicePlatform: 'windows',
    appChannel: desktopChannel.name,
    accountProvider: partnerLinkAccountProvider,
  );
  nearby = NearbyDeviceLink(service);
  return DesktopPartnerLinkControl(
    hostAccount: account,
    service: service,
    store: partnerLinkStore,
    accountProvider: partnerLinkAccountProvider,
    workShare: DesktopWorkShare(
      service,
      () => companion.phoneBoard(identity),
      listenRemote: (pairing) => DesktopPartnerGateway.listen(account, pairing),
      onConnect: (preview) => companion.connectPhone(
        preview,
        identity,
        leads,
        hostAccount: account,
      ),
    ),
  );
}
