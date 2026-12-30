import 'package:uuid/uuid.dart';

import '../executors/dsh_execution_port.dart';
import '../executors/dsh_work_port.dart';
import '../executors/work_tool_port.dart';
import '../workspaces/workspace_root_registry.dart';
import 'desktop_tool_scope.dart';

/// Only trusted host code supplies this mapping, never an office request.
/// Sessions must be bound to the current account, host and live grant.
typedef ResolveOfficeDsh = Future<DesktopOfficeDsh?> Function(
  DesktopWorkspaceGrantRecord root,
);

final class DesktopOfficeDsh {
  const DesktopOfficeDsh({
    required this.sessions,
    required this.host,
    required this.identity,
    required this.workspaceId,
    required this.path,
    this.remoteGrant,
    this.managedChoice,
  });
  final DshExecutionSessions sessions;
  final String host, identity, workspaceId, path;
  // Local connections use a fresh service id. Remote host ids can survive
  // a change in membership or trusted identity, so pin the verified grant.
  final String? remoteGrant;
  final String? managedChoice;

  String get option =>
      managedChoice ??
      desktopToolScope([
        sessions.serviceId,
        identity,
        workspaceId,
        path,
        if (remoteGrant != null) remoteGrant,
      ]);

  Future<DshWorkspaceChoice> verify(DesktopWorkspaceGrantRecord root) async {
    const missing = WorkToolFailure('请核对 DSH 主机、工作区对应关系和控制授权。');
    if (host.trim().isEmpty ||
        identity != root.identityDigest ||
        workspaceId.trim().isEmpty ||
        path.trim().isEmpty ||
        !RegExp(r'^dsh-[0-9a-f]{64}$').hasMatch(sessions.serviceId) ||
        !sessions.isLive ||
        !sessions.canCreate) {
      throw missing;
    }
    try {
      final choices = await sessions.workspaces();
      final ws = choices
          .where((w) => w.workspaceId == workspaceId)
          .singleOrNull;
      if (ws == null ||
          ws.path != path ||
          !sessions.isLive ||
          !sessions.canCreate) {
        throw missing;
      }
      return ws;
    } on Object {
      throw missing;
    }
  }

  Future<WorkToolPort> open(
    DesktopWorkspaceGrantRecord root,
    String expected,
    bool Function() current,
    String? resume,
  ) async {
    final workspace = await verify(root);
    if (!current() || expected != option) {
      throw const WorkToolFailure('DSH 工作区或授权已变更。');
    }
    return DshWorkPort.open(
      sessions: sessions,
      workspace: workspace,
      operationId: const Uuid().v4(),
      resume: resume,
    );
  }
}
