/// 版本化多步自动化流程的持久化存储与执行记录。
///
/// 落盘位置：`filesDir/user/automation_flows.json`，与旧事件规则同目录，随
/// `user/` 进备份与可携包。写入沿用「同目录临时文件 → rename 原子替换」。
///
/// 文档里同时保存三份状态：流程草稿（按 flowId 的最新定义）、手机已生效版本
/// （flowId → revision）、执行记录（最近 [kAutomationFlowRunHistoryLimit] 条）与
/// 旧数据导入标记。离线时手机只读写这份本机文件，不需要电脑参与。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'automation_flow.dart';

/// 执行记录保留条数，超出按更新时间丢弃最旧。
const int kAutomationFlowRunHistoryLimit = 80;

/// 流程读写入口。界面、Worker 工具和执行器共用这一份契约。
abstract class AutomationFlowStore {
  List<AutomationFlow> listFlows();

  AutomationFlow? findFlow(String flowId);

  Future<AutomationFlow> saveFlow(AutomationFlow flow);

  Future<bool> deleteFlow(String flowId);

  /// 手机实际登记生效的修订号；从未生效返回 0。
  int activeRevisionOf(String flowId);

  Future<void> markActive(String flowId, int revision);

  List<AutomationFlowRun> listRuns({String? flowId, int limit = 50});

  AutomationFlowRun? findRun(String runKey);

  Future<AutomationFlowRun> saveRun(AutomationFlowRun run);

  bool isLegacyImported(String legacySourceId);

  Future<void> markLegacyImported(String legacySourceId);

  /// 本机主动停用：写 `disabledAt`，之后远端旧修订不得把它复活。
  Future<AutomationFlow?> stopFlowLocally(String flowId, String stoppedAt);

  /// 接收远端编排结果。本地停用晚于远端修改时保留停用，返回本机定义。
  Future<AutomationFlow?> applyRemoteFlow(AutomationFlow incoming);
}

/// 内存版存储，供单测与未就绪回退使用。
class InMemoryAutomationFlowStore implements AutomationFlowStore {
  InMemoryAutomationFlowStore({Iterable<AutomationFlow> flows = const []}) {
    for (final AutomationFlow flow in flows) {
      _flows[flow.flowId] = flow;
    }
  }

  final Map<String, AutomationFlow> _flows = <String, AutomationFlow>{};
  final Map<String, int> _active = <String, int>{};
  final Map<String, AutomationFlowRun> _runs = <String, AutomationFlowRun>{};
  final Map<String, String> _imported = <String, String>{};

  @override
  List<AutomationFlow> listFlows() =>
      List<AutomationFlow>.unmodifiable(_flows.values);

  @override
  AutomationFlow? findFlow(String flowId) => _flows[flowId];

  @override
  Future<AutomationFlow> saveFlow(AutomationFlow flow) async {
    _flows[flow.flowId] = flow;
    return flow;
  }

  @override
  Future<bool> deleteFlow(String flowId) async {
    _active.remove(flowId);
    return _flows.remove(flowId) != null;
  }

  @override
  int activeRevisionOf(String flowId) => _active[flowId] ?? 0;

  @override
  Future<void> markActive(String flowId, int revision) async {
    _active[flowId] = revision;
  }

  @override
  List<AutomationFlowRun> listRuns({String? flowId, int limit = 50}) {
    final List<AutomationFlowRun> rows =
        _runs.values
            .where(
              (AutomationFlowRun run) => flowId == null || run.flowId == flowId,
            )
            .toList()
          ..sort(
            (AutomationFlowRun a, AutomationFlowRun b) =>
                b.startedAt.compareTo(a.startedAt),
          );
    return List<AutomationFlowRun>.unmodifiable(rows.take(limit));
  }

  @override
  AutomationFlowRun? findRun(String runKey) => _runs[runKey];

  @override
  Future<AutomationFlowRun> saveRun(AutomationFlowRun run) async {
    _runs[run.runKey] = run;
    _trimRuns();
    return run;
  }

  void _trimRuns() {
    if (_runs.length <= kAutomationFlowRunHistoryLimit) return;
    final List<AutomationFlowRun> sorted =
        _runs.values.where((r) => r.isTerminal).toList()..sort(
          (AutomationFlowRun a, AutomationFlowRun b) =>
              a.updatedAt.compareTo(b.updatedAt),
        );
    for (final AutomationFlowRun run in sorted.take(
      _runs.length - kAutomationFlowRunHistoryLimit,
    )) {
      _runs.remove(run.runKey);
    }
  }

  @override
  bool isLegacyImported(String legacySourceId) =>
      _imported.containsKey(legacySourceId);

  @override
  Future<void> markLegacyImported(String legacySourceId) async {
    _imported[legacySourceId] = DateTime.now().toIso8601String();
  }

  @override
  Future<AutomationFlow?> stopFlowLocally(
    String flowId,
    String stoppedAt,
  ) async {
    final AutomationFlow? flow = _flows[flowId];
    if (flow == null) return null;
    final AutomationFlow stopped = flow.copyWith(
      enabled: false,
      disabledAt: stoppedAt,
      updatedAt: stoppedAt,
    );
    _flows[flowId] = stopped;
    return stopped;
  }

  @override
  Future<AutomationFlow?> applyRemoteFlow(AutomationFlow incoming) async {
    final AutomationFlow? local = _flows[incoming.flowId];
    if (local != null &&
        local.disabledAt != null &&
        incoming.enabled &&
        !_remoteIsNewerThanStop(local, incoming)) {
      return local;
    }
    _flows[incoming.flowId] = incoming;
    return incoming;
  }
}

/// 原子写盘存储。
class FileAutomationFlowStore implements AutomationFlowStore {
  FileAutomationFlowStore({required String filesDir})
    : filePath = p.join(filesDir, 'user', 'automation_flows.json');

  final String filePath;
  final Map<String, AutomationFlow> _flows = <String, AutomationFlow>{};
  final Map<String, int> _active = <String, int>{};
  final Map<String, AutomationFlowRun> _runs = <String, AutomationFlowRun>{};
  final Map<String, String> _imported = <String, String>{};
  bool _loaded = false;
  bool _corrupt = false;

  /// 上次读取是否遇到坏文件。坏文件不覆盖，由界面提示后人工确认。
  bool get isCorrupt => _corrupt;

  Future<void> load() async {
    _loaded = true;
    _corrupt = false;
    _flows.clear();
    _active.clear();
    _runs.clear();
    _imported.clear();
    try {
      final File file = File(filePath);
      if (!await file.exists()) return;
      final String text = await file.readAsString();
      if (text.trim().isEmpty) return;
      final Object? decoded = jsonDecode(text);
      if (decoded is! Map) {
        _corrupt = true;
        return;
      }
      _hydrate(decoded);
    } catch (_) {
      _corrupt = true;
    }
  }

  void _hydrate(Map<dynamic, dynamic> root) {
    final Object? rawFlows = root['flows'];
    if (rawFlows is List) {
      for (final Object? item in rawFlows) {
        final AutomationFlow? flow = AutomationFlow.fromJson(item);
        if (flow != null) _flows[flow.flowId] = flow;
      }
    }
    final Object? rawActive = root['activeVersions'];
    if (rawActive is Map) {
      for (final MapEntry<dynamic, dynamic> entry in rawActive.entries) {
        final int? revision = entry.value is num
            ? (entry.value as num).toInt()
            : int.tryParse('${entry.value}');
        if (revision != null && revision > 0) {
          _active['${entry.key}'] = revision;
        }
      }
    }
    final Object? rawRuns = root['runs'];
    if (rawRuns is List) {
      for (final Object? item in rawRuns) {
        final AutomationFlowRun? run = AutomationFlowRun.fromJson(item);
        if (run != null) _runs[run.runKey] = run;
      }
    }
    final Object? rawImported = root['importedLegacy'];
    if (rawImported is Map) {
      for (final MapEntry<dynamic, dynamic> entry in rawImported.entries) {
        _imported['${entry.key}'] = '${entry.value}';
      }
    }
  }

  void _ensureLoadedSync() {
    if (_loaded) return;
    _loaded = true;
    try {
      final File file = File(filePath);
      if (!file.existsSync()) return;
      final String text = file.readAsStringSync();
      if (text.trim().isEmpty) return;
      final Object? decoded = jsonDecode(text);
      if (decoded is Map) _hydrate(decoded);
    } catch (_) {
      _corrupt = true;
    }
  }

  @override
  List<AutomationFlow> listFlows() {
    _ensureLoadedSync();
    final List<AutomationFlow> rows = _flows.values.toList()
      ..sort((AutomationFlow a, AutomationFlow b) => a.name.compareTo(b.name));
    return List<AutomationFlow>.unmodifiable(rows);
  }

  @override
  AutomationFlow? findFlow(String flowId) {
    _ensureLoadedSync();
    return _flows[flowId];
  }

  @override
  Future<AutomationFlow> saveFlow(AutomationFlow flow) async {
    _ensureLoadedSync();
    _flows[flow.flowId] = flow;
    await _persistAtomic();
    return flow;
  }

  @override
  Future<bool> deleteFlow(String flowId) async {
    _ensureLoadedSync();
    final bool removed = _flows.remove(flowId) != null;
    _active.remove(flowId);
    if (removed) await _persistAtomic();
    return removed;
  }

  @override
  int activeRevisionOf(String flowId) {
    _ensureLoadedSync();
    return _active[flowId] ?? 0;
  }

  @override
  Future<void> markActive(String flowId, int revision) async {
    _ensureLoadedSync();
    if (revision <= 0) return;
    _active[flowId] = revision;
    await _persistAtomic();
  }

  @override
  List<AutomationFlowRun> listRuns({String? flowId, int limit = 50}) {
    _ensureLoadedSync();
    final List<AutomationFlowRun> rows =
        _runs.values
            .where(
              (AutomationFlowRun run) => flowId == null || run.flowId == flowId,
            )
            .toList()
          ..sort(
            (AutomationFlowRun a, AutomationFlowRun b) =>
                b.startedAt.compareTo(a.startedAt),
          );
    return List<AutomationFlowRun>.unmodifiable(rows.take(limit));
  }

  @override
  AutomationFlowRun? findRun(String runKey) {
    _ensureLoadedSync();
    return _runs[runKey];
  }

  @override
  Future<AutomationFlowRun> saveRun(AutomationFlowRun run) async {
    _ensureLoadedSync();
    _runs[run.runKey] = run;
    if (_runs.length > kAutomationFlowRunHistoryLimit) {
      final List<AutomationFlowRun> sorted =
          _runs.values.where((r) => r.isTerminal).toList()..sort(
            (AutomationFlowRun a, AutomationFlowRun b) =>
                a.updatedAt.compareTo(b.updatedAt),
          );
      for (final AutomationFlowRun old in sorted.take(
        _runs.length - kAutomationFlowRunHistoryLimit,
      )) {
        _runs.remove(old.runKey);
      }
    }
    await _persistAtomic();
    return run;
  }

  @override
  bool isLegacyImported(String legacySourceId) {
    _ensureLoadedSync();
    return _imported.containsKey(legacySourceId);
  }

  @override
  Future<void> markLegacyImported(String legacySourceId) async {
    _ensureLoadedSync();
    _imported[legacySourceId] = DateTime.now().toIso8601String();
    await _persistAtomic();
  }

  @override
  Future<AutomationFlow?> stopFlowLocally(
    String flowId,
    String stoppedAt,
  ) async {
    _ensureLoadedSync();
    final AutomationFlow? flow = _flows[flowId];
    if (flow == null) return null;
    final AutomationFlow stopped = flow.copyWith(
      enabled: false,
      disabledAt: stoppedAt,
      updatedAt: stoppedAt,
    );
    _flows[flowId] = stopped;
    await _persistAtomic();
    return stopped;
  }

  @override
  Future<AutomationFlow?> applyRemoteFlow(AutomationFlow incoming) async {
    _ensureLoadedSync();
    final AutomationFlow? local = _flows[incoming.flowId];
    if (local != null &&
        local.disabledAt != null &&
        incoming.enabled &&
        !_remoteIsNewerThanStop(local, incoming)) {
      return local;
    }
    _flows[incoming.flowId] = incoming;
    await _persistAtomic();
    return incoming;
  }

  // Runs may overlap while a different flow is waiting for confirmation.
  // Serialize replacements so an older snapshot cannot win a rename race.
  Future<void> _pending = Future<void>.value();
  Future<void> _persistAtomic() {
    final next = _pending.then((_) => _writeSnapshot());
    _pending = next.catchError((Object _) {});
    return next;
  }

  Future<void> _writeSnapshot() async {
    final File target = File(filePath);
    final Directory parent = target.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    final File tmp = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    final String body = const JsonEncoder.withIndent('  ')
        .convert(<String, Object?>{
          'schemaVersion': kAutomationFlowSchemaVersion,
          'flows': <Object?>[
            for (final AutomationFlow flow in _flows.values) flow.toJson(),
          ],
          'activeVersions': _active,
          'runs': <Object?>[
            for (final AutomationFlowRun run in _runs.values) run.toJson(),
          ],
          'importedLegacy': _imported,
        });
    await tmp.writeAsString(body, flush: true);
    await tmp.rename(target.path);
  }
}

bool _remoteIsNewerThanStop(AutomationFlow local, AutomationFlow incoming) {
  final DateTime? stop = DateTime.tryParse(local.disabledAt ?? '');
  final DateTime? remote = DateTime.tryParse(incoming.updatedAt);
  if (stop == null) return true;
  return remote != null && remote.isAfter(stop);
}
