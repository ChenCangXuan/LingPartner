import 'dart:async';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:uuid/uuid.dart';

import '../executors/dsh_execution_models.dart';
import '../executors/dsh_execution_port.dart';
import '../executors/dsh_execution_write_grant.dart';
import '../storage_root.dart' show DesktopChannel;
import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_observation_models.dart';
import '../workspaces/workspace_root_registry.dart';
import 'desktop_office_dsh.dart';

part 'desktop_office_local_dsh_http.dart';

enum LocalDshFailure implements Exception {
  address('本机 DSH 启动信息无效，请重试。'),
  permission('本机 DSH 或工作区权限已变化，请刷新。'),
  workspace('本机 DSH 未能匹配唯一的工作区，请检查该文件夹。'),
  connection('本机 DSH 连接失败，请在管理工具中重试。');

  const LocalDshFailure(this.message);
  final String message;
}

const _invalid = LocalDshFailure.address;
const _denied = LocalDshFailure.permission;
const _failed = LocalDshFailure.connection;

/// Supplied only by the authenticated desktop background. Re-read the live
/// account and registry, including the local DSH execution consent, each call.
/// Never deserialize this authority from a phone or a work request.
typedef LocalDshGrant = ({
  String accountId,
  DesktopWorkspaceGrantRecord root,
  bool control,
});

bool _sameRoot(DesktopWorkspaceGrantRecord a, DesktopWorkspaceGrantRecord b) =>
    a.rootId == b.rootId &&
    a.identityDigest == b.identityDigest &&
    a.createdAt == b.createdAt &&
    a.path == b.path;

/// Bind one registered workspace on the managed loopback service.
/// Call revoke on logout, grant changes, removal and desktop shutdown.
final class DesktopOfficeLocalDsh {
  DesktopOfficeLocalDsh({required this.currentGrant});

  final LocalDshGrant? Function() currentGrant;
  _Lease? _active;

  bool get connected => _active?.office?.sessions.canCreate ?? false;

  /// Local-only entry point. The caller must consume the address in memory
  /// and must not include it in IPC diagnostics or in a persisted settings map.
  Future<void> connect({
    required String address,
    required String accountId,
    required DesktopWorkspaceGrantRecord root,
    required bool confirmed,
    String? workspaceId,
    String? managedChoice,
    bool registerIfMissing = false,
  }) async {
    if (!Platform.isWindows ||
        !confirmed ||
        accountId.trim().isEmpty ||
        DesktopWorkspaceGrantRecord.fromJson(root.toJson()) == null) {
      throw _denied;
    }
    final (origin, token) = _Loopback.parse(address);
    final lease = _Lease(currentGrant, accountId, root, managedChoice);
    if (!lease.allowed()) throw _denied;
    final previous = _active;
    _active = lease;
    try {
      await previous?.close();
      await lease
          .start(origin, token, workspaceId, registerIfMissing)
          .timeout(const Duration(seconds: 15));
      if (!lease.allowed() || !lease.office!.sessions.canCreate) throw _denied;
    } on Object catch (error) {
      if (identical(_active, lease)) _active = null;
      await lease.close();
      throw error is LocalDshFailure ? error : _failed;
    }
  }

  /// Compatible with ResolveOfficeDsh. Lookup never starts a connection.
  Future<DesktopOfficeDsh?> resolve(DesktopWorkspaceGrantRecord root) async {
    final lease = _active;
    final office = lease?.office;
    if (lease == null || office == null || !_sameRoot(root, lease.root)) {
      return null;
    }
    try {
      await lease.checkDirectory();
      await office.verify(root);
      await lease.checkDirectory();
      if (office.sessions.canCreate) return office;
    } on Object {
      // Retire the mapping on stale directory, workspace or account.
    }
    if (identical(_active, lease)) await revoke();
    return null;
  }

  Future<void> revoke() async {
    final lease = _active;
    _active = null;
    await lease?.close();
  }
}

final class _Lease {
  _Lease(this.read, this.account, this.root, this.managedChoice);
  final String? managedChoice;

  final LocalDshGrant? Function() read;
  final String account;
  final DesktopWorkspaceGrantRecord root;
  bool closed = false;
  _Loopback? http;
  DshClient? client;
  DshExecutionSessions? sessions;
  DesktopOfficeDsh? office;
  StreamSubscription<DshConnectionState>? states;

  bool allowed() {
    if (closed) return false;
    try {
      final grant = read();
      if (grant != null &&
          grant.accountId == account &&
          grant.control &&
          _sameRoot(root, grant.root)) {
        return true;
      }
    } on Object {
      // A failed authorization lookup must also retire the generation.
    }
    unawaited(close());
    return false;
  }

  Future<void> checkDirectory() async {
    if (!allowed()) throw _denied;
    final actual = await FileSystemWorkspaceBackend().inspectRoot(root.path);
    if (!allowed() ||
        actual.identityDigest != root.identityDigest ||
        !_samePath(actual.canonicalPath, root.path)) {
      throw _denied;
    }
  }

  bool _samePath(String a, String b) =>
      normalizeWorkspaceRootPathForBinding(a) ==
      normalizeWorkspaceRootPathForBinding(b);

  Future<void> start(
    Uri origin,
    String token,
    String? expected,
    bool registerIfMissing,
  ) async {
    await checkDirectory();
    if (!allowed()) throw _denied;
    final transport = http = _Loopback(origin, allowed);
    final cookie = await transport.login(token);
    if (!allowed()) throw _denied;
    final api = client = DshClient(
      DshConnection(
        origin,
        cookie: cookie,
        httpClient: transport,
        requestTimeout: const Duration(seconds: 15),
      ),
    );
    states = api.mux.states.listen((state) {
      if (state == DshConnectionState.reconnecting ||
          state == DshConnectionState.unauthorized ||
          state == DshConnectionState.closed) {
        unawaited(close());
      }
    });
    await api.mux.ready(timeout: const Duration(seconds: 8));
    if (!allowed()) throw _denied;
    final bound = await DshExecutionSessions.bind(
      client: api,
      serviceId: DshExecutionWriteGrant.scope(
        channel: DesktopChannel.current.name,
        origin: 'local-dsh-web',
        accountId: account,
        // A reused TCP port does not identify the same host after reconnect.
        hostId: const Uuid().v4(),
      ),
      authorization: const DshExecutionAuthorization.desktopControl(),
      stillAuthorized: allowed,
      timeout: const Duration(seconds: 6),
    );
    sessions = bound;
    if (!allowed()) {
      bound.revoke();
      throw _denied;
    }
    var all = await bound.workspaces();
    // Only register the exact root already granted to this desktop.
    // Never use registration to repair an ambiguous or previously pinned ID.
    if (registerIfMissing &&
        expected == null &&
        !all.any((w) => _samePath(w.path, root.path))) {
      await checkDirectory();
      if (!bound.canCreate) throw _denied;
      final created = await api.createWorkspace(root.path);
      await checkDirectory();
      if (!_samePath(created.workspace.path, root.path)) {
        throw LocalDshFailure.workspace;
      }
      all = await bound.workspaces();
      if (all.where((w) => _samePath(w.path, root.path)).length != 1) {
        throw LocalDshFailure.workspace;
      }
      expected = created.workspace.workspaceId;
    }
    final ws = all
        .where(
          (w) =>
              _samePath(w.path, root.path) &&
              (expected == null || w.workspaceId == expected),
        )
        .singleOrNull;
    if (ws == null ||
        all.where((w) => w.workspaceId == ws.workspaceId).length != 1) {
      throw LocalDshFailure.workspace;
    }
    await checkDirectory();
    if (!bound.canCreate) throw _denied;
    office = DesktopOfficeDsh(
      sessions: bound,
      host: '本机 DSH',
      managedChoice: managedChoice,
      identity: root.identityDigest,
      workspaceId: ws.workspaceId!,
      path: ws.path,
    );
  }

  Future<void> close() async {
    if (closed) return;
    closed = true;
    final api = client;
    office = null;
    sessions?.revoke();
    client = null;
    sessions = null;
    if (api != null) api.connection.cookie = null;
    http?.close(force: true);
    try {
      await states?.cancel();
      await api?.close().timeout(const Duration(seconds: 2));
    } on Object {
      // The local capability and transport are already invalid.
    }
  }
}
