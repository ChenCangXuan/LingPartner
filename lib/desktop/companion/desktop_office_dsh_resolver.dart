import 'dart:async';
import 'dart:convert';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/remote_peer_connector.dart';
import '../desktop_account.dart';
import '../executors/dsh_execution_models.dart';
import '../executors/dsh_execution_port.dart';
import '../executors/dsh_execution_write_grant.dart';
import '../local_rpc.dart';
import '../storage_root.dart';
import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_root_registry.dart';
import 'desktop_office_dsh.dart';
import 'desktop_tool_scope.dart';

String officeHostChoice(RemoteUser user, RemoteHost host) => desktopToolScope([
  user.serverUrl.toString(),
  user.provider,
  user.account,
  user.deviceId,
  host.id,
  host.membershipId,
  host.identityKey,
  host.name,
]);

String officeWorkspaceChoice(String host, DshWorkspaceChoice workspace) =>
    desktopToolScope([host, workspace.workspaceId, workspace.path]);

String officeHostLabel(RemoteHost host) {
  final name = host.name
      .replaceAll(
        RegExp(
          r'[\x00-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2066-\u2069]',
        ),
        ' ',
      )
      .trim();
  return name.isEmpty ? 'DSH 电脑' : String.fromCharCodes(name.runes.take(64));
}

typedef OfficeDshRoot = DesktopWorkspaceGrantRecord;

bool _same(OfficeDshRoot? a, OfficeDshRoot b) =>
    a != null &&
    a.rootId == b.rootId &&
    a.createdAt == b.createdAt &&
    a.identityDigest == b.identityDigest &&
    a.path == b.path;

/// Only the authenticated local window may call handle. The phone and the
/// provider service only get resolve. Only explicit restoration may dial a saved host.
final class DesktopOfficeDshResolver {
  factory DesktopOfficeDshResolver(
    DesktopStorage storage, {
    required String device,
    required String? Function(String rootId) controlScope,
    void Function(String, String)? onVerified,
  }) {
    final registry = DesktopWorkspaceRegistry.open(storage);
    final login = DesktopAccount.device(storage.channel.name);
    return DesktopOfficeDshResolver.withDirectory(
      channel: storage.channel,
      device: device,
      vault: login,
      controlScope: controlScope,
      onVerified: onVerified,
      root: (id) async {
        final record = registry.load()[id];
        if (record == null) return null;
        final actual = await FileSystemWorkspaceBackend().inspectRoot(
          record.path,
        );
        return actual.identityDigest == record.identityDigest &&
                p.equals(actual.canonicalPath, record.path) &&
                _same(registry.load()[id], record)
            ? record
            : null;
      },
      user: login.currentUser,
      directory: (owner) => RemoteAccount(
        secrets: login,
        serverUrl: owner.serverUrl,
        deviceName: 'LingPartner Windows',
        peerConnector: flutterPeerConnector,
      ),
    );
  }

  DesktopOfficeDshResolver.withDirectory({
    required this.channel,
    required this.vault,
    required this.device,
    required this.controlScope,
    this.onVerified,
    required this.root,
    required this.user,
    required this.directory,
  });

  final DesktopChannel channel;
  final void Function(String root, String source)? onVerified;
  bool reserved(String rootId) =>
      _pending == rootId || _live.containsKey(rootId);
  final Future<OfficeDshRoot?> Function(String) root;
  final Future<RemoteUser?> Function() user;
  final RemoteAccount Function(RemoteUser) directory;
  final DesktopAccount vault;
  final String device;
  final String? Function(String rootId) controlScope;
  final _live =
      <
        String,
        ({OfficeDshRoot root, DesktopOfficeDsh mapping, String scope})
      >{};
  RemoteAccount? _account;
  DshClient? _client;
  String? _host;
  Timer? _watch;
  bool _closed = false;
  int _epoch = 0;
  String? _attempt, _pending, _attemptRoot;
  int _previewRevision = 0;
  Timer? _deadline;
  ({String nonce, OfficeDshRoot root, String scope, DateTime until})? _offer;

  // Only digests in the channel's account vault. The local root selector
  // never includes a raw directory, account, credential or public key.
  static const _key = 'office.dsh.grants.v1';
  static final _digest = RegExp(r'^[a-f0-9]{64}$');
  String _slot(String id) => desktopToolScope([channel.name, id]);
  String _identity(RemoteUser owner, OfficeDshRoot local, String scope) =>
      desktopToolScope([
        'control-v1',
        channel.name,
        device,
        owner.provider,
        owner.serverUrl.toString(),
        owner.account,
        owner.deviceId,
        local.rootId,
        local.identityDigest,
        local.path,
        local.createdAt,
        scope,
      ]);

  String? _scope(String id) {
    try {
      final value = controlScope(id);
      return value == null || value.trim().isEmpty ? null : value;
    } on Object {
      return null;
    }
  }

  // Serialize read-modify-write with logout, including delayed vault writes.
  Future<void> _tail = Future.value();
  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<Map<String, dynamic>> _records() async {
    final raw = await vault.read(_key);
    if (raw == null) return {};
    final data = jsonDecode(raw) as Map<String, dynamic>;
    for (final entry in data.entries) {
      final value = entry.value;
      if (!_digest.hasMatch(entry.key) ||
          value is! List ||
          value.length != 3 ||
          !value.every((v) => v is String && _digest.hasMatch(v))) {
        throw const FormatException();
      }
    }
    return data;
  }

  Future<void> _save(String? id, [List<String>? value]) => _serial(() async {
    if (id == null) {
      await vault.delete(_key);
      return;
    }
    final data = await _records();
    if (value == null) {
      if (data.remove(_slot(id)) == null) return;
    } else {
      data[_slot(id)] = value;
    }
    if (data.isEmpty) {
      await vault.delete(_key);
    } else {
      await vault.write(_key, jsonEncode(data));
    }
  });

  Future<List<String>?> _saved(
    OfficeDshRoot local,
    String scope,
    RemoteUser owner,
  ) async {
    final value = await _serial(
      () async => (await _records())[_slot(local.rootId)],
    );
    if (value == null || value[0] != _identity(owner, local, scope)) {
      return null;
    }
    return List<String>.from(value as List);
  }

  Future<bool> hasStoredTarget(String id) => _serial(
    () async => (await _records()).containsKey(_slot(id)),
  );

  Future<bool> remembered(String id) async {
    if (_closed) return false;
    final scope = _scope(id);
    final local = await root(id);
    final owner = await user();
    return local != null &&
        owner != null &&
        scope != null &&
        await _saved(local, scope, owner) != null;
  }

  void _drop(String id) {
    _live.remove(id)?.mapping.sessions.revoke();
  }

  Future<void> _retire() async {
    _watch?.cancel();
    _watch = null;
    _host = null;
    _client = null;
    final old = _account;
    _account = null;
    try {
      await old?.close();
    } on Object {
      // All local session grants have already been invalidated.
    }
  }

  Future<void> _detach([String? id]) async {
    _previewRevision++;
    if (id == null || _offer?.root.rootId == id) _offer = null;
    if (id == null || _attemptRoot == id) {
      _attempt = null;
      _attemptRoot = null;
    }
    if (id == null || _pending == id) {
      _epoch++;
      _attempt = null;
      _pending = null;
      _deadline?.cancel();
    }
    if (id == null) {
      for (final key in _live.keys.toList()) {
        _drop(key);
      }
    } else {
      _drop(id);
    }
    if (_live.isEmpty && _pending == null) await _retire();
  }

  /// A host switch only releases local control. Never send a stop request.
  Future<void> disconnect() => _detach();

  /// Without a root, clears every remembered choice (including on sign-out).
  Future<void> revoke([String? rootId]) async {
    final released = _detach(rootId);
    await Future.wait([released, _save(rootId)]);
  }

  Future<void> close() async {
    _closed = true;
    await disconnect();
    await _tail;
  }

  static const _failed = {'error': '未能恢复授权，请核对账号、主机、工作区与控制权限。'};

  Future<RpcValues> handle(RpcValues m) async {
    if (_closed || m['action'] != 'dshMapping') throw LocalRpcError.forbidden;
    final id = m['root'];
    if (m['request'] == 'disconnect' && m.length == 2) {
      await disconnect();
      return {'ok': true};
    }
    if (m['request'] == 'revoke') {
      if (m.length == 2) {
        await revoke();
      } else if (m.length == 3 && id is String && id.isNotEmpty) {
        await revoke(id);
      } else {
        throw LocalRpcError.invalidParams;
      }
      return {'ok': true};
    }
    if (m['request'] == 'status' && m.length == 3) {
      if (_attempt == null ||
          m['id'] != _attempt ||
          (_pending == null &&
              _live[_attemptRoot]?.mapping.sessions.isLive != true)) {
        return _failed;
      }
      return _pending != null ? {'pending': true} : {'ok': true};
    }
    if (id is! String || id.isEmpty) throw LocalRpcError.invalidParams;
    if (m['request'] == 'remembered' && m.length == 3) {
      return {'remembered': await remembered(id)};
    }
    if (_pending != null) return _failed;
    if (m['request'] == 'restore' && m.length == 3) {
      final ticket = const Uuid().v4();
      unawaited(_begin(id, ticket));
      return {'pending': true, 'id': ticket};
    }
    if (m['request'] == 'prepare' && m.length == 3) {
      final revision = ++_previewRevision;
      try {
        final local = await root(id);
        final scope = _scope(id);
        if (local == null ||
            scope == null ||
            revision != _previewRevision ||
            _pending != null) {
          return _failed;
        }
        final nonce = const Uuid().v4();
        _offer = (
          nonce: nonce,
          root: local,
          scope: scope,
          until: DateTime.now().add(const Duration(minutes: 5)),
        );
        return {'id': nonce, 'path': local.path};
      } on Object {
        return _failed;
      }
    }
    final offer = _offer;
    final host = m['digest'];
    final workspace = m['option'];
    final kind = m['kind'];
    if (m['request'] != 'confirm' ||
        (m.length != 6 && m.length != 7) ||
        (m.length == 7 && kind != 'remember' && kind != 'once') ||
        offer == null ||
        offer.root.rootId != id ||
        offer.nonce != m['id'] ||
        !DateTime.now().isBefore(offer.until) ||
        host is! String ||
        !_digest.hasMatch(host) ||
        workspace is! String ||
        !_digest.hasMatch(workspace)) {
      return _failed;
    }
    unawaited(
      _begin(
        id,
        offer.nonce,
        selection: (
          local: offer.root,
          scope: offer.scope,
          host: host,
          workspace: workspace,
          remember: kind == 'remember',
        ),
      ),
    );
    return {'pending': true};
  }

  /// Explicit startup or local-window operation. Never called by resolve.
  Future<bool> restore(String rootId) => _begin(rootId, const Uuid().v4());

  Future<bool> _begin(
    String id,
    String ticket, {
    ({
      OfficeDshRoot local,
      String scope,
      String host,
      String workspace,
      bool remember,
    })?
    selection,
  }) async {
    if (_closed ||
        _pending != null ||
        id.isEmpty ||
        device.trim().isEmpty ||
        channel.name != vault.channel) {
      return false;
    }
    _offer = null;
    final epoch = ++_epoch;
    _attempt = ticket;
    _previewRevision++;
    _attemptRoot = id;
    _pending = id;
    bool current() => !_closed && _epoch == epoch && _pending == id;
    _deadline = Timer(const Duration(seconds: 75), () {
      if (current()) unawaited(_detach(id));
    });
    var success = false;
    try {
      final scope = _scope(id);
      final local = await root(id);
      final owner = await user();
      if (local == null ||
          local.rootId != id ||
          owner == null ||
          scope == null ||
          !current()) {
        return false;
      }
      final String host, workspace;
      if (selection == null) {
        final saved = await _saved(local, scope, owner);
        if (saved == null || !current()) return false;
        host = saved[1];
        workspace = saved[2];
        final existing = _live[id]?.mapping;
        if (existing != null) {
          if (_host != host ||
              desktopToolScope([host, existing.workspaceId, existing.path]) !=
                  workspace) {
            return false;
          }
          success = await resolve(local) != null && current();
          return success;
        }
      } else {
        if (!_same(selection.local, local) || selection.scope != scope) {
          return false;
        }
        host = selection.host;
        workspace = selection.workspace;
      }
      if (_host != null && _host != host) return false;
      if (selection != null) {
        // A one-time choice must never leave a previous remembered grant behind.
        await _save(id);
        if (!current()) return false;
      }
      final account = directory(owner);
      final reuse = _client != null;
      if (!reuse) _account = account;
      final RemoteHost? target;
      try {
        target = await _find(account, host);
        if (target == null || !_owner(owner, await account.currentUser())) {
          return false;
        }
      } finally {
        if (reuse) await account.close();
      }
      if (!_same(await root(id), local) ||
          !_owner(owner, await user()) ||
          !current() ||
          _scope(id) != scope) {
        return false;
      }
      final client = reuse
          ? _client
          : await account.connectHost(
              target,
              confirmNewHost: (_) async => false,
            );
      if (client == null) return false;
      if (!current()) {
        if (!reuse) await client.close();
        return false;
      }
      _client = client;
      _host = host;
      final service = DshExecutionWriteGrant.scope(
        channel: channel.name,
        origin: owner.serverUrl.toString(),
        accountId: owner.account,
        hostId: target.id,
      );
      bool permitted() => current() && _scope(id) == scope;
      final read = await DshExecutionSessions.bind(
        client: client,
        serviceId: service,
        stillAuthorized: permitted,
      );
      final DshWorkspaceChoice? selected;
      try {
        selected = (await read.workspaces())
            .where((w) => officeWorkspaceChoice(host, w) == workspace)
            .singleOrNull;
        if (selected == null ||
            !read.isLive ||
            !_same(await root(id), local) ||
            !_owner(owner, await user()) ||
            !read.isLive) {
          return false;
        }
      } finally {
        read.revoke();
      }
      late final DesktopOfficeDsh mapping;
      var published = false;
      bool allowed() =>
          !_closed &&
          identical(client, _client) &&
          (published ? identical(_live[id]?.mapping, mapping) : current()) &&
          _scope(id) == scope;
      final writer = await DshExecutionSessions.bind(
        client: client,
        serviceId: service,
        stillAuthorized: allowed,
        authorization: const DshExecutionAuthorization.desktopControl(),
      );
      try {
        mapping = DesktopOfficeDsh(
          sessions: writer,
          host: officeHostLabel(target),
          remoteGrant: desktopToolScope([
            _identity(owner, local, scope), host, workspace,
          ]),
          identity: local.identityDigest,
          workspaceId: selected.workspaceId!,
          path: selected.path,
        );
        await mapping.verify(local);
        if (!_same(await root(id), local) ||
            !_owner(owner, await user()) ||
            !writer.isLive) {
          return false;
        }
        if (selection?.remember == true) {
          await _save(id, [_identity(owner, local, scope), host, workspace]);
          if (!writer.isLive) return false;
        }
        if (!current() || !writer.isLive) return false;
        onVerified?.call(
          id,
          desktopToolScope([service, selected.workspaceId, selected.path]),
        );
        _drop(id);
        _live[id] = (root: local, mapping: mapping, scope: scope);
        published = true;
        _monitor();
        success = true;
        return true;
      } finally {
        if (!published) writer.revoke();
      }
    } on Object {
      return false;
    } finally {
      if (current()) {
        _deadline?.cancel();
        _pending = null;
        if (!success) _attempt = null;
        if (_live.isEmpty && _account != null) await _retire();
      }
    }
  }

  bool _owner(RemoteUser a, RemoteUser? b) =>
      b != null &&
      a.account.trim().isNotEmpty &&
      a.deviceId.trim().isNotEmpty &&
      a.account == b.account &&
      a.provider == b.provider &&
      a.deviceId == b.deviceId &&
      a.serverUrl == b.serverUrl;

  Future<RemoteHost?> _find(RemoteAccount account, String expected) async {
    final owner = await account.currentUser();
    if (owner == null || !_owner(owner, await user())) return null;
    final hosts = await account.listHosts().timeout(
      const Duration(seconds: 12),
    );
    final host = hosts
        .where((h) => officeHostChoice(owner, h) == expected)
        .singleOrNull;
    if (host == null ||
        !host.online ||
        host.id.trim().isEmpty ||
        host.id == owner.deviceId ||
        hosts.where((h) => h.id == host.id).length != 1 ||
        host.trust != RemoteHostTrust.pinned ||
        host.identityKey != host.pinnedIdentityKey ||
        !isPartnerLinkIdentityKey(host.identityKey) ||
        !_owner(owner, await user())) {
      return null;
    }
    return host;
  }

  Future<DesktopOfficeDsh?> resolve(OfficeDshRoot local) async {
    final grant = _live[local.rootId];
    final expected = _host;
    if (grant == null || expected == null) return null;
    final mapping = grant.mapping;
    final bound = grant.root;
    var verified = false;
    RemoteAccount? fresh;
    try {
      final owner = await user();
      if (owner != null &&
          _scope(local.rootId) == grant.scope &&
          _same(bound, local) &&
          mapping.sessions.isLive &&
          _same(await root(local.rootId), bound)) {
        // RemoteAccount caches pins. Reopen the directory without dialing.
        fresh = directory(owner);
        if (await _find(fresh, expected) != null) {
          await mapping.verify(local);
          verified =
              _owner(owner, await user()) &&
              _same(await root(local.rootId), bound);
        }
      }
    } on Object {
      // No stale fallback after loss of membership, workspace or connection.
    } finally {
      try {
        await fresh?.close();
      } on Object {
        // A directory lookup never owns the live connection.
      }
    }
    if (!identical(_live[local.rootId]?.mapping, mapping)) return null;
    if (verified && mapping.sessions.isLive) return mapping;
    _drop(local.rootId);
    if (_live.isEmpty && _pending == null) await _retire();
    return null;
  }

  void _monitor() {
    if (_watch != null) return;
    late final Timer timer;
    _watch = timer = Timer(const Duration(seconds: 30), () async {
      for (final grant in _live.values.toList()) {
        if (identical(_live[grant.root.rootId]?.mapping, grant.mapping)) {
          await resolve(grant.root);
        }
      }
      if (!identical(timer, _watch)) return;
      _watch = null;
      if (!_closed && _live.isNotEmpty) _monitor();
    });
  }
}
