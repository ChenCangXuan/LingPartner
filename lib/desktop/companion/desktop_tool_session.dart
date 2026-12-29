part of 'desktop_tools.dart';

final class _Session {
  _Session({
    required this.port,
    required this.work,
    required this.id,
    required this.version,
    required this.request,
    required this.changed,
    required this.revoke,
  }) {
    _events = port.changes.listen((_) {
      final state = (port.running, port.connected, port.requests.length);
      _scheduleCheck();
      if (_state != state) {
        _state = state;
        changed();
      }
      _later?.cancel();
      _later = Timer(const Duration(milliseconds: 500), _save);
    });
    _scheduleCheck();
  }

  final WorkToolPort port;
  final String work, id;
  final int version;
  final DesktopWorkCall request;
  final VoidCallback changed, revoke;
  late final StreamSubscription<void> _events;
  (bool, bool, int)? _state;
  Timer? _later;
  String? _last;
  Timer? _check;
  Future<void>? _closing;
  bool _retired = false;

  // A running tool can outlive the visible work board. Only check active
  // operations here. Ordinary idle conversations check on the next submit.
  void _scheduleCheck() {
    if (_retired ||
        _check != null ||
        !port.connected ||
        (!port.running && port.requests.isEmpty)) {
      return;
    }
    _check = Timer(const Duration(seconds: 3), () async {
      try {
        if (!_retired && (port.running || port.requests.isNotEmpty)) {
          await ensureCurrent();
        }
      } on WorkToolFailure {
        // A transient read failure is not a user cancellation.
      } finally {
        _check = null;
        _scheduleCheck();
      }
    });
  }

  void observe(RpcValues next) {
    final seen = next['version'];
    if (_retired || next['workId'] != work || seen is! int || seen < version) {
      return;
    }
    if (seen == version &&
        next['stage'] == 'open' &&
        next['phase'] == 'active' &&
        next['blocked'] != true &&
        next['stopped'] != true) {
      return;
    }
    // Only the old link's history can be flushed at the newly observed
    // version. No output becomes a deliverable or a decision for that version.
    unawaited(close(observedVersion: seen).catchError((Object _) {}));
  }

  Future<void> ensureCurrent() async {
    const changed = WorkToolFailure('交办已变化，未发送。请回到事项核对当前要求。');
    try {
      final latest = await request('work.read', {'workId': work});
      observe(latest);
      if (_retired ||
          !port.connected ||
          latest['found'] != true ||
          latest['workId'] != work ||
          latest['version'] != version ||
          latest['stage'] != 'open' ||
          latest['phase'] != 'active' ||
          latest['blocked'] == true ||
          latest['stopped'] == true) {
        throw changed;
      }
    } on WorkToolFailure {
      rethrow;
    } on Object {
      throw const WorkToolFailure('暂时无法核对交办，尚未发送。');
    }
  }

  Future<void> sendFirst(String text, void Function(String) notice) async {
    try {
      await ensureCurrent();
      await port.send(text, operationId: const Uuid().v4());
    } on WorkToolFailure catch (error) {
      notice(error.message);
    } catch (_) {
      notice('首条消息未获确认，请查看执行会话后再决定是否重发。');
    }
  }

  Future<void> _save({int? observedVersion}) async {
    final lines = <RpcValues>[];
    for (final line in port.lines.reversed.take(10)) {
      final item = {
        'speaker': line.speaker.name,
        'text': String.fromCharCodes(line.text.runes.take(1500)),
      };
      if (utf8.encode(jsonEncode([...lines, item])).length > 29000) break;
      lines.insert(0, item);
    }
    final text = jsonEncode(lines);
    if (lines.isEmpty || text == _last) return;
    try {
      await request('tools.append', {
        'workId': work,
        'linkId': id,
        'operationId': const Uuid().v4(),
        'expectedVersion': observedVersion ?? version,
        'text': text,
      });
      _last = text;
    } catch (_) {
      // The provider remains authoritative. Never replace the last confirmed
      // local history on a mismatch or attach text to a newer revision.
    }
  }

  Future<void> close({int? observedVersion}) =>
      _closing ??= _dispose(observedVersion);

  Future<void> _dispose(int? observedVersion) async {
    _retired = true;
    _later?.cancel();
    _check?.cancel();
    final subscription = _events.cancel();
    // Some providers require the grant to still be live to accept Stop.
    // Never wait for an interrupt acknowledgment before revoking the grant.
    if (observedVersion != null &&
        port.connected &&
        port.running &&
        port.canInterrupt) {
      unawaited(Future<void>.sync(port.interrupt).catchError((Object _) {}));
    }
    revoke();
    final snapshot = _save(observedVersion: observedVersion);
    try {
      await port.close();
    } finally {
      await Future.wait([subscription, snapshot]);
    }
  }
}
