import 'package:uuid/uuid.dart';

import '../local_rpc.dart';
import '../storage_root.dart';
import 'desktop_workspace_service.dart';

/// Handles workspace authorization only on the trusted window control pipe.
final class WorkspaceControlHandler {
  WorkspaceControlHandler(this._workspaces);

  static const Set<String> actions = <String>{
    'workspacePreview',
    'workspaceConfirm',
    'workspaceResume',
    'workspaceDisable',
  };
  static const Uuid _uuid = Uuid();
  static final RegExp _rootId = RegExp(r'^w_[0-9a-f]{24}$');

  final DesktopWorkspaces _workspaces;
  String? _approval;
  DesktopWorkspaceFolderPreview? _preview;

  Future<RpcValues?> handle(RpcValues request) async {
    final Object? action = request['action'];
    if (action is! String || !actions.contains(action)) return null;
    if (action == 'workspaceConfirm') {
      final Object? approval = request['approval'];
      final DesktopWorkspaceFolderPreview? preview = _preview;
      final bool valid =
          request.length == 2 &&
          approval is String &&
          _approval != null &&
          approval == _approval &&
          preview != null;
      if (!valid) return <String, Object?>{'error': 'workspace-preview-stale'};
      try {
        await _workspaces.confirmFolder(preview);
        if (_approval == approval) {
          _approval = null;
          _preview = null;
        }
        return <String, Object?>{'state': 'updated'};
      } on StorageFailure catch (error) {
        return <String, Object?>{'error': error.code};
      } on Object {
        return <String, Object?>{'error': 'workspace-failed'};
      }
    }
    _approval = null;
    _preview = null;
    if (action == 'workspacePreview') {
      final Object? path = request['path'];
      if (request.length != 2 ||
          path is! String ||
          path.trim().isEmpty ||
          path.length > 4096) {
        return <String, Object?>{'error': 'workspace-invalid-path'};
      }
      try {
        final DesktopWorkspaceFolderPreview preview = await _workspaces
            .prepareFolder(path);
        final String approval = _uuid.v4();
        _approval = approval;
        _preview = preview;
        return <String, Object?>{
          'approval': approval,
          'path': preview.path,
          'name': preview.name,
          'fileCount': preview.fileCount,
          'rejectedCount': preview.rejectedCount,
          'unreadableCount': preview.unreadableCount,
          'truncated': preview.truncated,
          'alreadyAuthorized': preview.alreadyAuthorized,
        };
      } on StorageFailure catch (error) {
        return <String, Object?>{'error': error.code};
      } on Object {
        return <String, Object?>{'error': 'workspace-failed'};
      }
    }
    if (action == 'workspaceResume' || action == 'workspaceDisable') {
      final Object? rootId = request['rootId'];
      if (request.length != 2 ||
          rootId is! String ||
          !_rootId.hasMatch(rootId)) {
        return <String, Object?>{'error': 'workspace-invalid-root'};
      }
      try {
        if (action == 'workspaceResume') {
          await _workspaces.resumeFolder(rootId);
        } else {
          await _workspaces.disableFolder(rootId);
        }
        return <String, Object?>{'state': 'updated'};
      } on StorageFailure catch (error) {
        return <String, Object?>{'error': error.code};
      } on Object {
        return <String, Object?>{'error': 'workspace-failed'};
      }
    }
    return <String, Object?>{'error': 'unexpected-request'};
  }
}
