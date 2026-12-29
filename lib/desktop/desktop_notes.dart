import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;

import '../business/notes/note_cover_preferences.dart';
import '../business/record_repository.dart';
import '../data/db/databases.dart';
import '../data/db/db_names.dart';
import '../data/partner_data_layer.dart' show ensureBuiltinNoteRecordTypeSeeded;
import '../data/repositories/attachment_refs_repository.dart';
import '../services/export/portable_note_exporter.dart'
    show PortableNoteAttachment;
import 'desktop_material_store.dart';
import 'desktop_note_cover_scope.dart';
import 'desktop_note_cover_store.dart';
import 'desktop_note_file.dart';
import 'desktop_note_material.dart';
import 'local_rpc.dart';
import 'storage_root.dart';

part 'desktop_note_attachments.dart';
part 'desktop_note_materials.dart';

/// Backend only. The window never receives a handle or a filesystem path.
final class DesktopNotes {
  DesktopNotes._(
    this._db,
    this._channel,
    this._coverScope,
    this._covers,
    DesktopStorage storage,
  ) : _notes = RecordRepository(database: _db),
      _files = _DesktopNoteAttachments(storage, _db),
      _materials = DesktopMaterialStore(storage, _db),
      _storage = storage;
  final DesktopStorage _storage;
  final DesktopMaterialStore _materials;
  final _DesktopNoteAttachments _files;
  final RecordsDatabase _db;
  RecordsDatabase get database => _db;
  DesktopMaterialStore get materialStore => _materials;
  final DesktopChannel _channel;
  final NoteCoverScope _coverScope;
  final DesktopNoteCoverAccess _covers;
  Future<void> _coverQueue = Future<void>.value();
  RecordRepository _notes;
  LocalRpcIdentity? _reader;
  int _active = 0;
  Completer<void>? _idle;

  static Future<DesktopNotes> open(
    DesktopStorage storage, {
    NoteCoverPreferences? coverPreferences,
  }) async {
    ensureSqliteLibraryBinding();
    final file = storage.prepareDatabase(PartnerDb.records);
    final db = RecordsDatabase(NativeDatabase(file));
    try {
      await db.customSelect('SELECT 1').get();
      storage.confirmDatabase(PartnerDb.records);
      await ensureBuiltinNoteRecordTypeSeeded(db);
      final DesktopNoteCoverStore? vaultCovers = coverPreferences == null
          ? DesktopNoteCoverStore(storage)
          : null;
      final NoteCoverScope scope =
          vaultCovers?.scope ??
          desktopNoteCoverScope(
            channel: storage.channel,
            user: storage.userId,
            vaultId: storage.vaultId,
          );
      final DesktopNoteCoverAccess covers =
          vaultCovers ?? _PreferencesNoteCoverAccess(coverPreferences!);
      return DesktopNotes._(db, storage.channel, scope, covers, storage);
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<T> _serializeCover<T>(Future<T> Function() action) {
    final Future<T> future = _coverQueue.then((_) => action());
    _coverQueue = future.then<void>((_) {}, onError: (Object _) {});
    return future;
  }

  // The connection owner may stop responding before a transaction finishes.
  // Keep the database and the storage lease alive until its real completion.
  Future<void> close() async {
    if (_active != 0) await (_idle ??= Completer<void>()).future;
    _files.clear();
    _materials.clearUploads();
    await _db.close();
  }

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (caller.channel != _channel) throw LocalRpcError.denied;
    if (!identical(caller, _reader)) {
      if (_active != 0) throw LocalRpcError.busy;
      _files.clear();
      _materials.clearUploads();
      _reader = caller;
      _notes = RecordRepository(database: _db);
    }
    if (method.startsWith('library.')) {
      return _handleLibraryMaterial(method, params);
    }
    _active++;
    try {
      return await (switch (method) {
        'note.read' => _read(params),
        'note.save' => _files.saving((added) => _save(params, added)),
        'note.assets.stage' => _files.stage(params),
        'note.assets.list' ||
        'note.assets.read' => _files.fetch(_notes, method, params),
        'note.cover.write' => _writeCover(params),
        _ => throw LocalRpcError.forbidden,
      });
    } finally {
      _active--;
      if (_active == 0) _idle?.complete();
    }
  }

  Future<RpcValues> _read(RpcValues params) async {
    final id = params['noteId'] as String?;
    if (id != null && params.length != 1) throw LocalRpcError.invalidParams;
    if (id == null) {
      final offset = (params['cursor'] as int?) ?? 0;
      final count = ((params['limit'] as int?) ?? 20).clamp(1, 20);
      final rows = await _notes.listRecords(
        typeKey: 'note',
        limit: count + 1,
        offset: offset,
      );
      return {
        'items': [
          for (final row in rows.take(count))
            if (row.source != 'seed')
              {
                'noteId': row.id,
                'title': String.fromCharCodes(row.title.runes.take(120)),
                'version': row.version,
                'updatedAt': row.updatedAt.millisecondsSinceEpoch,
              },
        ],
        if (rows.length > count) 'cursor': offset + count,
      };
    }
    final row = await _notes.readRecord(id);
    if (row == null || row.typeKey != 'note' || row.source == 'seed') {
      throw LocalRpcError.denied;
    }
    final NoteCoverArt? cover = await _covers.read(
      scope: _coverScope,
      note: row,
    );
    return {
      'noteId': row.id,
      'title': row.title,
      'text': row.content,
      'version': row.version,
      'kind': row.kind ?? 'memo',
      'occurredAt': row.occurredAt?.millisecondsSinceEpoch,
      'updatedAt': row.updatedAt.millisecondsSinceEpoch,
      'cover': cover?.wire,
      if (await _files.hasFiles(id)) 'hasAttachments': true,
    };
  }

  Future<RpcValues> _writeCover(RpcValues params) async {
    final String id = params['noteId'] as String;
    final Object? wire = params['art'];
    final NoteCoverArt? art;
    if (wire == null) {
      art = null;
    } else if (wire is String) {
      art = NoteCoverArt.fromWire(wire);
      if (art == null) throw LocalRpcError.invalidParams;
    } else {
      throw LocalRpcError.invalidParams;
    }
    return _serializeCover<RpcValues>(() async {
      final row = await _notes.readRecord(id);
      if (row == null ||
          !NoteCoverPreferences.isEligibleNote(row) ||
          row.source == 'seed') {
        throw LocalRpcError.denied;
      }
      final bool wrote = await _covers.write(
        scope: _coverScope,
        note: row,
        art: art,
      );
      if (!wrote) throw LocalRpcError.failed;
      final NoteCoverArt? confirmed = await _covers.read(
        scope: _coverScope,
        note: row,
      );
      if (confirmed != art) throw LocalRpcError.failed;
      return {'noteId': id, 'cover': confirmed?.wire};
    });
  }

  // Commit the application change and its stable operation receipt in the
  // same records-domain transaction. A lost reply is safe to request again.
  Future<RpcValues> _save(RpcValues params, List<File> added) async {
    // 首次检查会建权限表。放在保存事务外，避免回滚后内存仍认为表已存在。
    if (!await _notes.readGate.canRead(params['noteId'] as String)) {
      throw LocalRpcError.denied;
    }
    return _db.transaction(() => _saveNoteTransaction(params, added));
  }
}

final class _PreferencesNoteCoverAccess implements DesktopNoteCoverAccess {
  _PreferencesNoteCoverAccess(this._preferences);
  final NoteCoverPreferences _preferences;

  @override
  Future<NoteCoverArt?> read({
    required NoteCoverScope? scope,
    required RecordV2Row note,
  }) => _preferences.read(scope: scope, note: note);

  @override
  Future<bool> write({
    required NoteCoverScope? scope,
    required RecordV2Row note,
    required NoteCoverArt? art,
  }) => _preferences.write(scope: scope, note: note, art: art);
}
