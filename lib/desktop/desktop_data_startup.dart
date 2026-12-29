import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/diagnostics/diagnostic_event.dart';
import '../core/diagnostics/diagnostic_store.dart';
import 'storage_root.dart';
import 'windows_launch.dart';

/// The background service owns the locator. A missing volume, old schema or
/// broken registration must never silently open a different, empty library.
class DesktopDataStartup {
  DesktopDataStartup(this.local, this.channel);

  factory DesktopDataStartup.windows() => DesktopDataStartup(
    Platform.environment['LOCALAPPDATA'] ?? '',
    desktopChannel.name,
  );

  final String local;
  final String channel;
  static const _maxHistory = 80;
  String? lastIssue;
  String? lastEvent;

  Directory get _base {
    if (!p.isAbsolute(local) || !Directory(local).existsSync()) {
      throw const StorageFailure('default-unavailable');
    }
    final base = Directory(p.join(local, 'LingPartner'));
    _ensureFolder(base);
    return base;
  }

  void _ensureFolder(Directory folder) {
    if (FileSystemEntity.typeSync(folder.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      folder.createSync();
    }
    if (FileSystemEntity.typeSync(folder.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        !p.equals(folder.path, folder.resolveSymbolicLinksSync())) {
      throw const StorageFailure('default-unavailable');
    }
  }

  /// Only called after the service explicitly replied that there is no root.
  Future<void> initialize(DesktopNotesConnection connection) async {
    try {
      final parent = Directory(p.join(_base.path, 'Data'));
      _ensureFolder(parent);
      final preview = await connection.preview(parent.path);
      if (preview.available < preview.peak) throw const StorageFailure('space');
      if (!await connection.open(create: true)) {
        throw const StorageFailure('not-ready');
      }
    } on FileSystemException {
      throw const StorageFailure('default-unavailable');
    }
  }

  File get _log => File(p.join(_base.path, 'storage-$channel.log'));

  String record(StorageStage stage, [Object? problem]) {
    final code = switch (problem) {
      null => 'ok',
      StorageFailure(:final code)
          when const {
            'invalid-path',
            'path-too-deep',
            'path-unusable',
            'space',
            'default-unavailable',
            'redirected',
            'unavailable',
            'wrong-volume',
            'invalid-database',
            'missing-database',
            'wrong-root',
            'busy',
            'writers-active',
            'permission',
            'locator',
            'database-upgrade-required',
            'already-configured',
            'invalid-record',
            'directory-changed',
            'invalid-target',
            'source-changed',
            'not-ready',
            'copy-changed',
            'not-empty',
            'identity',
            'protected',
            'nested-root',
            'validation',
          }.contains(code) =>
        code,
      StorageFailure() => 'storage-failure',
      FileSystemException() => 'filesystem',
      _ => 'connection',
    };
    DiagnosticJournal.record(
      DiagnosticArea.storage,
      problem == null ? DiagnosticState.ok : DiagnosticState.fail,
    );
    final now = DateTime.now().toIso8601String().substring(0, 19);
    final event = '$now ${stage.name} $code';
    lastEvent = event;
    if (problem != null) lastIssue = event;
    try {
      final file = _log;
      final type = FileSystemEntity.typeSync(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        file.createSync(exclusive: true);
      } else if (type != FileSystemEntityType.file) {
        return event;
      }
      if (file.lengthSync() > 16384) {
        final rows = file.readAsLinesSync();
        file.writeAsStringSync(
          '${rows.skip(rows.length > _maxHistory ? rows.length - _maxHistory : 0).join('\n')}\n',
        );
      }
      file.writeAsStringSync('$event\n', mode: FileMode.append);
    } on Object {
      // Storage diagnostics are best effort, including on read-only volumes.
    }
    return event;
  }

  String diagnostics() {
    try {
      final file = _log;
      if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
              FileSystemEntityType.file &&
          file.lengthSync() <= 32768) {
        final recent = file
            .readAsLinesSync()
            .where(
              (s) =>
                  RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d [a-zA-Z]+ [a-z-]+$')
                      .hasMatch(s),
            )
            .toList();
        if (recent.isNotEmpty) {
          return recent.reversed.take(12).toList().reversed.join('\n');
        }
      }
    } on Object {
      // The application data drive itself may be unavailable.
    }
    return {lastIssue, lastEvent}.whereType<String>().join('\n');
  }
}

enum StorageStage {
  open,
  initialize,
  preview,
  create,
  upgrade,
  movePreview,
  move,
  reconnect,
}
