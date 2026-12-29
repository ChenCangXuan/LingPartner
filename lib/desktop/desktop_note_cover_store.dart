import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

import '../business/notes/note_cover_preferences.dart';
import '../core/storage/note_cover_epoch.dart';
import '../data/db/databases.dart';
import 'desktop_note_cover_scope.dart';
import 'storage_root.dart';

/// Desktop background contract for per-note cover choices. Production uses
/// [DesktopNoteCoverStore]; older tests may inject [NoteCoverPreferences].
abstract interface class DesktopNoteCoverAccess {
  Future<NoteCoverArt?> read({
    required NoteCoverScope? scope,
    required RecordV2Row note,
  });

  Future<bool> write({
    required NoteCoverScope? scope,
    required RecordV2Row note,
    required NoteCoverArt? art,
  });
}

/// Private desktop preferences kept inside one verified local vault.
///
/// The file location is fixed under the vault's private `user` folder and is
/// checked through [DesktopStorage.managedFile] before every read or write.
/// Keys keep the shared versioned digest shape and include the recovery epoch
/// and marker, so no note text, title or private path is stored in the file.
final class DesktopNoteCoverStore implements DesktopNoteCoverAccess {
  DesktopNoteCoverStore(this._storage)
    : _scope = desktopNoteCoverScope(
        channel: _storage.channel,
        user: _storage.userId,
        vaultId: _storage.vaultId,
      ) {
    if (!_scope.isValid) throw const StorageFailure('identity');
  }

  static const String fileName = 'notes-cover.v1.json';
  static const String _tempFileName = '$fileName.tmp';
  static const int _format = 1;
  static const int _maxBytes = 1024 * 1024;
  static final RegExp _coverKeyPattern = RegExp(
    r'^notes\.cover\.v1\.[0-9a-f]{64}$',
  );
  static final RegExp _epochPattern = RegExp(r'^[a-z0-9-]+$');

  final DesktopStorage _storage;
  final NoteCoverScope _scope;
  Future<void> _queue = Future<void>.value();

  NoteCoverScope get scope => _scope;

  @override
  Future<NoteCoverArt?> read({
    required NoteCoverScope? scope,
    required RecordV2Row note,
  }) {
    if (scope != _scope ||
        !_scope.isValid ||
        !NoteCoverPreferences.isEligibleNote(note)) {
      return Future<NoteCoverArt?>.value();
    }
    final int revision = noteCoverEpochRevision.value;
    return _serialize<NoteCoverArt?>(() {
      if (!noteCoverEpochGuardCurrent(revision)) {
        return Future<NoteCoverArt?>.value();
      }
      try {
        final File target = _storage.managedFile('user', const [fileName]);
        final _CoverState? state = _readState(target);
        if (state == null) return Future<NoteCoverArt?>.value();
        final String recovery = noteCoverRecoveryMarker(
          _storage.root.directory.path,
        );
        final String key = _keyFor(_scope, note, state.epoch, recovery);
        return Future<NoteCoverArt?>.value(
          NoteCoverArt.fromWire(state.covers[key]),
        );
      } on Object {
        return Future<NoteCoverArt?>.value();
      }
    });
  }

  @override
  Future<bool> write({
    required NoteCoverScope? scope,
    required RecordV2Row note,
    required NoteCoverArt? art,
  }) {
    if (scope != _scope ||
        !_scope.isValid ||
        !NoteCoverPreferences.isEligibleNote(note)) {
      return Future<bool>.value(false);
    }
    final int revision = noteCoverEpochRevision.value;
    return _serialize<bool>(() async {
      if (!noteCoverEpochGuardCurrent(revision)) return false;
      try {
        return await _storage.write<bool>(() {
          if (!noteCoverEpochGuardCurrent(revision)) {
            return Future<bool>.value(false);
          }
          return Future<bool>.sync(() => _writeLocked(_scope, note, art));
        });
      } on Object {
        return false;
      }
    });
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    final Future<T> future = _queue.then((_) => action());
    _queue = future.then<void>((_) {}, onError: (Object _) {});
    return future;
  }

  bool _writeLocked(NoteCoverScope scope, RecordV2Row note, NoteCoverArt? art) {
    final File target = _storage.managedFile('user', const [fileName]);
    final _CoverState? before = _readState(target);
    if (before == null) {
      if (art == null) return true;
      final String epoch = const Uuid().v4();
      final String recovery = noteCoverRecoveryMarker(
        _storage.root.directory.path,
      );
      final String key = _keyFor(scope, note, epoch, recovery);
      return _replace(
        target,
        _CoverState(epoch: epoch, covers: <String, String>{key: art.wire}),
      );
    }
    final String recovery = noteCoverRecoveryMarker(
      _storage.root.directory.path,
    );
    final String key = _keyFor(scope, note, before.epoch, recovery);
    final String? previous = before.covers[key];
    if (previous == art?.wire) return true;
    final Map<String, String> covers = Map<String, String>.from(before.covers);
    if (art == null) {
      covers.remove(key);
    } else {
      covers[key] = art.wire;
    }
    return _replace(target, _CoverState(epoch: before.epoch, covers: covers));
  }

  _CoverState? _readState(File file) {
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      file.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file) {
      throw const StorageFailure('unsafe-file');
    }
    final int length = file.lengthSync();
    if (length <= 0 || length > _maxBytes) {
      throw const FormatException('cover-file-size');
    }
    final Object? decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('cover-file');
    }
    const Set<String> fields = <String>{
      'format',
      'account',
      'persona',
      'store',
      'epoch',
      'covers',
    };
    if (decoded.length != fields.length ||
        !fields.every((String key) => decoded.containsKey(key))) {
      throw const FormatException('cover-file-fields');
    }
    if (decoded['format'] != _format) {
      throw const FormatException('cover-file-format');
    }
    if (decoded['account'] != _scope.account ||
        decoded['persona'] != _scope.persona ||
        decoded['store'] != _scope.store) {
      throw const FormatException('cover-file-identity');
    }
    final Object? epoch = decoded['epoch'];
    if (epoch is! String ||
        epoch.isEmpty ||
        epoch.length > 96 ||
        !_epochPattern.hasMatch(epoch)) {
      throw const FormatException('cover-file-epoch');
    }
    final Object? rawCovers = decoded['covers'];
    if (rawCovers is! Map<String, dynamic>) {
      throw const FormatException('cover-file-covers');
    }
    final Map<String, String> covers = <String, String>{};
    for (final MapEntry<String, dynamic> entry in rawCovers.entries) {
      if (!_coverKeyPattern.hasMatch(entry.key)) {
        throw const FormatException('cover-file-key');
      }
      final Object? value = entry.value;
      if (value is! String || NoteCoverArt.fromWire(value) == null) {
        throw const FormatException('cover-file-art');
      }
      covers[entry.key] = value;
    }
    return _CoverState(epoch: epoch, covers: covers);
  }

  bool _replace(File target, _CoverState next) {
    final String text = jsonEncode(_encode(next));
    if (utf8.encode(text).length > _maxBytes) return false;
    bool moved = false;
    try {
      final File stale = _storage.managedFile('user', const [_tempFileName]);
      if (FileSystemEntity.typeSync(stale.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        stale.deleteSync();
      }
      final File staged = _storage.managedFile('user', const [_tempFileName]);
      staged.createSync(exclusive: true);
      try {
        final File checked = _storage.managedFile('user', const [
          _tempFileName,
        ]);
        checked.writeAsStringSync(text, flush: true);
        if (checked.readAsStringSync() != text) return false;
        final File currentTarget = _storage.managedFile('user', const [
          fileName,
        ]);
        if (currentTarget.path != target.path) return false;
        checked.renameSync(currentTarget.path);
        moved = true;
        final File committed = _storage.managedFile('user', const [fileName]);
        return committed.readAsStringSync() == text;
      } finally {
        if (!moved) {
          final File leftover = _storage.managedFile('user', const [
            _tempFileName,
          ]);
          if (FileSystemEntity.typeSync(leftover.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
            leftover.deleteSync();
          }
        }
      }
    } on Object {
      return false;
    }
  }

  Map<String, Object> _encode(_CoverState state) {
    final List<String> keys = state.covers.keys.toList()..sort();
    return <String, Object>{
      'format': _format,
      'account': _scope.account,
      'persona': _scope.persona,
      'store': _scope.store,
      'epoch': state.epoch,
      'covers': <String, String>{
        for (final String key in keys) key: state.covers[key]!,
      },
    };
  }

  String _keyFor(
    NoteCoverScope scope,
    RecordV2Row note,
    String epoch,
    String recovery,
  ) {
    final String store = recovery.isEmpty
        ? scope.store.trim()
        : '${scope.store.trim()}|$recovery';
    final String digest = sha256
        .convert(
          utf8.encode(
            jsonEncode(<Object>[
              'notes.cover.v1',
              epoch,
              scope.account.trim(),
              scope.persona.trim(),
              store,
              note.id.trim(),
              note.typeKey,
              note.createdAt.toUtc().microsecondsSinceEpoch,
            ]),
          ),
        )
        .toString();
    return '${NoteCoverPreferences.keyPrefix}$digest';
  }
}

final class _CoverState {
  const _CoverState({required this.epoch, required this.covers});
  final String epoch;
  final Map<String, String> covers;
}
