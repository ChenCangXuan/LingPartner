import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../../data/db/databases.dart';
import '../storage_root.dart';

const _minimumAge = Duration(hours: 1);
final _stageName = RegExp(
  r'^incoming-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\.bin$',
);

typedef _Candidate = ({String name, File file, int length, DateTime modified});

/// 仅在后台独占启动时清理过期、无引用的应用自有暂存原件。
Future<void> recoverDesktopMaterialStages(
  DesktopStorage storage,
  PartnerDatabase database,
  RecordsDatabase records,
) async {
  try {
    final cutoff = DateTime.now().subtract(_minimumAge);
    final folder = storage.root.folder('attachments');
    if (!await _directory(storage, folder)) return;
    final candidates = await _candidates(storage, folder, cutoff);
    if (candidates.isEmpty) return;
    final references = await _references(database, records);
    if (references == null) return;
    for (final candidate in candidates) {
      if (references.any((text) => text.contains(candidate.name))) continue;
      try {
        final current = await _same(storage, folder, candidate, cutoff);
        if (!current) continue;
        await candidate.file.delete();
      } on Object {
        continue;
      }
    }
  } on Object {
    return;
  }
}

Future<List<String>?> _references(
  PartnerDatabase database,
  RecordsDatabase records,
) async {
  final steps = database.selectOnly(database.planStepsV2)
    ..addColumns([database.planStepsV2.payloadJson])
    ..where(
      database.planStepsV2.payloadJson.like('%incoming-%') |
          database.planStepsV2.payloadJson.like(r'%\u%'),
    );
  final uris = records.selectOnly(records.fileLibraryEntriesV2)
    ..addColumns([records.fileLibraryEntriesV2.originalFileUri])
    ..where(records.fileLibraryEntriesV2.originalFileUri.isNotNull());
  final found = <String>[];
  for (final row in await steps.get()) {
    final raw = row.read(database.planStepsV2.payloadJson);
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      found.add(jsonEncode(decoded).toLowerCase());
    } on FormatException {
      return null;
    }
  }
  for (final row in await uris.get()) {
    final raw = row.read(records.fileLibraryEntriesV2.originalFileUri);
    if (raw == null) return null;
    try {
      final path = Uri.decodeFull(raw).toLowerCase();
      if (path.contains('incoming-')) found.add(path);
    } on FormatException {
      return null;
    }
  }
  return found;
}

Future<bool> _directory(DesktopStorage storage, Directory folder) async =>
    p.equals(folder.path, storage.root.folder('attachments').path) &&
    !await FileSystemEntity.isLink(folder.path) &&
    await FileSystemEntity.type(folder.path, followLinks: false) ==
        FileSystemEntityType.directory;
Future<List<_Candidate>> _candidates(
  DesktopStorage storage,
  Directory folder,
  DateTime cutoff,
) async {
  final result = <_Candidate>[];
  await for (final entity in folder.list(followLinks: false)) {
    final name = p.basename(entity.path);
    if (entity is! File ||
        !_stageName.hasMatch(name) ||
        !p.equals(p.dirname(entity.path), folder.path)) {
      continue;
    }
    final candidate = await _inspect(storage, folder, name, cutoff);
    if (candidate != null) result.add(candidate);
  }
  return result;
}

Future<_Candidate?> _inspect(
  DesktopStorage storage,
  Directory folder,
  String name,
  DateTime cutoff,
) async {
  try {
    final file = storage.managedFile('attachments', [name]);
    if (!p.equals(p.dirname(file.path), folder.path) ||
        await FileSystemEntity.isLink(file.path) ||
        await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
      return null;
    }
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        !stat.modified.isBefore(cutoff)) {
      return null;
    }
    return (name: name, file: file, length: stat.size, modified: stat.modified);
  } on Object {
    return null;
  }
}

Future<bool> _same(
  DesktopStorage storage,
  Directory folder,
  _Candidate candidate,
  DateTime cutoff,
) async {
  final current = await _inspect(storage, folder, candidate.name, cutoff);
  return current != null &&
      p.equals(current.file.path, candidate.file.path) &&
      current.length == candidate.length &&
      current.modified == candidate.modified;
}
