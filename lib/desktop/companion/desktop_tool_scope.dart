import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../storage_root.dart' show DesktopChannel;
import '../workspaces/workspace_root_registry.dart';

String desktopToolScope(List<Object?> source) => sha256
    .convert(utf8.encode(jsonEncode([DesktopChannel.current.name, ...source])))
    .toString();

String localCodexSourceId(DesktopWorkspaceGrantRecord root) =>
    desktopToolScope(['codex', root.identityDigest, null]);
