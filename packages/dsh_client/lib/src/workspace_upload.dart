/// A file published by the Host into the session's current workspace.
/// Unlike a staged attachment, it has no file receipt to pass to a prompt.
class WorkspaceUploadedFile {
  const WorkspaceUploadedFile({
    required this.name,
    required this.path,
    required this.bytes,
    this.instant = false,
    this.deduplicated = false,
    this.reused = false,
    this.ownerId,
    this.sha256,
  });

  final String name;
  final String path;
  final int bytes;
  final bool instant;
  final bool deduplicated;
  final bool reused;

  /// 这一项上传的归属标识：撤销时凭它证明「这次选的就是这一份」。
  /// 空表示本次没有申请归属（例如旧电脑不支持），此时不允许按草稿撤销。
  final String? ownerId;

  /// 内容摘要（十六进制），撤销时与归属标识一起校验。
  final String? sha256;
}

/// One mounted read-only attachment item returned by `partner.attachments.list`.
class SessionAttachmentItem {
  const SessionAttachmentItem({
    required this.name,
    required this.path,
    required this.bytes,
    required this.bucket,
    this.sha256 = '',
    this.sessionId = '',
    this.sourceSessionId,
    this.uploadedAtMs = 0,
    this.state = 'mounted',
  });

  final String name;
  final String path;
  final int bytes;
  final String bucket;
  final String sha256;
  final String sessionId;
  final String? sourceSessionId;
  final int uploadedAtMs;
  final String state;

  DateTime? get uploadedAt =>
      uploadedAtMs > 0 ? DateTime.fromMillisecondsSinceEpoch(uploadedAtMs) : null;

  static SessionAttachmentItem? fromJson(
    Object? json, {
    String? fallbackBucket,
    String? fallbackSessionId,
    String? fallbackState,
  }) {
    if (json is! Map) return null;
    final map = json.map((k, v) => MapEntry(k.toString(), v));
    final name = map['name'];
    if (name is! String || name.isEmpty) return null;
    final rawBucket = map['bucket'];
    final bucket = rawBucket is String && rawBucket.isNotEmpty ? rawBucket : (fallbackBucket ?? '');
    final rawPath = map['path'];
    final path = rawPath is String && rawPath.isNotEmpty
        ? rawPath
        : (bucket.isNotEmpty ? '.dsh-uploads/$bucket/$name' : name);
    final rawBytes = map['bytes'];
    final bytes = rawBytes is int ? rawBytes : (rawBytes is num ? rawBytes.toInt() : 0);
    final rawSha = map['sha256'];
    final sha256 = rawSha is String ? rawSha : '';
    final rawSessionId = map['sessionId'];
    final sessionId =
        rawSessionId is String && rawSessionId.isNotEmpty ? rawSessionId : (fallbackSessionId ?? '');
    final rawSource = map['sourceSessionId'];
    final sourceSessionId = rawSource is String && rawSource.isNotEmpty ? rawSource : null;
    final rawUploadedAt = map['uploadedAtMs'] ?? map['uploadedAt'];
    final uploadedAtMs =
        rawUploadedAt is int ? rawUploadedAt : (rawUploadedAt is num ? rawUploadedAt.toInt() : 0);
    final rawState = map['state'];
    final state =
        rawState is String && rawState.isNotEmpty ? rawState : (fallbackState ?? 'mounted');
    return SessionAttachmentItem(
      name: name,
      path: path,
      bytes: bytes,
      bucket: bucket,
      sha256: sha256,
      sessionId: sessionId,
      sourceSessionId: sourceSessionId,
      uploadedAtMs: uploadedAtMs,
      state: state,
    );
  }
}

/// Read-only list of mounted workspace attachments for a session
/// (`partner.attachments.list`).
class SessionAttachmentsResult {
  SessionAttachmentsResult({
    required this.sessionId,
    required List<SessionAttachmentItem> items,
    this.workspaceRoot,
  }) : items = List<SessionAttachmentItem>.unmodifiable(items);

  factory SessionAttachmentsResult.fromJson(
    Object? json, {
    String fallbackSessionId = '',
  }) {
    if (json is! Map) {
      return SessionAttachmentsResult(sessionId: fallbackSessionId, items: const []);
    }
    final map = json.map((k, v) => MapEntry(k.toString(), v));
    final rawSessionId = map['sessionId'];
    final sessionId =
        rawSessionId is String && rawSessionId.isNotEmpty ? rawSessionId : fallbackSessionId;
    final workspaceRoot = map['workspaceRoot'] is String ? map['workspaceRoot']! as String : null;
    final parsed = <SessionAttachmentItem>[];

    final rawBuckets = map['buckets'];
    if (rawBuckets is List) {
      for (final entry in rawBuckets) {
        if (entry is! Map) continue;
        final b = entry.map((k, v) => MapEntry(k.toString(), v));
        final bState = b['state'] is String ? b['state']! as String : 'mounted';
        if (bState != 'mounted') continue;
        final bucketName = b['bucket'] is String ? b['bucket']! as String : '';
        final bSession = b['sessionId'] is String ? b['sessionId']! as String : sessionId;
        final files = b['files'];
        if (files is List) {
          for (final f in files) {
            final item = SessionAttachmentItem.fromJson(
              f,
              fallbackBucket: bucketName,
              fallbackSessionId: bSession,
              fallbackState: bState,
            );
            if (item != null && item.state == 'mounted') parsed.add(item);
          }
        } else if (files is Map) {
          for (final fileEntry in files.entries) {
            if (fileEntry.value is! Map) continue;
            final fMap = <String, Object?>{
              'name': fileEntry.key.toString(),
              ...(fileEntry.value as Map).map((k, v) => MapEntry(k.toString(), v)),
            };
            final item = SessionAttachmentItem.fromJson(
              fMap,
              fallbackBucket: bucketName,
              fallbackSessionId: bSession,
              fallbackState: bState,
            );
            if (item != null && item.state == 'mounted') parsed.add(item);
          }
        }
      }
    }

    final rawItems = map['items'];
    if (parsed.isEmpty && rawItems is List) {
      for (final entry in rawItems) {
        final item = SessionAttachmentItem.fromJson(
          entry,
          fallbackSessionId: sessionId,
        );
        if (item != null && item.state == 'mounted') parsed.add(item);
      }
    }

    return SessionAttachmentsResult(
      sessionId: sessionId,
      workspaceRoot: workspaceRoot,
      items: parsed,
    );
  }

  final String sessionId;
  final String? workspaceRoot;
  final List<SessionAttachmentItem> items;

  bool get isEmpty => items.isEmpty;
  bool get isNotEmpty => items.isNotEmpty;

  /// Items grouped by [SessionAttachmentItem.bucket] in encounter order.
  Map<String, List<SessionAttachmentItem>> get byBucket {
    final grouped = <String, List<SessionAttachmentItem>>{};
    for (final item in items) {
      grouped.putIfAbsent(item.bucket, () => <SessionAttachmentItem>[]).add(item);
    }
    return Map<String, List<SessionAttachmentItem>>.unmodifiable({
      for (final entry in grouped.entries)
        entry.key: List<SessionAttachmentItem>.unmodifiable(entry.value),
    });
  }
}

/// Optional carrier support for uploading directly to a session's workspace.
abstract interface class WorkspaceUploadCarrier {
  /// Capability of the current authenticated connection, never a cached Host.
  bool get supportsWorkspaceUpload;

  /// Whether the live connection supports scoped CAS vault uploads
  /// (`workspace.upload.scoped.v1`).
  bool get supportsScopedUpload => false;

  /// Absolute protocol ceiling; the Host can enforce a smaller live limit.
  int get maxWorkspaceUploadBytes;

  Future<WorkspaceUploadedFile> uploadWorkspaceFile(
    String sessionId,
    List<int> bytes, {
    required String name,
    String? placement,
    String? ownerId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  });
}

/// Optional carrier support for listing and removing currently mounted session
/// attachments (`partner.attachments.list`, `partner.attachments.remove`).
abstract interface class SessionAttachmentsCarrier {
  bool get supportsAttachmentsList;

  bool get supportsAttachmentsRemove => false;

  /// Whether the live Host can revoke a still-unsent draft upload on proof of
  /// ownership (`partner.attachments.revoke`).
  bool get supportsAttachmentsRevoke => false;

  Future<SessionAttachmentsResult> listSessionAttachments(String sessionId);

  Future<bool> removeSessionAttachment(String sessionId, String path);

  /// Revokes one draft upload, proving it is the exact item this device picked.
  ///
  /// Returns the Host's verdict; `not_found` and the refusal reasons are
  /// ordinary outcomes, not errors, so a retry queue can decide to stop.
  Future<AttachmentRevokeOutcome> revokeDraftAttachment({
    required String sessionId,
    required String path,
    required String ownerId,
    required String sha256,
  }) async => const AttachmentRevokeOutcome(
    removed: false,
    reason: 'unsupported',
  );

  /// Marks uploads as already delivered so a late revoke cannot delete them.
  Future<int> markAttachmentsSent({
    required String sessionId,
    required List<String> paths,
  }) async => 0;
}

/// 一次撤销请求的结果。
///
/// `reason` 是电脑端给的原话：`not_found`、`already_sent`、`owner_mismatch`、
/// `content_changed`、`superseded`、`busy`、`unsafe`、`unsupported`。
/// 前几种代表「不要再试了」，`busy` 与网络失败才值得重试。
class AttachmentRevokeOutcome {
  const AttachmentRevokeOutcome({
    required this.removed,
    this.reason = '',
    this.freedBlob = false,
    this.freedBytes = 0,
  });

  final bool removed;
  final String reason;
  final bool freedBlob;
  final int freedBytes;

  /// 这条待办是否已经没有必要再重试。
  bool get isSettled => removed || !isRetryableReason(reason);

  /// 只有电脑明确说「忙」或根本没给理由（网络半途）时才值得再来一次。
  static bool isRetryableReason(String reason) =>
      reason.isEmpty || reason == 'busy';

  static AttachmentRevokeOutcome fromJson(Object? json) {
    final map = json is Map
        ? json.map((Object? k, Object? v) => MapEntry(k.toString(), v))
        : const <String, Object?>{};
    final rawFreed = map['freedBytes'];
    return AttachmentRevokeOutcome(
      removed: map['removed'] == true,
      reason: map['reason'] is String ? map['reason']! as String : '',
      freedBlob: map['freedBlob'] == true,
      freedBytes: rawFreed is int ? rawFreed : 0,
    );
  }
}
