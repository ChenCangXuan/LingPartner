/// 远程连通性自检（契约 01 §1.7.1 的验收面、07 §7.8.3 的日志字段）。
///
/// 这不是产品功能，是**取证面**：M0 的「能连上宿主并列出会话」与
/// M1 的三个常数（首屏窗口、翻页窗口、健康探测）都要有一条能被外部命令
/// 复现的证据，而不是只靠界面看一眼。因此它由 DevTest HTTP 暴露
/// （只绑 loopback，见 `lib/devtest/devtest_server.dart`），
/// 主机参数**全部从配置读**，这里不出现任何地址或 host id 字面量。
///
/// 安全边界：只报数量、路径名、枚举与耗时，不报 token、不报消息正文
/// （契约 07 §7.8.2）。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show SessionSummary;
import 'package:dsh_remote/dsh_remote.dart' show RemoteHost;

import 'host_link.dart';
import 'remote_history_window.dart';
import 'remote_session_port.dart';

/// 跑一次完整自检：读配置 → 建连 → 列会话 → 报常数。
///
/// 任何一步失败都**如实返回失败**，不吞成空列表——「连不上」与
/// 「连上了但没有会话」是两件事，混在一起会让排查方向完全错。
Future<Map<String, Object?>> probeRemote({
  required RemoteSessionPort port,
  int sampleSessions = 5,
}) async {
  final Map<String, Object?> report = <String, Object?>{
    'serverUrl': port.settings.serverUrl.toString(),
    'configuredHostId': port.settings.hostId,
    'healthTimeoutMs': port.tuner.healthTimeout.inMilliseconds,
    'healthIntervalMs': port.tuner.healthInterval.inMilliseconds,
    'firstScreenMessages': RemoteHistoryWindow.firstScreenMessages,
    'firstScreenMinTurns': RemoteHistoryWindow.firstScreenTurns.minTurns,
    'pageMessages': RemoteHistoryWindow.pageMessages,
  };

  try {
    final List<RemoteHost> hosts = await port.listHosts();
    report['hostCount'] = hosts.length;
    report['onlineHostCount'] = hosts.where((RemoteHost h) => h.online).length;
    report['hosts'] = hosts
        .map(
          (RemoteHost h) => <String, Object?>{
            'id': h.id,
            'name': h.name,
            'online': h.online,
            'trust': h.trust.name,
            'harnessVersion': h.harnessVersion,
            'pluginVersion': h.pluginVersion,
            // 只报指纹（人类可核对），不报身份公钥原文。
            'fingerprint': h.fingerprint,
          },
        )
        .toList(growable: false);

    final DateTime started = DateTime.now();
    await port.connectConfiguredHost();
    report['connectMs'] = DateTime.now().difference(started).inMilliseconds;
    report['state'] = port.state.name;
    report['connected'] = port.isHostConnected;

    final List<SessionSummary> sessions = await port.listSessions();
    report['sessionCount'] = sessions.length;
    report['sessions'] = sessions
        .take(sampleSessions)
        .map(
          (SessionSummary s) => <String, Object?>{
            'sessionId': s.sessionId,
            'updatedAt': s.updatedAt.toIso8601String(),
            'running': s.running,
          },
        )
        .toList(growable: false);
    report['ok'] = true;
    report['result'] = 'ok';
    return report;
  } on HostLinkError catch (error) {
    report['ok'] = false;
    report['result'] = 'error';
    report['errorKind'] = error.kind.name;
    report['errorCode'] = error.code;
    report['retryable'] = error.retryable;
    return report;
  } on Object catch (error) {
    report['ok'] = false;
    report['result'] = 'error';
    report['errorKind'] = HostLinkErrorKind.other.name;
    report['errorType'] = error.runtimeType.toString();
    return report;
  }
}
