/// 远控电脑工作台领域模型、白名单常量与可注入网关抽象（V1.6-W4 / V1.6-W5）。
///
/// 所有远控 RPC 严格遵守 `packages/dsh_remote/lib/src/carrier/tunnel_carrier.dart::harnessRemoteAllowlist`
/// 白名单约束：不调用 `session/delete`、`goals/get`、`fileUploads/upload`、`job/kill`、
/// `schedule/run`、`pluginManager/installBundle`、`pluginManager/removeBundle`。
library;

export 'gateway/dsh_remote_workbench_gateway.dart';
export 'gateway/remote_workbench_gateway.dart';
export 'models/remote_diff_models.dart';
export 'models/remote_file_preview_request.dart';
export 'models/remote_mission_user_action.dart';
export 'models/remote_reply_versions.dart';
export 'models/remote_session_models.dart';
export 'models/remote_session_summary.dart';
export 'models/remote_turn_artifacts.dart';
