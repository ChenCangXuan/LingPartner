import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'diagnostic_event.dart';
import 'diagnostic_store.dart';

typedef DiagnosticDelivery = Future<void> Function({
  required String session,
  required String id,
  required String payload,
});

enum DeliveryStatus {
  empty,
  pending,
  awaitingConfirmation,
  sent,
  expired,
  revoked,
  unavailable,
  cancelled,
  cancelBlocked,
  tooLarge,
}

/// One user-approved immutable batch. A retry may never target a new pairing.
class DiagnosticOutbox {
  static DiagnosticOutbox? mobile;
  DiagnosticOutbox(
    this.store, {
    required this.session,
    required this.deliver,
    this.target,
  });
  final Future<({String session, String label})?> Function()? target;
  final DiagnosticStore store;
  final Future<String?> Function() session;
  final DiagnosticDelivery deliver;
  File get _file => File(p.join(store.root.path, 'pending.json'));
  File get _hold => File(p.join(store.root.path, 'stop-sending'));
  // Only a foreground action grants permission for this batch in this process.
  // Even if storage rejects every write during cancellation, restart is safe.
  String? _approvedBatch;
  bool _paused = false;
  Future<void> _tail = Future.value();
  bool _inFlight = false;
  bool get busy => _inFlight;
  Timer? _retryTimer;
  DeliveryStatus status = DeliveryStatus.empty;
  final _changes = StreamController<DeliveryStatus>.broadcast();
  Stream<DeliveryStatus> get changes => _changes.stream;
  static const expiry = Duration(hours: 24);

  void start() {
    if (store.windows || _retryTimer != null) return;
    _retryTimer = Timer.periodic(
      const Duration(minutes: 2),
      (_) => unawaited(retry()),
    );
    unawaited(retry());
  }

  void stop() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  DeliveryStatus _set(DeliveryStatus value) {
    if (value != status) {
      status = value;
      _changes.add(value);
    }
    return value;
  }

  String _scope(String session) =>
      sha256.convert(utf8.encode(session)).toString();
  Future<DeliveryStatus> _once(Future<DeliveryStatus> Function() action) {
    final result = _tail.then((_) async {
      _inFlight = true;
      try {
        return await action();
      } on Object {
        return _set(DeliveryStatus.unavailable);
      } finally {
        _inFlight = false;
      }
    });
    _tail = result.then((_) {});
    return result;
  }

  Future<DeliveryStatus> enqueue(
    List<DiagnosticEvent> selected,
    String approvedSession,
  ) => _once(() async {
    if (_paused || await _hold.exists()) {
      return _set(DeliveryStatus.cancelBlocked);
    }
    if (store.windows || approvedSession.isEmpty) {
      return _set(DeliveryStatus.unavailable);
    }
    await store.prepare();
    if (await FileSystemEntity.isLink(_file.path)) {
      throw const FileSystemException();
    }
    if (await _file.exists()) {
      return _set(
        _approvedBatch == null
            ? DeliveryStatus.awaitingConfirmation
            : DeliveryStatus.pending,
      );
    }
    final now = store.now();
    final events = selected
        .where((e) => e.source == DiagnosticSource.phone)
        .toList();
    if (events.isEmpty) return _set(DeliveryStatus.empty);
    if (await session() != approvedSession) return _set(DeliveryStatus.revoked);
    final id = const Uuid().v4().replaceAll('-', '');
    final List<String> parts;
    try {
      parts = DiagnosticPart.split(id, events);
    } on FormatException {
      return _set(DeliveryStatus.tooLarge);
    }
    final content = jsonEncode({
      'at': now.millisecondsSinceEpoch,
      'id': id,
      'target': _scope(approvedSession),
      'parts': parts,
    });
    if (utf8.encode(content).length > DiagnosticStore.capacity) {
      return _set(DeliveryStatus.tooLarge);
    }
    final temp = File(p.join(store.root.path, 'pending.tmp'));
    if (await FileSystemEntity.isLink(temp.path)) {
      throw const FileSystemException();
    }
    if (await temp.exists()) await temp.delete();
    await temp.create(exclusive: true);
    try {
      await temp.writeAsString(content, flush: true);
      await temp.rename(_file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
    _approvedBatch = id;
    _set(DeliveryStatus.pending);
    return _send();
  });

  Future<DeliveryStatus> cancel() {
    _paused = true;
    _approvedBatch = null;
    return _once(() async {
      try {
        await store.prepare();
        if (await FileSystemEntity.isLink(_hold.path)) {
          throw const FileSystemException();
        }
        if (!await _hold.exists()) await _hold.create(exclusive: true);
        for (final f in [_file, File(p.join(store.root.path, 'pending.tmp'))]) {
          if (await FileSystemEntity.type(f.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
            await f.delete();
          }
          if (await FileSystemEntity.type(f.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
            throw const FileSystemException();
          }
        }
        await _hold.delete();
        _paused = false;
        return _set(DeliveryStatus.cancelled);
      } on Object {
        return _set(DeliveryStatus.cancelBlocked);
      }
    });
  }

  Future<DeliveryStatus> retry({bool confirmed = false}) =>
      _once(() => _send(confirmed: confirmed));
  Future<DeliveryStatus> _send({bool confirmed = false}) async {
    await store.prepare();
    if (_paused || await _hold.exists()) {
      return _set(DeliveryStatus.cancelBlocked);
    }
    if (await FileSystemEntity.isLink(_file.path)) {
      throw const FileSystemException();
    }
    if (!await _file.exists()) return status;
    if (await _file.length() > DiagnosticStore.capacity) {
      throw const FormatException();
    }
    final raw = jsonDecode(await _file.readAsString());
    if (raw is! Map ||
        raw['at'] is! int ||
        raw['target'] is! String ||
        raw['id'] is! String ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(raw['id']) ||
        (raw['payload'] is! String && raw['parts'] is! List)) {
      throw const FormatException();
    }
    final age = store.now().millisecondsSinceEpoch - (raw['at'] as int);
    if (age < 0 || age >= expiry.inMilliseconds) {
      await _file.delete();
      return _set(DeliveryStatus.expired);
    }
    final id = raw['id'] as String;
    final parts = raw['parts'] ?? [raw['payload']];
    if (parts is! List ||
        parts.isEmpty ||
        parts.length > DiagnosticPart.maxParts) {
      throw const FormatException();
    }
    final target = raw['target'] as String;
    int? total;
    var records = 0;
    final hashes = <Digest>[];
    String? digest;
    for (final (i, payload) in parts.indexed) {
      if (payload is! String || payload.length > DiagnosticPart.maxBytes) {
        throw const FormatException();
      }
      final part = DiagnosticPart.parse(
        jsonDecode(payload),
        id: DiagnosticPart.partId(id, i),
      );
      records += part.events.length;
      total ??= part.total;
      if (parts.length > 1) {
        digest ??= part.digest;
        hashes.add(part.contentHash);
        if (part.digest != digest) throw const FormatException();
      }
      if (part.total != total ||
          part.index != i ||
          part.parts != parts.length ||
          (part.batch != null && part.batch != id)) {
        throw const FormatException();
      }
    }
    if (records != total ||
        parts.length > 1 && DiagnosticPart.manifest(hashes) != digest) {
      throw const FormatException();
    }
    for (final (i, payload) in parts.indexed) {
      final current = await session();
      if (_paused || await _hold.exists()) {
        return _set(DeliveryStatus.cancelBlocked);
      }
      if (current == null || _scope(current) != target) {
        await _file.delete();
        return _set(DeliveryStatus.revoked);
      }
      if (confirmed) _approvedBatch = id;
      if (_approvedBatch != id) {
        return _set(DeliveryStatus.awaitingConfirmation);
      }
      try {
        if (_paused) return _set(DeliveryStatus.cancelBlocked);
        await deliver(
          session: current,
          id: DiagnosticPart.partId(id, i),
          payload: payload as String,
        ).timeout(const Duration(seconds: 35));
      } on Object {
        return _set(DeliveryStatus.pending);
      }
    }
    await _file.delete();
    return _set(DeliveryStatus.sent);
  }
}
