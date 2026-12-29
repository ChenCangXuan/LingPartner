import '../executors/work_tool_port.dart';
import '../workspaces/workspace_root_registry.dart';

Future<String> readCheckMaterials(
  DesktopWorkspaceGrantRecord root,
  String question,
) async {
  throw const WorkToolFailure('当前版本不提供此项检查。');
}
