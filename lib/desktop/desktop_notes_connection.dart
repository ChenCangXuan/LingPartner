import 'executors/codex_execution_port.dart' show CodexSelfCheckResult;
import 'local_rpc_types.dart';

typedef DirectoryPreview = ({String destination, int available, int peak});

abstract interface class DesktopStorageControl {
  String get dataDirectory;
  Future<DirectoryPreview> previewMove(String parent);
  Future<void> confirmMove();
}

/// Window-side capability. No registry, database or business file access.
/// Presentation can only ask for notebook operations. The launcher owns
/// the pipe. No filesystem or raw database handle crosses this boundary.
typedef UpgradePreview = ({
  DirectoryPreview location,
  int count,
  int from,
  int to,
});

final class WorkspaceFolderPreview {
  const WorkspaceFolderPreview({
    required this.approval,
    required this.path,
    required this.name,
    required this.fileCount,
    required this.rejectedCount,
    required this.unreadableCount,
    required this.truncated,
    required this.alreadyAuthorized,
  });

  final String approval;
  final String path;
  final String name;
  final int fileCount;
  final int rejectedCount;
  final int unreadableCount;
  final bool truncated;
  final bool alreadyAuthorized;
}

abstract interface class DesktopNotesConnection {
  bool get ready;
  Future<bool> open({bool create = false});
  Future<DirectoryPreview> preview(String parent);
  Future<UpgradePreview> previewUpgrade(String parent);
  Future<void> confirmUpgrade();
  Future<WorkspaceFolderPreview> previewWorkspace(String path);
  Future<void> confirmWorkspace(String approval);
  Future<void> resumeWorkspace(String rootId);
  Future<void> disableWorkspace(String rootId);
  Future<CodexSelfCheckResult> codexSelfCheck();
  Future<RpcValues> request(String method, RpcValues params);
  Future<void> stop();
  void disconnect();
}
