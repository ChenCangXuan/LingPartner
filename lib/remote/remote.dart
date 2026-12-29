/// `lib/remote/` 的对外汇总（契约 01 §1.2.1、07 §7.1）。
///
/// 存在的两个理由：
/// 1. 调用方（`lib/main.dart`）只需 import 这一个文件，不必记住内部拆分；
/// 2. `scripts/check_orphans.py` 要求每个文件都被 lib 内某处引用，
///    汇总导出让新增的远程文件天然不是孤岛。
library;

export 'background_warmer.dart';
export 'host_ask_bridge.dart';
export 'host_link.dart';
export 'host_ref.dart';
export 'host_session_directory.dart';
export 'model_catalog_port.dart';
export 'partner_capabilities.dart';
export 'partner_sync_client.dart';
export 'remote_connection_tuner.dart';
export 'remote_diagnostics.dart';
export 'remote_history_window.dart';
export 'remote_host_settings.dart';
export 'remote_host_settings_prefs.dart';
export 'remote_network_kicks.dart';
export 'remote_probe.dart';
export 'remote_secret_store.dart';
export 'remote_session_cache.dart';
export 'remote_session_port.dart';
export 'session_tool_port.dart';
