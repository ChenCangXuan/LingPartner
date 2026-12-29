/// 宿主配套包（`dsh-partner-host-kit`）的非控制态设置同步与段名解析。
///
/// 职责边界：
/// - 定位宿主 `dsh-partner-host-kit` 设置段（先精确名、再前缀匹配）；
/// - 将用户配置的「长时间没进展提醒档位」（`progressNudgeMinutes`）下发给宿主，
///   并在重连窗口补发待同步的档位变更。
library;

import 'package:dsh_client/dsh_client.dart';

import '../core/logging/app_logger.dart';
import '../data/partner_progress_cadence_store.dart';

/// 宿主伙伴插件的设置命名空间（`assets/host_kit/manifest.json` 的
/// `settingsNamespace`，与包名同字）。
const String kHostKitNamespace = 'dsh-partner-host-kit';

/// 把轻推档位（分钟）下发给宿主设置段的 `progressNudgeMinutes`。
///
/// 值就是用户在设置页选的分钟数（0 表示关闭）。写回用命中那一段的 `ns`
/// 并带 `expectedRevision` 防覆盖宿主并发写入。
///
/// 段拿不到 / revision 冲突 / RPC 抛错一律返回 false 并记一行日志，**不向上抛**：
/// 档位已经写进手机盘，下发失败是「电脑端还按旧档位」，由调用方标脏等重连补发。
Future<bool> pushProgressNudgeMinutes(
  DshClient client, {
  required int minutes,
}) async {
  try {
    final SettingsSection? section = await _resolveHostKitSection(client);
    if (section == null) {
      AppLogger.instance.w(
        'host_kit_sync: 宿主无 $kHostKitNamespace 设置段，轻推档位不下发 minutes=$minutes',
      );
      return false;
    }
    await client.setSetting(
      section.ns,
      <String>['progressNudgeMinutes'],
      minutes,
      expectedRevision: section.revision,
    );
    return true;
  } on Object catch (error) {
    AppLogger.instance.w(
      'host_kit_sync: 轻推档位下发失败 minutes=$minutes '
      '${AppLogger.summarizeError(error)}',
    );
    return false;
  }
}

/// 本机保存和电脑是否应用是两件可分别判断的事。
enum ProgressNudgeSaveResult {
  notSaved,
  waitingToSync,
  savedWithoutRetry,
  synced,
  syncedStillPending,
  superseded,
}

// 落盘与 RPC 各自串行。发 RPC 时不占本机锁，允许用户选下一个档位；
// 比较和清理在同一把本机锁里，旧回执不能抹掉刚落盘的新档。
class _NudgeQueue {
  Future<void>? _tail;

  Future<T> run<T>(Future<T> Function() task) {
    final Future<void> previous = _tail ?? Future<void>.value();
    final Future<T> result = previous.then((_) => task());
    final Future<void> finished = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _tail = finished;
    finished.then((_) {
      if (identical(_tail, finished)) _tail = null;
    });
    return result;
  }
}

final _NudgeQueue _nudgePreferences = _NudgeQueue();
final _NudgeQueue _nudgeTransports = _NudgeQueue();
int _nudgeRevision = 0;
typedef _NudgeState = ({int? saved, int? pending, int revision});

Future<_NudgeState> _readNudge(PartnerProgressCadenceStore cadence) async => (
  saved: await cadence.readProgressNudgeMinutes(),
  pending: await cadence.readPendingProgressNudgeMinutes(),
  revision: _nudgeRevision,
);

/// 重进等待已受理的本机写入确认，不等网络回执，也不呈现先被写改的缓存。
Future<({int? saved, int? pending})> readCommittedProgressNudge(
  PartnerProgressCadenceStore cadence,
) async {
  final _NudgeState state = await _nudgePreferences.run(
    () => _readNudge(cadence),
  );
  return (saved: state.saved, pending: state.pending);
}

/// 先存本机和待同步标记，再按当前活动连接下发。不取页面的生存期作为前提。
Future<ProgressNudgeSaveResult> saveProgressNudgeMinutes(
  int minutes, {
  required DshClient? Function() currentClient,
  PartnerProgressCadenceStore? store,
  void Function(bool hasRetryMarker)? onStored,
}) async {
  final PartnerProgressCadenceStore cadence =
      store ?? PartnerProgressCadenceStore();
  bool saved = false;
  bool pending = false;
  int revision = 0;
  try {
    await _nudgePreferences.run(() async {
      saved = await cadence.writeProgressNudgeMinutes(minutes);
      if (saved) {
        revision = ++_nudgeRevision;
        pending = await cadence.markProgressNudgePending(minutes);
      }
    });
  } on Object {
    if (saved) onStored?.call(false);
    return saved
        ? ProgressNudgeSaveResult.savedWithoutRetry
        : ProgressNudgeSaveResult.notSaved;
  }
  if (!saved) return ProgressNudgeSaveResult.notSaved;
  onStored?.call(pending);
  try {
    return await _nudgeTransports.run(() async {
      final _NudgeState before = await _nudgePreferences.run(
        () => _readNudge(cadence),
      );
      if (before.revision != revision || before.saved != minutes) {
        return ProgressNudgeSaveResult.superseded;
      }
      final DshClient? client = currentClient();
      if (client == null) return _unsent(before);
      return _pushNudgeState(client, cadence, before);
    });
  } on Object {
    return ProgressNudgeSaveResult.savedWithoutRetry;
  }
}

ProgressNudgeSaveResult _unsent(_NudgeState state) => state.pending == null
    ? ProgressNudgeSaveResult.savedWithoutRetry
    : ProgressNudgeSaveResult.waitingToSync;

Future<ProgressNudgeSaveResult> _pushNudgeState(
  DshClient client,
  PartnerProgressCadenceStore cadence,
  _NudgeState before,
) async {
  // 旧版本可能留下和当前已保存值不同的标记，不能重连时把电脑改回旧值。
  // ?? 而不是把 0 当空，0 是明确关闭。
  final int? newest = before.saved ?? before.pending;
  if (newest == null) return ProgressNudgeSaveResult.synced;
  final bool ok = await pushProgressNudgeMinutes(client, minutes: newest);
  return _nudgePreferences.run(() async {
    final _NudgeState after = await _readNudge(cadence);
    if (after != before) return ProgressNudgeSaveResult.superseded;
    if (!ok) return _unsent(before);
    if (before.pending == null || await cadence.clearProgressNudgePending()) {
      return ProgressNudgeSaveResult.synced;
    }
    return ProgressNudgeSaveResult.syncedStillPending;
  });
}

/// 现有重连钩子仍调用此入口；一个旧回执永远不替后来设置作确认。
Future<bool> flushPendingProgressNudgeMinutes(DshClient client) async {
  try {
    final PartnerProgressCadenceStore cadence = PartnerProgressCadenceStore();
    return await _nudgeTransports.run(() async {
      final _NudgeState before = await _nudgePreferences.run(
        () => _readNudge(cadence),
      );
      if (before.pending == null) return true;
      final ProgressNudgeSaveResult result = await _pushNudgeState(
        client,
        cadence,
        before,
      );
      return result == ProgressNudgeSaveResult.synced;
    });
  } on Object catch (error) {
    AppLogger.instance.w(
      'host_kit_sync: 待补发轻推档位处理失败 '
      '${AppLogger.summarizeError(error)}',
    );
    return false;
  }
}

/// 找宿主的伙伴插件设置段：先精确名，再前缀匹配。
Future<SettingsSection?> _resolveHostKitSection(DshClient client) =>
    resolveHostKitSectionFrom(
      readSection: client.settingsSection,
      describeSettings: client.describeSettings,
    );

/// 同 [_resolveHostKitSection]，但读口由调用方注入。
Future<SettingsSection?> resolveHostKitSectionFrom({
  required Future<SettingsSection?> Function(String namespace) readSection,
  required Future<SettingsDescription> Function() describeSettings,
}) async {
  final SettingsSection? direct = await readSection(kHostKitNamespace);
  if (direct != null) return direct;

  final SettingsDescription description = await describeSettings();
  for (final SettingsNamespaceView view in description.namespaces.values) {
    if (view.ns.startsWith(kHostKitNamespace)) return view.section;
  }
  return null;
}
