import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../../core/partner/companion_look.dart';
import '../../core/partner/persona_keys.dart';
import '../../router/model_client.dart';
import 'desktop_lead_conversations.dart';
import '../executors/codex_work_port.dart';
import '../executors/agy_work_port.dart';
import '../executors/work_tool_port.dart';
import '../local_rpc.dart';
import '../storage_root.dart';
import '../workspaces/desktop_workspace_service.dart';
import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_root_registry.dart';
import 'desktop_office_browser.dart';
import 'desktop_office_sessions.dart';
import 'desktop_tool_scope.dart' show localCodexSourceId;

/// Only the authenticated window or the fully paired owner may reach this
/// endpoint. Paths select a directory, never an executable or a shell.
final class DesktopOfficeService {
  DesktopOfficeService(
    this.storage,
    DesktopWorkspaces workspaces,
    this.paused, {
    this.peopleFor,
    this.client,
    this.assets,
  }) : registry = DesktopWorkspaceRegistry.open(storage),
       browser = DesktopOfficeBrowser.open(
         storage: storage,
         workspaces: workspaces,
       );
  final Future<List<RpcValues>> Function(String root)? peopleFor;
  final Future<RouterModelClient?> Function()? client;
  final Future<String> Function(String)? assets;
  DesktopLeadConversations? _conversations;
  final DesktopStorage storage;
  final DesktopWorkspaceRegistry registry;
  final DesktopOfficeBrowser browser;
  final bool Function() paused;
  // Resolve only the local installation. No executable path, flags or
  // environment variables can be supplied by a phone or a workspace.
  ({String path, String revision})? _antigravity() {
    final local = Platform.environment['LOCALAPPDATA'];
    if (!Platform.isWindows || local == null || !p.isAbsolute(local)) {
      return null;
    }
    final path = p.join(local, 'agy', 'bin', 'agy.exe');
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final file = File(path);
      if (!p.equals(file.resolveSymbolicLinksSync(), path)) return null;
      final stat = file.statSync();
      return (
        path: path,
        revision: sha256
            .convert(
              utf8.encode(
                jsonEncode([
                  path,
                  stat.size,
                  stat.modified.microsecondsSinceEpoch,
                ]),
              ),
            )
            .toString(),
      );
    } on FileSystemException {
      return null;
    }
  }

  DesktopOfficeSessions? _live;
  bool _creating = false, _closed = false;
  bool get busy =>
      _creating || (_conversations?.busy ?? false) || (_live?.busy ?? false);

  Future<DesktopWorkspaceGrantRecord> _root(String id) async {
    final root = registry.load()[id];
    if (root == null || _closed) {
      throw const WorkToolFailure('找不到原工作区，请重新选择。');
    }
    final actual = await FileSystemWorkspaceBackend().inspectRoot(root.path);
    if (root.identityDigest != actual.identityDigest ||
        !p.equals(root.path, actual.canonicalPath)) {
      throw const WorkToolFailure('目录身份已变化，请重新选择。');
    }
    return root;
  }

  DesktopOfficeSessions get sessions {
    if (_closed) {
      throw LocalRpcError.unavailable;
    }
    return _live ??= DesktopOfficeSessions(
      sqlite3.open(
        storage.managedFile('workspaces', const [
          'office-sessions.sqlite',
        ]).path,
      ),
      rootFor: _root,
      capture: (root, paths) async {
        final outputs = <RpcValues>[];
        final seen = <String>{};
        for (final path in paths) {
          if (outputs.length >= 8) {
            break;
          }
          final file = p.isAbsolute(path) ? path : p.join(root.path, path);
          if (!p.equals(p.dirname(p.normalize(file)), root.path)) {
            continue;
          }
          final name = p.basename(file);
          if (!seen.add(name)) {
            continue;
          }
          try {
            outputs.add(await _preview(root, name, null));
          } on FileSystemException {
            continue;
          } on LocalRpcError {
            continue;
          } on WorkToolFailure {
            continue;
          }
        }
        return outputs;
      },
      open: (root, options, current) async {
        bool valid() =>
            current() &&
            !_closed &&
            registry.load()[root.rootId]?.identityDigest == root.identityDigest;
        if (options['provider'] == 'agy') {
          final source = _antigravity();
          if (source == null || source.revision != options['programRevision']) {
            throw const WorkToolFailure('Antigravity 已变化或暂时不可用，请重新打开工作区核对。');
          }
          return AgyWorkPort.open(
            root: root,
            executable: source.path,
            resume: options['external'] as String?,
            isCurrent: () =>
                valid() && _antigravity()?.revision == source.revision,
          );
        }
        if (options['provider'] != 'codex') {
          throw const WorkToolFailure('无法确认原执行工具。');
        }
        return CodexWorkPort.open(
          root: root,
          writable: options['writable'] == true,
          resume: options['external'] as String?,
          model: options['model'] as String?,
          effort: options['effort'] as String?,
          accountId: localCodexSourceId(root),
          isCurrent: valid,
        );
      },
    );
  }

  Future<RpcValues> handle(
    RpcValues params,
    Future<void> Function() recheck, {
    Future<void> Function()? continued,
  }) async {
    try {
      if (_closed) {
        throw LocalRpcError.unavailable;
      }
      await recheck();
      final action = params['action'];
      if (paused() &&
          const {
            'start',
            'send',
            'create',
            'resume',
            'leadSend',
          }.contains(action)) {
        throw const WorkToolFailure('电脑已暂停接收新工作。');
      }
      final RpcValues result;
      if (const {
        'leadFile',
        'leadReceipt',
        'leadRead',
        'leadSend',
        'leadStop',
      }.contains(action)) {
        if (peopleFor == null || assets == null || client == null) {
          throw LocalRpcError.unavailable;
        }
        final service = _conversations ??= DesktopLeadConversations(
          sessions.db,
          rootFor: _root,
          paused: paused,
          assets: assets!,
          client: client!,
          preview: _preview,
          person: (id, root) async =>
              (await peopleFor!(root)).where((p) => p['id'] == id).firstOrNull,
        );
        result = await service.handle(params, recheck, continued ?? recheck);
      } else {
        result = await _handle(params, recheck);
      }
      await recheck();
      return result;
    } on DesktopOfficeFailure catch (e) {
      return {'error': e.message};
    } on WorkToolFailure catch (e) {
      return {'error': e.message};
    } on FileSystemException {
      return {'error': '电脑上的目录或文件不可读，请刷新后重试。'};
    } on StorageFailure {
      return {'error': '电脑上保存的位置已变化，请重新选择。'};
    }
  }

  Future<RpcValues> _handle(
    RpcValues m,
    Future<void> Function() recheck,
  ) async {
    String field(String key) {
      final value = m[key];
      if (value is! String || value.isEmpty || value.length > 4096) {
        throw LocalRpcError.invalidParams;
      }
      return value;
    }

    final cursor = m['cursor'] ?? 0;
    if (cursor is! int || cursor < 0) {
      throw LocalRpcError.invalidParams;
    }
    switch (m['action']) {
      case 'profiles':
        final incoming = m['request'];
        if (incoming is! Map) throw LocalRpcError.invalidParams;
        final db = sessions.db;
        db.execute(
          'CREATE TABLE IF NOT EXISTS office_profiles (name TEXT PRIMARY KEY, stamp INTEGER NOT NULL, value TEXT NOT NULL)',
        );
        final response = <String, Object?>{};
        for (final key in [
          'active',
          ...PartnerPersonaKeys.productionPersonas,
        ]) {
          final entry = incoming[key];
          if (entry is! Map || entry['at'] is! int) continue;
          final stamp = entry['at'] as int;
          final value = entry['value'];
          if (stamp < 0 ||
              stamp >
                  DateTime.now()
                      .add(const Duration(days: 1))
                      .microsecondsSinceEpoch ||
              (key == 'active'
                  ? value is! String ||
                        !PartnerPersonaKeys.productionPersonas.contains(value)
                  : value is! Map || value['personaKey'] != key)) {
            throw LocalRpcError.invalidParams;
          }
          final encoded = jsonEncode(value);
          if (encoded.length > 32768) throw LocalRpcError.invalidParams;
          db.execute(
            'INSERT INTO office_profiles(name,stamp,value) VALUES(?,?,?) ON CONFLICT(name) DO UPDATE SET stamp=excluded.stamp,value=excluded.value WHERE excluded.stamp>stamp',
            [key, stamp, encoded],
          );
          final saved = db.select(
            'SELECT stamp,value FROM office_profiles WHERE name=?',
            [key],
          ).single;
          response[key] = {
            'at': saved['stamp'],
            'value': jsonDecode(saved['value'] as String),
          };
        }
        return {'profiles': response};
      case 'look':
        final persona = field('id');
        final option = m['option'];
        if (!PartnerPersonaKeys.productionPersonas.contains(persona) ||
            option != null &&
                (!CompanionLook.valid(option) || m['revision'] is! int)) {
          throw LocalRpcError.invalidParams;
        }
        final db = sessions.db;
        db.execute(
          'CREATE TABLE IF NOT EXISTS office_looks(person TEXT PRIMARY KEY,choice TEXT NOT NULL,revision INTEGER NOT NULL)',
        );
        final scope = sha256
            .convert(utf8.encode('${storage.channel.name}.${storage.vaultId}'))
            .toString()
            .substring(0, 32);
        final old = db.select('SELECT * FROM office_looks WHERE person=?', [
          persona,
        ]).firstOrNull;
        final revision = old?['revision'] as int? ?? 0;
        if (option != null &&
            m['revision'] == revision &&
            old?['choice'] != option) {
          db.execute('INSERT OR REPLACE INTO office_looks VALUES(?,?,?)', [
            persona,
            option,
            revision + 1,
          ]);
          return {'scope': scope, 'revision': revision + 1, 'option': option};
        }
        return {'scope': scope, 'revision': revision, 'option': old?['choice']};
      case 'list':
        final roots = registry.load().values;
        final agy = _antigravity()?.revision;
        return {
          'roots': [
            for (final root in roots)
              {
                ...root.toJson(),
                'agy': ?agy,
                'leads': [
                  for (final person
                      in await peopleFor?.call(root.rootId) ??
                          const <RpcValues>[])
                    {
                      for (final key in const [
                        'id',
                        'name',
                        'avatarKey',
                        'mandate',
                      ])
                        key: person[key],
                    },
                ],
                'sessions': sessions.list(root.rootId).take(10).toList(),
                'more': sessions.list(root.rootId, offset: 10).isNotEmpty,
              },
          ],
        };
      case 'browse':
        final path = m['path'];
        if (path != null && path is! String) {
          throw LocalRpcError.invalidParams;
        }
        return (await browser.list(
          path: path as String?,
          cursor: cursor,
        )).toJson();
      case 'inspect':
        return (await browser.inspect(field('path'))).toJson();
      case 'create':
        if (_creating) {
          throw const WorkToolFailure('正在登记文件夹，请稍后核实。');
        }
        _creating = true;
        try {
          final result = await browser.createWorkspace(
            operationId: field('operation'),
            path: field('path'),
            expectedIdentityDigest: field('identity'),
          );
          return {...result.toJson(), 'agy': ?_antigravity()?.revision};
        } finally {
          _creating = false;
        }
      case 'models':
        final root = await _root(field('root'));
        final choices = await CodexWorkPort.choices(
          root: root,
          accountId: localCodexSourceId(root),
          isCurrent: () => !_closed,
        );
        return {
          'models': [
            for (final choice in choices)
              {'model': choice.model, 'efforts': choice.efforts},
          ],
        };
      case 'threads':
        final root = await _root(field('root'));
        return {'sessions': sessions.list(root.rootId, offset: cursor)};
      case 'read':
        return sessions.read(field('id'), before: cursor);
      case 'receipt':
        return sessions.receipt(field('operation'));
      case 'start':
      case 'send':
      case 'resume':
      case 'stop':
      case 'answer':
        return sessions.act(m, recheck);
      case 'files':
      case 'preview':
        final root = await _root(field('root'));
        if (m['identity'] != root.identityDigest) {
          throw const WorkToolFailure('请重新选择工作区。');
        }
        if (m['action'] == 'files') {
          return (await browser.list(
            path: root.path,
            cursor: cursor,
            foldersOnly: false,
          )).toJson();
        }
        if (m.containsKey('id')) {
          return sessions.original(
            field('id'),
            field('name'),
            field('digest'),
            root.rootId,
          );
        }
        return _preview(root, field('name'), m['digest']);
      default:
        throw LocalRpcError.forbidden;
    }
  }

  Future<RpcValues> _preview(
    DesktopWorkspaceGrantRecord root,
    String name,
    Object? expected,
  ) async {
    if (p.basename(name) != name ||
        name.startsWith('.') ||
        name.contains(RegExp(r'[:/\\]')) ||
        !const {
          '.md',
          '.markdown',
          '.html',
          '.htm',
          '.txt',
          '.csv',
          '.json',
          '.png',
          '.jpeg',
          '.jpg',
          '.webp',
        }.contains(p.extension(name).toLowerCase())) {
      throw const WorkToolFailure('这类文件请在电脑上打开。');
    }
    final file = File(p.join(root.path, name));
    Future<void> verify() async {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          !p.equals(await file.resolveSymbolicLinks(), file.absolute.path) ||
          !p.isWithin(root.path, file.absolute.path)) {
        throw LocalRpcError.denied;
      }
    }

    await verify();
    final handle = await file.open();
    try {
      const limit = 128 * 1024;
      final bytes = await handle.read(limit + 1);
      if (bytes.length > limit) {
        throw const WorkToolFailure('文件较大，请在电脑上打开原件。');
      }
      final digest = sha256.convert(bytes).toString();
      await verify();
      await _root(root.rootId);
      if (expected != null && digest != expected) {
        throw const WorkToolFailure('文件已更新，请重新选择版本。');
      }
      return {'name': name, 'data': base64Encode(bytes), 'digest': digest};
    } finally {
      await handle.close();
    }
  }

  Future<void> close() async {
    _closed = true;
    await _conversations?.close();
    await _live?.close();
  }
}
