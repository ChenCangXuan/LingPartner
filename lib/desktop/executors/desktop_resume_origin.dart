part of 'desktop_execution_runtime.dart';

/// Ephemeral, confirmed only for the current local source. Does not travel
/// with thread lists, pairing events, or saved settings.
final class DesktopResumeOrigin {
  const DesktopResumeOrigin._({
    required this.id,
    required this.title,
    required this.directory,
    required this.model,
    required this.provider,
    required this.account,
    required this.fingerprint,
    required this.current,
  });
  final String id, title, directory, model, provider, account, fingerprint;
  final bool Function() current;
}

// Compare the complete source, not truncated labels or matching folder names.
String _originFingerprint(CodexObject row) => sha256
    .convert(
      utf8.encode(
        jsonEncode([
          for (final field in const [
            'id',
            'cwd',
            'model',
            'modelProvider',
            'source',
          ])
            row[field] is String ? row[field] : null,
        ]),
      ),
    )
    .toString();

final class DesktopUnfinishedOrigin implements Exception {
  const DesktopUnfinishedOrigin();
}

bool _canReviewOrigin(CodexObject row) {
  final status = row['status'];
  final kind = status is Map ? status['type'] : status;
  return (kind == 'notLoaded' || kind == 'idle') &&
      _codexTopLevelThread(row) &&
      row['source'] is String &&
      canReadCodexConversation(row) &&
      _codexDirectoryLabel(row['cwd']) != null &&
      _codexModelLabel(row['model']) != null &&
      _codexModelLabel(row['modelProvider']) != null;
}

extension DesktopResumeLookup on DesktopExecutionRuntime {
  /// "Not loaded" is not an idle or writable grant. It can be reviewed,
  /// never used to enable send, stop, or edit directly.
  bool canReviewLocal(String id) {
    final record = _codexThreadRecords[id];
    return record != null &&
        record.reviewable &&
        record.running != true &&
        !_codexStatusIsRunning(record.status) &&
        codexThreadFacts(id)?.localConversationReadable == true;
  }

  Future<DesktopResumeOrigin?> reviewOrigin(String id) async {
    final service = _codexService;
    final record = _codexThreadRecords[id];
    if (service == null || record == null || !canReviewLocal(id)) return null;
    bool valid() =>
        !_closed &&
        _codexService == service &&
        service.isReady &&
        !service.canControlThread(id) &&
        service.isThreadAuthorized(id) &&
        _codexThreadRecords[id]?.originFingerprint == record.originFingerprint;
    final detail = await service.readThread(id);
    final row = detail.thread;
    if (!valid() ||
        !_canReviewOrigin(row) ||
        _codexThreadId(row) != id ||
        _originFingerprint(row) != record.originFingerprint) {
      return null;
    }
    // Only the terminal state is needed. Never obtain prompt text for
    // confirmation. The new connection checks it again after user approval.
    final turns = await service.listTurns(id, limit: 1);
    if (!valid() || _codexThreadRecords[id] != record || !canReviewLocal(id)) {
      return null;
    }
    if (turns.turns.isEmpty ||
        turns.turns.first['status'] != 'completed' ||
        turns.turns.first['error'] != null) {
      throw const DesktopUnfinishedOrigin();
    }
    return DesktopResumeOrigin._(
      id: id,
      title: record.title,
      directory: row['cwd'] as String,
      model: row['model'] as String,
      provider: row['modelProvider'] as String,
      account: service.accountId,
      fingerprint: record.originFingerprint,
      current: valid,
    );
  }
}
