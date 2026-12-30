import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../../core/partner/companion_look.dart';
import '../../core/partner/persona_keys.dart';
import '../../router/model_client.dart';
import 'desktop_lead_conversations.dart';
import '../../features/leads/domain/lead_profile.dart';
import '../local_rpc_office.dart';
import 'desktop_chat_service.dart';
import 'workspace_lead_service.dart';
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
import 'desktop_office_dsh.dart';
import 'desktop_office_local_dsh.dart';
import '../desktop_account.dart';
import 'desktop_dsh_launcher.dart';
import 'desktop_managed_dsh.dart';
import 'desktop_tool_policy.dart';
import 'desktop_tool_scope.dart' show localCodexSourceId, desktopToolScope;

part 'desktop_office_tool_catalog.dart';

/// Only the authenticated window or the fully paired owner may reach this
/// endpoint. Paths select a directory, never an executable or a shell.
final class DesktopOfficeService {
  DesktopOfficeService(
    this.storage,
    DesktopWorkspaces workspaces,
    this.paused, {
    this.peopleFor,
    this.appointments,
    this.chatFor,
    this.client,
    this.assets,
    this.dsh,
    this.remoteReserved,
    this.remoteRemembered,
    this.localLauncher,
    this.localVault,
  }) : registry = DesktopWorkspaceRegistry.open(storage),
       browser = DesktopOfficeBrowser.open(
         storage: storage,
         workspaces: workspaces,
       );
  final WorkspaceLeadService? appointments;
  final DesktopChatService? Function(String persona)? chatFor;
  final Future<List<RpcValues>> Function(String root)? peopleFor;
  final Future<RouterModelClient?> Function()? client;
  final Future<String> Function(String)? assets;
  DesktopLeadConversations? _conversations;
  final ResolveOfficeDsh? dsh;
  final bool Function(String rootId)? remoteReserved;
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

  final Future<bool> Function(String)? remoteRemembered;
  final DesktopDshLauncher? localLauncher;
  final DesktopAccount? localVault;

  String get _localOwner =>
      desktopToolScope([storage.channel.name, storage.userId, storage.vaultId]);

  late final _managed = DesktopManagedDsh(
    launcher: localLauncher ?? WindowsDshLauncher(),
    vault: localVault ?? DesktopAccount.device(storage.channel.name),
    owner: () => _localOwner,
    canRun: () =>
        !_closed && !paused() && sessions.policy.enabled(DesktopProvider.dsh),
    remoteReserved: (id) => remoteReserved?.call(id) == true,
    authorize: (root) {
      if (_closed) return false;
      sessions.policy.require('dsh', root.rootId, writable: true);
      final record = registry.load()[root.rootId];
      return record != null &&
          record.path == root.path &&
          record.createdAt == root.createdAt &&
          record.identityDigest == root.identityDigest;
    },
  );

  Future<void> restoreLocalDsh() => _managed.restore();

  Future<void> prepareRemote(String id) async {
    if (_closed || sessions.active(DesktopProvider.dsh, id) > 0) {
      throw const WorkToolFailure('请等这个工作区的 DSH 会话完成后再切换主机。');
    }
    await _managed.release(id);
  }

  Future<RpcValues> localDsh(RpcValues params) async {
    if (_closed ||
        params['action'] != 'localDsh' ||
        !validateOfficeManagement(params)) {
      throw LocalRpcError.denied;
    }
    final request = params['request'] as String;
    final policy = sessions.policy;
    final rev = policy.revision;
    if (request == 'enable' &&
        _managed.linkedRoots.any(
          (id) => sessions.active(DesktopProvider.dsh, id) > 0,
        )) {
      return {'error': '本机 DSH 正在工作，等它完成后再切换版本。'};
    }
    try {
      final result = await _managed.control(
        request,
        expected: params['option'] as String?,
      );
      if (_closed) throw LocalRpcError.unavailable;
      if (request == 'enable' && !policy.enabled(DesktopProvider.dsh)) {
        policy.configure({
          'revision': rev,
          'provider': 'dsh',
          'enabled': true,
        }, available: true);
        await _managed.reconcile();
      }
      return result;
    } on WorkToolFailure catch (e) {
      return {'error': e.message};
    } on Object {
      return {'error': '未能保存本机 DSH 设置，请重试。'};
    }
  }

  // A disconnected remote workspace is still a remote destination. Never
  // redirect an existing remote job into the local directory.
  Future<DesktopOfficeDsh?> _remote(DesktopWorkspaceGrantRecord root) async {
    final reserved = remoteReserved?.call(root.rootId) == true;
    final remote = await dsh?.call(root);
    if (remote != null) return remote;
    if (reserved ||
        remoteReserved?.call(root.rootId) == true ||
        (_managed.enabled &&
            await remoteRemembered?.call(root.rootId) == true)) {
      throw const WorkToolFailure('此工作区使用远程 DSH，请恢复连接或撤销远程设置。');
    }
    return null;
  }

  Future<DesktopOfficeDsh> _mapping(
    DesktopWorkspaceGrantRecord root,
    String expected,
  ) async {
    final remote = await _remote(root);
    if (remote != null) return remote;
    try {
      return await _managed.resolve(root, expected);
    } on LocalDshFailure catch (error) {
      throw WorkToolFailure(error.message);
    }
  }

  Future<String> _source(
    DesktopWorkspaceGrantRecord? root,
    DesktopProvider key,
  ) async {
    switch (key) {
      case DesktopProvider.dsh:
        if (root == null) throw const WorkToolFailure('请先选择工作区。');
        final remote = await _remote(root);
        if (remote == null) return _managed.choice(root);
        await remote.verify(root);
        return remote.option;
      case DesktopProvider.agy:
        final agy = _antigravity();
        if (agy == null || root != null && p.isWithin(root.path, agy.path)) {
          throw const WorkToolFailure('没有找到工作区外受信任的 Antigravity 安装。');
        }
        return agy.revision;
      case DesktopProvider.codex:
        final program = await CodexWorkPort.verifiedProgram(root);
        final stat = await File(program.path).stat();
        if (stat.type != FileSystemEntityType.file) {
          throw const WorkToolFailure('未找到 Codex。');
        }
        return sha256
            .convert(
              utf8.encode(
                jsonEncode([
                  program.path,
                  stat.size,
                  stat.modified.microsecondsSinceEpoch,
                ]),
              ),
            )
            .toString();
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
      paused: paused,
      checkSource: _source,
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
        if (options['provider'] == 'dsh') {
          final target = await _mapping(
            root,
            options['programRevision'] as String,
          );
          return target.open(root, options['programRevision'] as String, () {
            sessions.policy.require('dsh', root.rootId, writable: true);
            return !paused() && valid();
          }, options['external'] as String?);
        }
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
          requireAccount: true,
          expectedAccount: options['account'] as String?,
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
      if (action == 'dshMapping' || action == 'localDsh') {
        throw LocalRpcError.forbidden;
      }
      validateOfficeManagement(params);
      if (paused() &&
          const {
            'start',
            'send',
            'create',
            'resume',
            'leadSend',
            'leadAppoint',
            'leadGenerate',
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
          sessions: sessions,
          accountScope: () => jsonEncode([
            storage.channel.name,
            storage.userId,
            storage.vaultId,
          ]),
          chatFor: chatFor,
          verifyTool: sessions.verifyLeadWork,
          threadChanges: sessions.threadChanges,
          profileFor: (text) {
            final profile = LeadProfile.read(text);
            return (
              reportEnabled: profile.reportEnabled,
              report: profile.report,
            );
          },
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
      case 'tools':
      case 'configureTools':
        return _tools(m, recheck);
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
                      for (final key in const ['id', 'name', 'avatarKey'])
                        key: person[key],
                      'mandate': LeadProfile.read(
                        person['mandate'] as String? ?? '',
                      ).mandate,
                      'defaultEngine': ?person['defaultEngine'],
                      'reportEnabled': LeadProfile.read(
                        person['mandate'] as String? ?? '',
                      ).reportEnabled,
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
      case 'leadCandidates':
      case 'leadGenerate':
      case 'leadAppoint':
        final service = appointments;
        if (service == null) throw LocalRpcError.unavailable;
        final root = await _root(field('root'));
        final read = m['action'] == 'leadCandidates';
        Future<void> verify() async {
          await recheck();
          final current = await _root(root.rootId);
          if (_closed ||
              (!read && paused()) ||
              current.identityDigest != m['identity']) {
            throw LocalRpcError.denied;
          }
        }
        await verify();
        final catalog = await _tools({
          'action': 'tools',
          'root': root.rootId,
        }, verify);
        final tools = <String>[
          for (final tool in (catalog['tools'] as List).cast<RpcValues>())
            if (tool['enabled'] == true &&
                tool['allowed'] == true &&
                tool['available'] == true)
              tool['provider'] as String,
        ];
        return service.handle(
          m,
          workspaceLabel: root.name,
          tools: tools,
          recheck: () async {
            await verify();
            if (catalog['revision'] != sessions.policy.revision) {
              throw LocalRpcError.conflict;
            }
          },
        );
      case 'models':
        final root = await _root(field('root'));
        sessions.policy.require('codex', root.rootId, writable: false);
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
    await _managed.close();
    await _live?.close();
  }
}
