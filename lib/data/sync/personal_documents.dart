import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../db/databases.dart';
import '../memory/memory_path_jail.dart';

/// 只接续本人两端已保存的对象与证据，不能用路径访问工作区、凭据或设备私有文件。
final class PersonalDocuments {
  PersonalDocuments(this.db, this.jail, this.userRoot);
  final PartnerDatabase db;
  final MemoryPathJail jail;
  final String userRoot;
  DateTime? _lastScan;

  // 同一版本在两端同时编辑时，冲突原文只保存在本地，不再参加下一轮同步。
  static Future<void> preserve(GeneratedDatabase db, String name) =>
      db.customStatement(
        "INSERT OR IGNORE INTO lp_doc_conflicts(name,hash,part,chunks,payload) "
        "SELECT name,hash,part,chunks,payload FROM lp_documents WHERE name=? AND hash<>''",
        [name],
      );

  static Future<String> _digest(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  Future<void> prepare() async {
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS lp_doc_conflicts(name TEXT NOT NULL,hash TEXT NOT NULL,part INTEGER NOT NULL,chunks INTEGER NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(name,hash,part))',
    );
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS lp_documents (name TEXT NOT NULL, part INTEGER NOT NULL, hash TEXT NOT NULL, chunks INTEGER NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(name,part))',
    );
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS lp_doc_seen (name TEXT PRIMARY KEY, hash TEXT NOT NULL, mtime INTEGER NOT NULL,size INTEGER NOT NULL)',
    );
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS lp_doc_pending (name TEXT PRIMARY KEY)',
    );
  }

  Future<File?> _file(String name) async {
    final nodes = name.split('/');
    if (nodes.length < 2 ||
        name.contains('\\') ||
        nodes.any((s) => s.isEmpty || s.startsWith('.') || s.contains(':'))) {
      return null;
    }
    final key = nodes.first;
    final relative = nodes.skip(1).join('/');
    final shared = key == 'user';
    final root = shared ? userRoot : jail.personasRoot;
    final check = shared
        ? jail.checkUserRelative(relative)
        : jail.check(key, relative);
    if (!check.ok ||
        check.normalized != relative ||
        !shared && !jail.allowedPersonaKeys.contains(key)) {
      return null;
    }
    String path = root;
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    for (final part in nodes.skip(shared ? 1 : 0)) {
      path = p.join(path, part);
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.link) {
        return null;
      }
    }
    final verdict = shared
        ? await jail.checkUserRealPath(root, relative)
        : await jail.checkRealPath(key, relative);
    if (verdict != MemoryPathVerdict.ok || !p.isWithin(root, path)) return null;
    return File(path);
  }

  Future<void> _seen(String name, String hash, File? file) async {
    final stat = await file?.stat();
    await db.customStatement(
      'INSERT OR REPLACE INTO lp_doc_seen(name,hash,mtime,size) VALUES(?,?,?,?)',
      [name, hash, stat?.modified.microsecondsSinceEpoch ?? 0, stat?.size ?? 0],
    );
  }

  Future<void> scan() async {
    if (_lastScan != null &&
        DateTime.now().difference(_lastScan!).inSeconds < 10) {
      return;
    }
    final previous = {
      for (final row
          in await db.customSelect('SELECT * FROM lp_doc_seen').get())
        row.read<String>('name'): row,
    };
    final pending = {
      for (final row
          in await db.customSelect('SELECT name FROM lp_doc_pending').get())
        row.read<String>('name'),
    };
    for (final key in [...jail.allowedPersonaKeys, 'user']) {
      final root = Directory(
        key == 'user' ? userRoot : p.join(jail.personasRoot, key),
      );
      if (await FileSystemEntity.type(root.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      final missing = previous.keys.where((k) => k.startsWith('$key/')).toSet();
      try {
        await for (final entry in root.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entry is! File) continue;
          final relative = p
              .split(p.relative(entry.path, from: root.path))
              .join('/');
          final name = '$key/$relative';
          missing.remove(name);
          if (pending.contains(name)) continue;
          final file = await _file(name);
          if (file == null) continue;
          final last = previous[name];
          final stat = await file.stat();
          if (last != null &&
              last.read<int>('mtime') == stat.modified.microsecondsSinceEpoch &&
              last.read<int>('size') == stat.size) {
            continue;
          }
          final hash = await _digest(file);
          if (last?.read<String>('hash') != hash) {
            const stride = 48 * 1024;
            final chunks = stat.size == 0
                ? 1
                : (stat.size + stride - 1) ~/ stride;
            final input = await file.open();
            try {
              await db.transaction(() async {
                for (var i = 0; i < chunks; i++) {
                  final piece = await input.read(stride);
                  await db.customStatement(
                    'INSERT OR REPLACE INTO lp_documents VALUES(?,?,?,?,?)',
                    [name, i, hash, chunks, base64Encode(piece)],
                  );
                }
                await db.customStatement(
                  'DELETE FROM lp_documents WHERE name=? AND part>=?',
                  [name, chunks],
                );
                final now = await file.stat();
                if (now.modified != stat.modified || now.size != stat.size) {
                  throw const FileSystemException('memory changed during read');
                }
                await _seen(name, hash, file);
              });
            } finally {
              await input.close();
            }
          } else {
            await _seen(name, hash, file);
          }
        }
        for (final name in missing) {
          if (pending.contains(name) ||
              previous[name]!.read<String>('hash').isEmpty) {
            continue;
          }
          final file = await _file(name);
          if (file == null || await file.exists()) continue;
          await db.transaction(() async {
            await db.customStatement(
              'INSERT OR REPLACE INTO lp_documents VALUES(?,0,?,?,?)',
              [name, '', 0, ''],
            );
            await db.customStatement(
              'DELETE FROM lp_documents WHERE name=? AND part>0',
              [name],
            );
            await _seen(name, '', null);
          });
        }
      } on FileSystemException {
        // 无法完整枚举不能推断为删除。下轮继续检查。
      }
    }
    _lastScan = DateTime.now();
  }

  /// 整份校验成功才交给读取者。断电或撤销时保留待完成标记，下一次重查基线。
  Future<void> materialize(Future<void> Function() check) async {
    final pending = await db
        .customSelect('SELECT name FROM lp_doc_pending')
        .get();
    for (final row in pending) {
      final name = row.read<String>('name');
      final file = await _file(name);
      if (file == null) continue;
      final args = [Variable.withString(name)];
      final head = await db
          .customSelect(
            'SELECT hash,chunks FROM lp_documents WHERE name=? AND part=0',
            variables: args,
          )
          .getSingleOrNull();
      if (head == null) continue;
      final hash = head.read<String>('hash');
      final n = head.read<int>('chunks');
      if (n < 0 || n == 0 && hash.isNotEmpty) continue;
      if (n > 0) {
        final count = await db
            .customSelect(
              'SELECT count(*) AS n FROM lp_documents WHERE name=? AND hash=? AND chunks=? AND part>=0 AND part<?',
              variables: [
                ...args,
                Variable.withString(hash),
                Variable.withInt(n),
                Variable.withInt(n),
              ],
            )
            .getSingle();
        if (count.read<int>('n') != n) continue;
      }
      final baseline =
          (await db
                  .customSelect(
                    'SELECT hash FROM lp_doc_seen WHERE name=?',
                    variables: args,
                  )
                  .getSingleOrNull())
              ?.read<String>('hash');
      final current = await file.exists() ? await _digest(file) : '';
      if (current != hash && current != (baseline ?? '')) {
        // 网络传输中重新编辑过，保留收到的版本，再发布本机编辑。
        await preserve(db, name);
        await db.customStatement('DELETE FROM lp_doc_pending WHERE name=?', [
          name,
        ]);
        await db.customStatement('DELETE FROM lp_doc_seen WHERE name=?', [
          name,
        ]);
        _lastScan = null;
        continue;
      }
      if (current != hash) {
        await check();
        if (await _file(name) == null) continue;
        if (n == 0) {
          if (await file.exists()) await file.delete();
        } else {
          await file.parent.create(recursive: true);
          if (await _file(name) == null) continue;
          final tmp = File('${file.path}.${const Uuid().v4()}.tmp');
          await tmp.create(exclusive: true);
          try {
            final output = await tmp.open(mode: FileMode.writeOnly);
            try {
              for (var i = 0; i < n; i++) {
                final chunk = await db
                    .customSelect(
                      'SELECT payload FROM lp_documents WHERE name=? AND part=? AND hash=?',
                      variables: [
                        ...args,
                        Variable.withInt(i),
                        Variable.withString(hash),
                      ],
                    )
                    .getSingleOrNull();
                if (chunk == null) break;
                await output.writeFrom(
                  base64Decode(chunk.read<String>('payload')),
                );
              }
              await output.flush();
            } finally {
              await output.close();
            }
            if (await _digest(tmp) != hash) continue;
            if (await _file(name) == null) continue;
            if ((await file.exists() ? await _digest(file) : '') != current) {
              continue;
            }
            await tmp.rename(file.path);
          } finally {
            if (await tmp.exists()) await tmp.delete();
          }
        }
      }
      await db.transaction(() async {
        await _seen(name, hash, n == 0 ? null : file);
        await db.customStatement('DELETE FROM lp_doc_pending WHERE name=?', [
          name,
        ]);
      });
    }
  }
}
