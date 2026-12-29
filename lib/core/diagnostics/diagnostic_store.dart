import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../config/app_edition.dart';
import 'diagnostic_event.dart';
import '../logging/app_logger.dart';
import 'log_projection.dart';

/// Both Windows processes use different rolling files. The receiving side
/// writes immutable, bounded JSON envelopes under `phones/<peer>/<batch>.json`.
class DiagnosticStore {
  DiagnosticStore(
    this.root, {
    required this.windows,
    this.background = false,
    this.original,
    DateTime Function()? clock,
  }) : now = clock ?? DateTime.now;
  final Directory root;
  final LogProjection? original;
  final bool windows, background;
  final DateTime Function() now;
  DiagnosticSource get source =>
      windows ? DiagnosticSource.desktop : DiagnosticSource.phone;
  Directory get local =>
      Directory(p.join(root.path, windows ? 'desktop' : 'mobile'));
  Directory get phones => Directory(p.join(root.path, 'phones'));
  bool incomplete = false;
  bool _lostWrites = false;
  Future<void> _tail = Future.value();
  static const retention = Duration(days: 7);
  static const capacity = 100 * 1024 * 1024;
  static const _maxFile = 1024 * 1024;
  static final _logName = RegExp(r'^(?:front|back)-[0-9]{1,16}\.jsonl$');
  static final _batchName = RegExp(r'^[a-f0-9]{32}\.json$');

  static Future<DiagnosticStore> device({
    required bool windows,
    bool background = false,
  }) async {
    final Directory base;
    if (windows) {
      final local = Platform.environment['LOCALAPPDATA'];
      if (local == null || !p.isAbsolute(local)) {
        throw const FileSystemException();
      }
      base = Directory(
        p.join(
          local,
          AppEdition.personal ? 'LingPartner' : 'LingPartnerCommunity',
        ),
      );
    } else {
      base = await getApplicationSupportDirectory();
    }
    final store = DiagnosticStore(
      Directory(p.join(base.path, 'diagnostics')),
      windows: windows,
      background: background,
      original: windows ? null : LogProjection(AppLogger.instance),
    );
    await store.prepare();
    return store;
  }

  Future<void> prepare() async {
    for (final dir in [root.parent, root, local]) {
      if (await FileSystemEntity.isLink(dir.path)) {
        throw const FileSystemException();
      }
      await dir.create(recursive: true);
      if (!p.equals(
            await dir.resolveSymbolicLinks(),
            p.normalize(dir.absolute.path),
          ) &&
          Platform.isWindows) {
        throw const FileSystemException();
      }
    }
  }

  Future<T> _serial<T>(Future<T> Function() work) {
    final result = _tail.then((_) => work());
    _tail = result.then<void>(
      (_) {},
      onError: (Object _) {
        incomplete = true;
      },
    );
    return result;
  }

  DateTime? _lastMaintenance;
  int _waiting = 0;

  Future<void> append(DiagnosticEvent entry) async {
    if (_waiting >= 128) {
      _lostWrites = incomplete = true;
      return;
    }
    _waiting++;
    try {
      await _serial(() async {
        final time = now();
        if (_lastMaintenance == null ||
            time.difference(_lastMaintenance!).abs() >=
                const Duration(minutes: 10)) {
          await _prune(time);
          _lastMaintenance = time;
        }
        final bucket = time.millisecondsSinceEpoch ~/ 3600000;
        final file = File(
          p.join(local.path, '${background ? 'back-' : 'front-'}$bucket.jsonl'),
        );
        await prepare();
        if (await FileSystemEntity.isLink(file.path)) {
          throw const FileSystemException();
        }
        if (await file.exists() && await file.length() >= _maxFile) {
          _lostWrites = incomplete = true;
          return;
        }
        await file.writeAsString(
          '${jsonEncode(entry.local())}\n',
          mode: FileMode.append,
          flush: entry.state.problem,
        );
      });
    } on Object {
      _lostWrites = incomplete = true;
    } finally {
      _waiting--;
    }
  }

  Future<void> flush() => _tail;

  Future<void> mark() async {
    if (!windows) {
      final log = original?.logger;
      if (log == null || !log.storage.isAvailable) {
        throw const FileSystemException();
      }
      await log.writeMarker(route: 'diagnostics');
    } else {
      await append(
        DiagnosticEvent.at(
          now(),
          DiagnosticArea.marker,
          DiagnosticState.marked,
          source: source,
          code: DiagnosticCode.manualMark,
        ),
      );
    }
  }

  Stream<({File file, bool remote})> _files() async* {
    if (await FileSystemEntity.isLink(root.path)) {
      throw const FileSystemException();
    }
    if (await local.exists() && !await FileSystemEntity.isLink(local.path)) {
      await for (final f in local.list(followLinks: false)) {
        if (f is File && _logName.hasMatch(p.basename(f.path))) {
          yield (file: f, remote: false);
        }
      }
    }
    if (!windows ||
        !await phones.exists() ||
        await FileSystemEntity.isLink(phones.path)) {
      return;
    }
    await for (final d in phones.list(followLinks: false)) {
      if (d is! Directory) continue;
      await for (final f in d.list(followLinks: false)) {
        if (f is File && _batchName.hasMatch(p.basename(f.path))) {
          yield (file: f, remote: true);
        }
      }
    }
  }

  Future<void> _prune(DateTime time) async {
    final files = <({File file, DateTime date, int bytes})>[];
    await for (final entry in _files()) {
      final info = await entry.file.stat();
      if (info.type == FileSystemEntityType.file) {
        files.add((file: entry.file, date: info.modified, bytes: info.size));
      }
    }
    files.sort((a, b) => b.date.compareTo(a.date));
    var total = 0;
    for (final row in files) {
      total += row.bytes;
      if (total > capacity || time.difference(row.date) > retention) {
        await row.file.delete();
      }
    }
  }

  Future<void> clear() => _serial(() async {
    await for (final f in _files()) {
      await f.file.delete();
    }
    _lostWrites = incomplete = false;
  });

  Future<List<DiagnosticEvent>> read({
    Duration window = const Duration(minutes: 10),
  }) => _serial(() async {
    incomplete = _lostWrites;
    final time = now();
    await _prune(time);
    final start = time.subtract(window).millisecondsSinceEpoch;
    final end = time.add(const Duration(minutes: 1)).millisecondsSinceEpoch;
    final found = <DiagnosticEvent>[];

    final received = <String, List<DiagnosticPart>>{};
    void add(DiagnosticEvent e) {
      if (e.t < start || e.t > end) return;
      found.add(e);
    }

    if (!windows && original != null) {
      await original!.load(time.subtract(window), time, add);
      if (original!.omitted > 0) {
        add(
          DiagnosticEvent.at(
            time,
            DiagnosticArea.storage,
            DiagnosticState.warn,
            source: source,
            code: DiagnosticCode.gap,
            count: original!.omitted.clamp(1, 1000000),
          ),
        );
      }
    }
    await for (final item in _files()) {
      try {
        final stat = await item.file.stat();
        if (stat.modified.millisecondsSinceEpoch < start ||
            stat.size > (item.remote ? 65536 : _maxFile + 512)) {
          continue;
        }
        final text = await item.file.readAsString();
        if (item.remote) {
          final device = p.basename(item.file.parent.path);
          final part = DiagnosticPart.parse(
            jsonDecode(text),
            id: p.basenameWithoutExtension(item.file.path),
          );
          if (part.batch != null) {
            (received['$device/${part.batch}'] ??= []).add(part);
          } else {
            for (final e in part.events) {
              add(e.forDevice(device));
            }
          }
        } else {
          for (final line in const LineSplitter().convert(text)) {
            try {
              final e = DiagnosticEvent.read(jsonDecode(line), source);
              if (e != null) {
                add(e);
              } else {
                incomplete = true;
              }
            } on FormatException {
              incomplete = true;
            }
          }
        }
      } on Object {
        incomplete = true;
      }
    }
    for (final group in received.entries) {
      final device = group.key.split('/').first;
      final parts = group.value..sort((a, b) => a.index.compareTo(b.index));
      if (parts.first.parts != parts.length ||
          parts.fold<int>(0, (n, p) => n + p.events.length) !=
              parts.first.total ||
          parts.any((p) => p.digest != parts.first.digest) ||
          DiagnosticPart.manifest(parts.map((p) => p.contentHash)) !=
              parts.first.digest ||
          parts.indexed.any(
            (p) => p.$1 != p.$2.index || p.$2.total != parts.first.total,
          )) {
        incomplete = true;
        continue;
      }
      for (final part in parts) {
        for (final row in part.events) {
          add(row.forDevice(device));
        }
      }
    }
    // Dart's List.sort is not stable for equal timestamps.
    final sorted = found.indexed.toList()
      ..sort((a, b) {
        final byTime = a.$2.t.compareTo(b.$2.t);
        return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
      });
    return [for (final item in sorted) item.$2];
  });
}

/// Production entry points opt in after selecting an edition. Tests using
/// model, exchange or storage classes alone never write to a real profile.
abstract final class DiagnosticJournal {
  static DiagnosticStore? _store;
  static DiagnosticStore? get current => _store;
  static Future<void> start({
    required bool windows,
    bool background = false,
  }) async {
    try {
      final store = await DiagnosticStore.device(
        windows: windows,
        background: background,
      );
      _store = store;
      record(DiagnosticArea.app, DiagnosticState.start);
    } on Object {
      _store = null;
    }
  }

  static void record(
    DiagnosticArea area,
    DiagnosticState state, {
    int elapsed = 0,
    String? operation,
  }) {
    final store = _store;
    if (store == null) return;
    unawaited(
      store.append(
        DiagnosticEvent.at(
          store.now(),
          area,
          state,
          elapsed: elapsed,
          operation: operation,
          source: store.source,
        ),
      ),
    );
  }
}
