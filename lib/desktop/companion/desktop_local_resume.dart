import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;

import '../desktop_window_execution_page.dart';
import '../executors/codex_work_port.dart';
import '../executors/desktop_execution_runtime.dart';
import '../executors/work_tool_port.dart';
import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_root_registry.dart';
import '../local_rpc_types.dart' show DesktopWorkCall;
import '../local_rpc.dart';
import 'desktop_tool_scope.dart' show localCodexSourceId;
import 'desktop_work_association.dart';
import 'desktop_tool_guard.dart';
import 'desktop_resume_sheet.dart';

part 'desktop_local_association.dart';

typedef DesktopLocalOpen = Future<WorkToolPort> Function(
  DesktopResumeOrigin origin,
  DesktopWorkspaceGrantRecord root,
  bool Function() current,
);

typedef _OpenSession = ({
  WorkToolPort port,
  DesktopResumeOrigin origin,
  DesktopWorkspaceGrantRecord root,
  String title,
  String directory,
  String model,
});

/// One live connection per user-confirmed thread. The source used to discover
/// sessions remains read-only, including while another thread is running.
final class DesktopLocalSessions {
  DesktopLocalSessions(
    this.runtime, {
    DesktopLocalOpen? open,
    DesktopWorkCall? request,
  }) : _open =
           open ??
           ((origin, root, current) => DesktopToolGuard.open(
             request,
             provider: 'codex',
             root: root.rootId,
             writable: false,
             launch: () => _resume(origin, root, current),
           ));

  final DesktopExecutionRuntime runtime;
  final DesktopLocalOpen _open;
  final _sessions = <String, _OpenSession>{};
  final _opening = <String>{};
  bool _closed = false;
  int _generation = 0;

  static Future<WorkToolPort> _resume(
    DesktopResumeOrigin origin,
    DesktopWorkspaceGrantRecord root,
    bool Function() current,
  ) => CodexWorkPort.open(
    root: root,
    accountId: origin.account,
    isCurrent: current,
    writable: false,
    resume: origin.id,
    expectedOrigin: (model: origin.model, provider: origin.provider),
  );

  bool _available(String id) =>
      !_closed &&
      (_sessions[id]?.port.connected == true || runtime.canReviewLocal(id));

  String? _fromWork;

  Future<_OpenSession?> _review(
    BuildContext context,
    String id, {
    RpcValues? linked,
    String? workTitle,
  }) async {
    if (_closed || !_opening.add(id)) return null;
    try {
      final prior = _sessions[id];
      if (prior != null && prior.port.connected) {
        if (linked != null) throw const WorkToolFailure('请先返回原会话。');
        return prior;
      }
      final generation = _generation;
      final origin = await runtime.reviewOrigin(id);
      if (origin == null) throw const WorkToolFailure('原会话状态已变，请重新核对。');
      final inspected = await FileSystemWorkspaceBackend().inspectRoot(
        origin.directory,
      );
      if (!path.equals(inspected.canonicalPath, origin.directory)) {
        throw const WorkToolFailure('无法核对原目录。');
      }
      final root = DesktopWorkspaceGrantRecord(
        rootId: workspaceRootIdForIdentity(inspected.identityDigest),
        identityDigest: inspected.identityDigest,
        name: path.basename(inspected.canonicalPath),
        path: inspected.canonicalPath,
        createdAt: DateTime.now().millisecondsSinceEpoch,
      );
      if (linked != null &&
          (linked['sourceId'] != localCodexSourceId(root) ||
              linked['localOrigin'] != _proof(origin, root))) {
        throw const WorkToolFailure('原会话的来源、模型或目录已变，请到执行来源核对。');
      }
      bool valid() => !_closed && generation == _generation && origin.current();
      if (!context.mounted || !valid()) return null;
      final confirmed = await confirmDesktopResume(
        context,
        title: origin.title,
        directory: root.path,
        model: origin.model,
        provider: 'codex',
        modelProvider: origin.provider,
        workTitle: workTitle,
        alreadyLinked: linked != null,
        writable: false,
      );
      if (!confirmed || !context.mounted) return null;
      if (!valid() || !runtime.canReviewLocal(id)) {
        throw const WorkToolFailure('请重新核对原会话。');
      }
      final port = await _open(origin, root, valid);
      if (!valid() ||
          !context.mounted ||
          !port.connected ||
          port.sessionId != id) {
        await port.close();
        throw const WorkToolFailure('未能核对原会话。');
      }
      final session = (
        port: port,
        origin: origin,
        root: root,
        title: origin.title,
        directory: root.name,
        model: origin.model,
      );
      _sessions[id] = session;
      if (prior != null) unawaited(prior.port.close());
      return session;
    } finally {
      _opening.remove(id);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _release();
  }

  Future<void> _release() async {
    _generation++;
    _fromWork = null;
    final sessions = _sessions.values.toList();
    _sessions.clear();
    await Future.wait(sessions.map((s) => s.port.close()));
  }
}

class DesktopExecutionWorkspace extends StatefulWidget {
  const DesktopExecutionWorkspace({
    super.key,
    required this.sessions,
    required this.onBack,
    this.ready,
    this.request,
  });
  final DesktopWorkCall? request;
  final DesktopLocalSessions sessions;
  final VoidCallback onBack;
  final Future<void>? ready;
  @override
  State<DesktopExecutionWorkspace> createState() =>
      _DesktopExecutionWorkspaceState();
}

class _DesktopExecutionWorkspaceState extends State<DesktopExecutionWorkspace> {
  String? _selected;
  bool _choosing = false;
  bool _linkedEntry = false;
  final _associated = <String>{};

  @override
  void initState() {
    super.initState();
    _selected = widget.sessions._fromWork;
    _linkedEntry = _selected != null;
    widget.sessions._fromWork = null;
  }

  Future<void> _associate(_OpenSession session) async {
    final request = widget.request;
    if (request == null || _choosing) return;
    _choosing = true;
    String? message;
    try {
      final title = await _chooseAssociation(context, request, session);
      if (title != null && mounted) {
        setState(() => _associated.add(session.origin.id));
        message = '已关联「$title」';
      }
    } on WorkToolFailure catch (error) {
      message = error.message;
    } on LocalRpcError catch (error) {
      message = error == LocalRpcError.conflict
          ? '交办已变更，或原会话已归属其他交办。请重新核对。'
          : '无法确认关联，请刷新交办查看。';
    } on Object {
      message = '暂时无法确认关联，请刷新交办查看。';
    } finally {
      _choosing = false;
    }
    if (mounted && message != null) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  void dispose() {
    // Returning to the list retains a draft. Leaving the tool workspace
    // releases only its confirmed local connections.
    unawaited(widget.sessions._release());
    super.dispose();
  }

  Future<void> _enter(BuildContext context, String id) async {
    final selected = await widget.sessions._review(context, id);
    if (mounted && context.mounted && selected != null) {
      setState(() => _selected = id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final sessions = widget.sessions;
    final runtime = sessions.runtime;
    final entries = sessions._sessions.entries.toList();
    final index = entries.indexWhere((entry) => entry.key == _selected);
    return IndexedStack(
      index: index + 1,
      sizing: StackFit.expand,
      children: [
        DesktopExecutionPage(
          runtime: runtime,
          codexThreadFactsOf: runtime.codexThreadFacts,
          readLocalCodexConversation: runtime.readLocalCodexConversation,
          localResume: (available: sessions._available, review: _enter),
          ready: widget.ready,
          officeRequest: widget.request == null
              ? null
              : (params) => widget.request!('office.request', params),
          onBack: widget.onBack,
        ),
        for (final entry in entries)
          DesktopResumedConversation(
            key: ObjectKey(entry.value.port),
            title: entry.value.title,
            port: entry.value.port,
            directoryLabel: entry.value.directory,
            model: entry.value.model,
            writable: false,
            backLabel: _linkedEntry ? '返回交办' : '返回会话列表',
            onAssociate:
                widget.request == null ||
                    _linkedEntry ||
                    _associated.contains(entry.key)
                ? null
                : () => _associate(entry.value),
            onBack: _linkedEntry
                ? widget.onBack
                : () => setState(() => _selected = null),
          ),
      ],
    );
  }
}
