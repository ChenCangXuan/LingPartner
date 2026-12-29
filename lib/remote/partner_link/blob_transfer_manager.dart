part of 'blob_transfer.dart';

/// 附件收发与预算、保留策略的统一入口。
final class BlobTransferManager {
  BlobTransferManager({
    required this.authority,
    required Directory storageRoot,
    BlobTrafficPolicy policy = const BlobTrafficPolicy(),
    BlobTrafficLedger? ledger,
    int maxFrameBytes = kBlobDefaultMaxFrameBytes,
    DateTime Function()? clock,
    this.freeDiskBytes,
    this.cloudBalanceProvider,
    this.logger,
    this.temporaryTtl = const Duration(hours: 24),
  }) : _storageRoot = storageRoot,
       _policy = policy,
       ledger = ledger ?? BlobTrafficLedger(policy: policy),
       _localMaxFrameBytes = maxFrameBytes,
       _clock = clock ?? DateTime.now,
       _storage = _BlobStorage(storageRoot) {
    if (maxFrameBytes < kBlobMinFrameBytes) {
      throw ArgumentError.value(maxFrameBytes, 'maxFrameBytes');
    }
  }

  final SyncAuthorityPort authority;
  final Directory _storageRoot;
  final BlobTrafficPolicy _policy;
  final BlobTrafficLedger ledger;
  final int _localMaxFrameBytes;
  final DateTime Function() _clock;
  final Future<int?> Function()? freeDiskBytes;
  final BlobCloudBalanceProvider? cloudBalanceProvider;
  final void Function(BlobTransferLogEntry entry)? logger;
  final Duration temporaryTtl;
  final _BlobStorage _storage;

  final Map<String, _BlobLease> _leases = <String, _BlobLease>{};
  final Map<String, List<BlobRange>> _peerRanges = <String, List<BlobRange>>{};
  final List<_QueuedPriorityFrame> _priorityQueue = <_QueuedPriorityFrame>[];
  final List<BlobPriorityMessage> _priorityInbox = <BlobPriorityMessage>[];
  final List<BlobReference> _references = <BlobReference>[];
  bool _referencesLoaded = false;
  bool _closed = false;

  Directory get storageRoot => _storageRoot;

  BlobTrafficPolicy get policy => _policy;

  int get maxFrameBytes => _localMaxFrameBytes;

  int get temporaryTtlMs => temporaryTtl.inMilliseconds;

  bool get isClosed => _closed;

  List<BlobPriorityMessage> get receivedPriorityMessages =>
      List<BlobPriorityMessage>.unmodifiable(_priorityInbox);

  Future<void> close() async {
    _closed = true;
    _leases.clear();
    _priorityQueue.clear();
  }

  /// 对端发起握手：协商版本与单帧上限，记下这条已鉴别连接的租约。
  Future<BlobHandshakeResult> handleHello(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) => _handleBlobHello(this, connection, raw);

  /// 处理一条对端附件协议帧。未握手、撤权、署名不符都返回拒绝码。
  Future<BlobTransferReceipt> handleFrame(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) => _receiveBlobFrame(this, connection, raw);

  Future<List<BlobRange>> receivedRanges(String scope, String blobId) =>
      _blobReceivedRanges(this, scope, blobId);

  Future<BlobTransferStatus> status(String scope, String blobId) =>
      _blobStatus(this, scope, blobId);

  Future<File?> originalFile(String scope, String blobId) async {
    final File file = _storage.originalFile(scope, blobId);
    return await file.exists() ? file : null;
  }

  Future<File?> previewFile(String scope, String originalBlobId) async {
    final File file = _storage.previewFile(
      scope,
      blobPreviewIdOf(originalBlobId),
    );
    return await file.exists() ? file : null;
  }

  Future<Uint8List?> readOriginal(String scope, String blobId) async {
    final File? file = await originalFile(scope, blobId);
    return await file?.readAsBytes();
  }

  Future<Uint8List?> readPreview(String scope, String originalBlobId) async {
    final File? file = await previewFile(scope, originalBlobId);
    return await file?.readAsBytes();
  }

  Future<BlobTransferResult> sendBlob({
    required DeviceSyncConnection connection,
    required BlobManifest manifest,
    required File source,
    required BlobFrameSender sender,
    required BlobLinkPath actualPath,
    bool automatic = true,
    bool manual = false,
    bool userConfirmedRelay = false,
    bool allowRestrictedOriginal = false,
    List<BlobRange>? peerReceivedRanges,
    bool usePeerAckRanges = false,
    int maxFrameAttempts = 1,
    void Function(Map<String, Object?> frame)? onFrameSent,
  }) => _sendBlobFrames(
    this,
    connection: connection,
    manifest: manifest,
    source: source,
    sender: sender,
    actualPath: actualPath,
    automatic: automatic,
    manual: manual,
    userConfirmedRelay: userConfirmedRelay,
    allowRestrictedOriginal: allowRestrictedOriginal,
    peerReceivedRanges: peerReceivedRanges,
    usePeerAckRanges: usePeerAckRanges,
    maxFrameAttempts: maxFrameAttempts,
    onFrameSent: onFrameSent,
  );

  /// 预览走独立标识与存储位置，先到不代表原件已到。
  Future<BlobTransferResult> sendPreview({
    required DeviceSyncConnection connection,
    required String originalBlobId,
    required String scope,
    required List<int> previewBytes,
    required BlobFrameSender sender,
    required BlobLinkPath actualPath,
    String mediaType = 'application/octet-stream', // endpoint-exempt: 标准 MIME 类型
    int maxFrameAttempts = 1,
    void Function(Map<String, Object?> frame)? onFrameSent,
  }) {
    final BlobManifest preview = buildBlobManifest(
      blobId: blobPreviewIdOf(originalBlobId),
      mediaType: mediaType,
      bytes: previewBytes,
      scope: scope,
      role: BlobRole.preview,
      createdAt: _clock(),
    );
    return _sendBlobFrames(
      this,
      connection: connection,
      manifest: preview,
      sourceBytes: previewBytes,
      sender: sender,
      actualPath: actualPath,
      automatic: true,
      manual: true,
      maxFrameAttempts: maxFrameAttempts,
      onFrameSent: onFrameSent,
    );
  }

  /// 只读估算：上传前给出实际云出站预计与是否需要先等直连。
  Future<BlobTransferEstimate> estimateTransfer(
    BlobManifest manifest, {
    required BlobLinkPath actualPath,
    int? maxFrameBytes,
    DateTime? now,
  }) async {
    final int frameLimit = _negotiatedOrLocalFrameLimit(this, maxFrameBytes);
    final ({int frames, int wireBytes}) estimate = _estimateFrames(
      manifest,
      maxFrameBytes: frameLimit,
      withOffer: true,
    );
    final BlobBudgetState state = await budgetState(now: now);
    return BlobTransferEstimate(
      blobId: manifest.blobId,
      scope: manifest.scope,
      path: actualPath,
      contentBytes: manifest.length,
      estimatedWireBytes: estimate.wireBytes,
      frameCount: estimate.frames,
      requiresDirectPreference:
          manifest.role != BlobRole.preview &&
          manifest.length > _policy.relayLargeThresholdBytes &&
          actualPath.isRelay,
      requiresBudgetWarning: state.warning,
      budgetPaused: state.originalsPaused,
    );
  }

  Future<BlobBudgetState> budgetState({DateTime? now}) async {
    final int staging = await _storage.stagingBytes();
    int? free;
    final Future<int?> Function()? probe = freeDiskBytes;
    if (probe != null) {
      try {
        free = await probe();
      } on Object {
        free = null;
      }
    }
    return ledger.snapshot(
      now: now ?? _clock(),
      stagingBytes: staging,
      freeDiskBytes: free,
    );
  }

  Future<BlobCloudBalance> cloudBalance() async {
    final BlobCloudBalanceProvider? provider = cloudBalanceProvider;
    if (provider == null) {
      final BlobCloudBalance unknown = const BlobCloudBalance.unknown();
      _emitLog('cloud_balance', code: BlobTransferCode.ok);
      return unknown;
    }
    try {
      final BlobCloudBalance balance = await provider.read();
      _emitLog('cloud_balance', code: BlobTransferCode.ok);
      return balance;
    } on Object {
      final BlobCloudBalance unknown = const BlobCloudBalance.unknown();
      _emitLog('cloud_balance', code: BlobTransferCode.unavailable);
      return unknown;
    }
  }

  /// 把高优先级小事件排到原件分片之前，并在分片间穿插发送。
  void enqueuePriorityMessage({
    required BlobHighPriorityKind kind,
    required Map<String, Object?> payload,
    String? blobId,
  }) {
    _priorityQueue.add(
      _QueuedPriorityFrame(
        kind: kind,
        payload: Map<String, Object?>.of(payload),
        blobId: blobId,
      ),
    );
  }

  Future<int> drainPriorityQueue({
    required DeviceSyncConnection connection,
    required BlobFrameSender sender,
    required BlobLinkPath actualPath,
  }) => _drainBlobPriorityQueue(
    this,
    connection: connection,
    sender: sender,
    actualPath: actualPath,
  );

  Future<BlobTransferResult> sendPriorityMessage({
    required DeviceSyncConnection connection,
    required BlobFrameSender sender,
    required BlobLinkPath actualPath,
    required BlobHighPriorityKind kind,
    required Map<String, Object?> payload,
  }) async {
    enqueuePriorityMessage(kind: kind, payload: payload);
    final int sent = await drainPriorityQueue(
      connection: connection,
      sender: sender,
      actualPath: actualPath,
    );
    return BlobTransferResult(
      code: sent > 0 ? BlobTransferCode.ok : BlobTransferCode.invalid,
      frames: sent,
    );
  }

  Future<void> retain({
    required String scope,
    required String blobId,
    required BlobReferenceKind kind,
    required String refId,
  }) => _retainBlobReference(
    this,
    scope: scope,
    blobId: blobId,
    kind: kind,
    refId: refId,
  );

  Future<bool> release({
    required String scope,
    required String blobId,
    required BlobReferenceKind kind,
    required String refId,
  }) => _releaseBlobReference(
    this,
    scope: scope,
    blobId: blobId,
    kind: kind,
    refId: refId,
  );

  Future<List<BlobReference>> referencesFor(String scope, String blobId) =>
      _blobReferencesFor(this, scope, blobId);

  Future<BlobCleanupReport> cleanup({DateTime? now}) =>
      _cleanupBlobStorage(this, now: now);

  Future<BlobTransferResult> deleteVersion(
    String scope,
    String blobId, {
    bool force = false,
  }) => _deleteBlobVersion(this, scope, blobId, force: force);

  void _emitLog(
    String event, {
    String? blobId,
    int bytes = 0,
    String digestShort = '',
    required BlobTransferCode code,
  }) {
    final void Function(BlobTransferLogEntry entry)? sink = logger;
    if (sink == null) return;
    sink(
      BlobTransferLogEntry(
        event: event,
        blobId: blobId,
        bytes: bytes,
        digestShort: digestShort,
        code: code,
      ),
    );
  }
}

final class _QueuedPriorityFrame {
  const _QueuedPriorityFrame({
    required this.kind,
    required this.payload,
    this.blobId,
  });

  final BlobHighPriorityKind kind;
  final Map<String, Object?> payload;
  final String? blobId;
}
