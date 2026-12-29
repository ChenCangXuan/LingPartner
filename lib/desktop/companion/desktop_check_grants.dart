import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/work/work_types.dart';
import '../../data/db/databases.dart';
import '../background_entry.dart' show DesktopLeads;
import '../local_rpc.dart';
import '../storage_root.dart';
import '../windows_storage_host.dart';
import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_observation_models.dart';
import '../workspaces/workspace_root_registry.dart';

typedef _Grants = Map<String, DesktopWorkspaceGrantRecord>;
typedef _Snapshot = ({int version, _Grants grants});
typedef _Preview = ({
  String id,
  int version,
  WorkspaceRootInspection folder,
  Stopwatch age,
});

/// 每个打开的私人库持有一个实例。仅本机窗口可管理，配对权限由宿主另验。
/// 不订阅观察目录，不读取文件内容，不把稳定的目录身份当作可续用的授权。
final class DesktopCheckGrants {
  DesktopCheckGrants({
    required DesktopStorage storage,
    required PartnerDatabase database,
    required this._scope,
  }) : _storage = storage,
       _vault = storage.vaultId,
       _db = database;

  final DesktopStorage _storage;
  final String _vault;
  final PartnerDatabase _db;
  final WorkScope _scope;
  final _files = FileSystemWorkspaceBackend();
  static const _uuid = Uuid();
  static const _table = 'desktop_check_grants';
  _Preview? _preview;

  void _checkScope() {
    final owner = DesktopLeads.scopeFor(
      channel: _storage.channel,
      user: _storage.userId,
    );
    if (_scope.account != owner.account ||
        _scope.persona != owner.persona ||
        _storage.vaultId != _vault) {
      throw LocalRpcError.denied;
    }
  }

  /// 只返回当前身份仍相符的目录。派发前仍须用授权代号重新核对。
  Future<Map<String, DesktopWorkspaceGrantRecord>> roots() async {
    _checkScope();
    final state = await _read();
    return Map.unmodifiable(await _available(state.grants));
  }

  Future<RpcValues> handle(String method, RpcValues params) async {
    _checkScope();
    DesktopCheckRpc.validate(method, params);
    if (method == 'checks.folders') {
      final state = await _read();
      final path = params['path'] as String?;
      if (path != null) {
        final folder = await _inspect(path);
        _checkNew(state.grants, folder);
        final id = _uuid.v4();
        _preview = (
          id: id,
          version: state.version,
          folder: folder,
          age: Stopwatch()..start(),
        );
        return {
          'version': state.version,
          'previewId': id,
          'path': folder.canonicalPath,
        };
      }
      final available = await _available(state.grants);
      return {
        'version': state.version,
        'items': [
          for (final entry in state.grants.entries)
            {
              'grantId': entry.key,
              'path': entry.value.path,
              'available': available.containsKey(entry.key),
            },
        ],
      };
    }
    return _storage.write(
      () => _db.transaction(() async {
        final state = await _read();
        if (state.version != params['expectedVersion']) {
          throw LocalRpcError.conflict;
        }
        final String id;
        if (method == 'checks.grant') {
          final preview = _preview;
          if (preview == null ||
              preview.id != params['previewId'] ||
              preview.version != state.version ||
              preview.age.elapsed >= const Duration(minutes: 5)) {
            throw LocalRpcError.conflict;
          }
          _preview = null;
          final folder = await _inspect(preview.folder.canonicalPath);
          if (folder.identityDigest != preview.folder.identityDigest) {
            throw LocalRpcError.conflict;
          }
          _checkNew(state.grants, folder);
          id = _uuid.v4();
          state.grants[id] = DesktopWorkspaceGrantRecord(
            rootId: workspaceRootIdForIdentity(folder.identityDigest),
            identityDigest: folder.identityDigest,
            name: String.fromCharCodes(
              p.basename(folder.canonicalPath).runes.take(80),
            ),
            path: folder.canonicalPath,
            createdAt: DateTime.now().millisecondsSinceEpoch,
          );
        } else {
          id = params['grantId'] as String;
          if (state.grants.remove(id) == null) throw LocalRpcError.conflict;
        }
        await _save(state);
        return <String, Object?>{
          'operationId': params['operationId'],
          'receiptId': params['operationId'],
          'version': state.version + 1,
          'grantId': id,
        };
      }),
    );
  }

  void _checkNew(_Grants grants, WorkspaceRootInspection folder) {
    if (grants.length >= DesktopCheckRpc.limit) throw LocalRpcError.tooLarge;
    if (grants.values.any(
      (g) =>
          g.identityDigest == folder.identityDigest ||
          p.equals(g.path, folder.canonicalPath),
    )) {
      throw LocalRpcError.conflict;
    }
  }

  Future<_Grants> _available(_Grants grants) async {
    final valid = <String, DesktopWorkspaceGrantRecord>{};
    for (final entry in grants.entries) {
      final record = entry.value;
      try {
        final folder = await _inspect(record.path);
        if (folder.identityDigest == record.identityDigest) {
          valid[entry.key] = record;
        }
      } on LocalRpcError {
        // 本机仍列出已失效的授权，可按原代号撤销。其他目录照常使用。
      }
    }
    _checkScope();
    return valid;
  }

  Future<WorkspaceRootInspection> _inspect(String path) async {
    if (!Platform.isWindows || !DesktopCheckRpc.validPath(path)) {
      throw LocalRpcError.denied;
    }
    final normalized = p.normalize(path);
    _guard(normalized);
    try {
      // 仅接受本机卷，拒绝网络映射。inspectRoot 拒绝路径上任一重解析点。
      WindowsStorageHost().volume(normalized);
      final folder = await _files.inspectRoot(normalized);
      if (!DesktopCheckRpc.validPath(folder.canonicalPath) ||
          !p.equals(normalized, folder.canonicalPath)) {
        throw LocalRpcError.denied;
      }
      _guard(folder.canonicalPath);
      for (var dir = Directory(folder.canonicalPath); ; dir = dir.parent) {
        if (FileSystemEntity.typeSync(
              p.join(dir.path, '.ling-root.json'),
              followLinks: false,
            ) !=
            FileSystemEntityType.notFound) {
          throw LocalRpcError.denied;
        }
        if (p.equals(dir.path, dir.parent.path)) break;
      }
      return folder;
    } on Object {
      throw LocalRpcError.denied;
    }
  }

  void _guard(String path) {
    final env = Platform.environment;
    bool covers(String other) =>
        p.equals(path, other) || p.isWithin(path, other);
    bool overlaps(String other) => covers(other) || p.isWithin(other, path);
    final protected = [
      _storage.root.directory.path,
      ?_storage.previousAfterRestart?.directory.path,
      ?_storage.interruptedCopy?.path,
      p.dirname(Platform.resolvedExecutable),
      for (final key in const [
        'SystemRoot',
        'windir',
        'ProgramFiles',
        'ProgramW6432',
        'ProgramFiles(x86)',
        'ProgramData',
        'APPDATA',
      ])
        ?env[key],
    ];
    final parts = p.split(path.toLowerCase()).skip(1);
    final profile = env['USERPROFILE'];
    final local = env['LOCALAPPDATA'];
    final temp = Directory.systemTemp.path;
    if (protected.any(overlaps) ||
        (profile != null && covers(profile)) ||
        covers(temp) ||
        (local != null && overlaps(local) && !p.isWithin(temp, path)) ||
        (parts.first == 'users' && parts.length <= 2) ||
        const {
          'windows',
          'program files',
          'program files (x86)',
          'programdata',
          'system volume information',
          r'$recycle.bin',
          'recovery',
        }.contains(parts.first) ||
        parts.any(
          const {
            '.ssh',
            '.gnupg',
            '.aws',
            '.azure',
            '.kube',
            '.codex',
            '.gemini',
          }.contains,
        )) {
      throw LocalRpcError.denied;
    }
  }

  // 与负责人共用私人库。首次明确授权才建表，空列表也保留版本，防止旧确认重放。
  Future<_Snapshot> _read() async {
    final empty = (version: 0, grants: <String, DesktopWorkspaceGrantRecord>{});
    final exists = await _db
        .customSelect(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='$_table'",
        )
        .getSingleOrNull();
    if (exists == null) return empty;
    final row = await _db
        .customSelect(
          'SELECT version, grants FROM $_table '
          'WHERE account_key=? AND persona_key=? AND vault_id=?',
          variables: [
            Variable<String>(_scope.account),
            Variable<String>(_scope.persona),
            Variable<String>(_vault),
          ],
        )
        .getSingleOrNull();
    if (row == null) return empty;
    final version = row.read<int>('version');
    final raw = jsonDecode(row.read<String>('grants'));
    if (version < 1 ||
        raw is! RpcValues ||
        raw.length > DesktopCheckRpc.limit) {
      throw LocalRpcError.failed;
    }
    final grants = <String, DesktopWorkspaceGrantRecord>{};
    for (final entry in raw.entries) {
      final g = DesktopWorkspaceGrantRecord.fromJson(entry.value);
      if (g == null ||
          !DesktopCheckRpc.validId(entry.key) ||
          !DesktopCheckRpc.validPath(g.path)) {
        throw LocalRpcError.failed;
      }
      grants[entry.key] = g;
    }
    return (version: version, grants: grants);
  }

  Future<void> _save(_Snapshot state) async {
    _checkScope();
    await _db.customStatement(
      'CREATE TABLE IF NOT EXISTS $_table ('
      'account_key TEXT NOT NULL, persona_key TEXT NOT NULL, vault_id TEXT NOT NULL, '
      'version INTEGER NOT NULL, grants TEXT NOT NULL, '
      'PRIMARY KEY(account_key, persona_key, vault_id))',
    );
    await _db.customStatement(
      'INSERT INTO $_table(account_key, persona_key, vault_id, version, grants) '
      'VALUES(?, ?, ?, ?, ?) ON CONFLICT(account_key, persona_key, vault_id) '
      'DO UPDATE SET version=excluded.version, grants=excluded.grants',
      [
        _scope.account,
        _scope.persona,
        _vault,
        state.version + 1,
        jsonEncode(state.grants),
      ],
    );
  }
}
