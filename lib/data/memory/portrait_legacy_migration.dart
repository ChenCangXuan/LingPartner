import 'dart:io';

import 'package:path/path.dart' as p;

import 'memory_document.dart';
import 'memory_path_jail.dart';

/// Upgrade-only migration from persona-local portraits to the shared user root.
///
/// The target directory is built and validated as a sibling candidate. The
/// existing root is moved aside only for the final two directory renames, and
/// an interrupted swap is repaired before a later migration starts.
Future<void> migrateLegacyPortraitTree({
  required String personasRoot,
  required String sharedUserRoot,
  required Iterable<String> personaKeys,
  Future<void> Function()? beforePublish,
}) async {
  final Directory targetRoot = Directory(sharedUserRoot);
  final Directory targetPortraitDir = Directory(
    p.join(targetRoot.path, MemoryArea.portrait.segment),
  );
  final Directory staging = Directory(
    p.join(targetRoot.path, '${MemoryArea.portrait.segment}.migrating'),
  );
  final Directory previous = Directory(
    p.join(targetRoot.path, '${MemoryArea.portrait.segment}.previous'),
  );
  await targetRoot.create(recursive: true);
  await _recoverInterruptedPublish(
    target: targetPortraitDir,
    previous: previous,
    staging: staging,
  );

  final Map<String, File> selected = <String, File>{};
  for (final String key in personaKeys) {
    final Directory legacyDir = Directory(
      p.join(personasRoot, key, MemoryArea.portrait.segment),
    );
    if (!await legacyDir.exists()) continue;
    await for (final FileSystemEntity entity in legacyDir.list(
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      if (!name.endsWith('.md') || name.contains('.tmp')) continue;
      final File? existing = selected[name];
      if (existing == null ||
          await _portraitRevision(entity) > await _portraitRevision(existing)) {
        selected[name] = entity;
      }
    }
  }
  if (selected.isEmpty) return;

  var targetExisted = await targetPortraitDir.exists();
  var stagingCreated = false;
  var published = false;
  var movedToPrevious = false;
  try {
    if (await staging.exists()) {
      await staging.delete(recursive: true);
    }
    await staging.create();
    stagingCreated = true;
    if (targetExisted) {
      await _copyDirectory(targetPortraitDir, staging);
    }
    for (final MapEntry<String, File> entry in selected.entries) {
      final File staged = File(p.join(staging.path, entry.key));
      final File? current = targetExisted
          ? File(p.join(targetPortraitDir.path, entry.key))
          : null;
      if (current == null ||
          !await current.exists() ||
          await _portraitRevision(entry.value) >
              await _portraitRevision(current)) {
        await entry.value.copy(staged.path);
      }
    }
    await _assertPortraitTree(staging);
    if (beforePublish != null) await beforePublish();
    if (await previous.exists()) {
      await previous.delete(recursive: true);
    }
    if (await targetPortraitDir.exists()) {
      await targetPortraitDir.rename(previous.path);
      movedToPrevious = true;
    } else {
      targetExisted = false;
    }
    try {
      await staging.rename(targetPortraitDir.path);
      published = true;
    } on Object {
      if (await previous.exists() && !await targetPortraitDir.exists()) {
        await previous.rename(targetPortraitDir.path);
      }
      rethrow;
    }
  } finally {
    if (!published && stagingCreated && await staging.exists()) {
      await staging.delete(recursive: true);
    }
    if (!published &&
        movedToPrevious &&
        await previous.exists() &&
        !await targetPortraitDir.exists()) {
      await previous.rename(targetPortraitDir.path);
    } else if (published && movedToPrevious && await previous.exists()) {
      await previous.delete(recursive: true);
    }
  }
}

Future<void> _recoverInterruptedPublish({
  required Directory target,
  required Directory previous,
  required Directory staging,
}) async {
  if (!await target.exists() && await previous.exists()) {
    await previous.rename(target.path);
  }
  if (await staging.exists()) {
    await staging.delete(recursive: true);
  }
}

Future<int> _portraitRevision(File file) async {
  final MemoryDocument? doc = MemoryDocument.tryParse(
    await file.readAsString(),
  );
  return doc?.revision ?? 0;
}

Future<void> _copyDirectory(Directory source, Directory target) async {
  await for (final FileSystemEntity entity in source.list(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is! File) continue;
    final String relative = p.relative(entity.path, from: source.path);
    final File copied = File(p.join(target.path, relative));
    await copied.parent.create(recursive: true);
    await entity.copy(copied.path);
  }
}

Future<void> _assertPortraitTree(Directory target) async {
  await for (final FileSystemEntity entity in target.list(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is! File || !entity.path.endsWith('.md')) continue;
    final MemoryDocument? doc = MemoryDocument.tryParse(
      await entity.readAsString(),
    );
    final int? revision = doc?.revision;
    if (doc == null || revision == null || revision <= 0) {
      throw const FileSystemException('invalid portrait during migration');
    }
  }
}
