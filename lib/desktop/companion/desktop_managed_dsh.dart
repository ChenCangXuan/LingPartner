import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

import '../desktop_account.dart';
import '../executors/work_tool_port.dart';
import '../local_rpc_types.dart';
import '../workspaces/workspace_root_registry.dart';
import 'desktop_dsh_launcher.dart';
import 'desktop_office_dsh.dart';
import 'desktop_office_local_dsh.dart';
import 'desktop_tool_scope.dart';

/// One managed service per desktop background. The OS credential store only
/// remembers the installation fingerprint and grant id. The process URL and
/// cookie never leave the parent/child boundary.
final class DesktopManagedDsh {
  DesktopManagedDsh({
    required this.launcher,
    required this.vault,
    required this.owner,
    required this.canRun,
    required this.authorize,
    required this.remoteReserved,
    this.retryDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 4),
      Duration(seconds: 15),
    ],
  }) : _scope = owner();

  final DesktopDshLauncher launcher;
  final DesktopAccount vault;
  final String Function() owner;
  final bool Function() canRun;
  final bool Function(DesktopWorkspaceGrantRecord) authorize;
  final bool Function(String) remoteReserved;
  final List<Duration> retryDelays;
  final String _scope;
  String get _key => 'office.managed.v1.$_scope';

  final _links = <String, DesktopOfficeLocalDsh>{};
  final _opening = <String, Future<DesktopOfficeDsh>>{};
  DesktopDshInstance? _process;
  String? _revision, _grant;
  bool _closed = false, _readError = false, _starting = false;
  int _generation = 0, _failures = 0;
  Timer? _restart, _stable;
  Future<void>? _boot;
  Completer<void>? _cancelStart;
  Future<void>? _discovery;
  String? _detected;
  DateTime? _lastScan;
  Future<void> _writes = Future.value();

  bool get enabled => _grant != null;
  Set<String> get linkedRoots => _links.keys.toSet();
  bool get _current => !_closed && _scope == owner();
  bool get _alive =>
      _current && enabled && canRun() && _process?.running == true;
  bool _same(int generation) => _current && _generation == generation;

  Future<void> _scan({bool force = false}) async {
    if (_discovery != null) {
      await _discovery;
      if (!force) return;
    }
    if (!force &&
        _lastScan != null &&
        DateTime.now().difference(_lastScan!) < const Duration(seconds: 4)) {
      return;
    }
    final work = () async {
      try {
        final value = await launcher.discover();
        _detected = value != null && RegExp(r'^[a-f0-9]{64}$').hasMatch(value)
            ? value
            : null;
      } on Object {
        _detected = null;
      }
      _lastScan = DateTime.now();
    }();
    _discovery = work;
    try {
      await work;
    } finally {
      _discovery = null;
    }
  }

  Future<void> restore() => _boot ??= _restore();

  Future<void> _restore() async {
    try {
      final raw = await vault.read(_key);
      if (raw == null || !_current) return;
      final record = jsonDecode(raw) as Map;
      final revision = record['program'] as String;
      final id = record['grant'] as String;
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(revision) || id.isEmpty) {
        throw const FormatException();
      }
      _grant = id;
      _revision = revision;
      _ensureRunning();
    } on Object {
      _readError = true;
    }
  }

  void _ensureRunning() {
    if (!_current ||
        !enabled ||
        _starting ||
        _process?.running == true ||
        _restart != null ||
        !canRun() ||
        _failures > retryDelays.length) {
      return;
    }
    _starting = true;
    final generation = _generation;
    final work = _launch(generation);
    _pending.add(work);
    unawaited(work.whenComplete(() => _pending.remove(work)));
  }

  final _pending = <Future<void>>{};

  Future<void> _launch(int generation) async {
    Directory? directory;
    try {
      await _scan(force: true);
      if (!_same(generation) || !canRun()) return;
      if (_detected == null) {
        _retry(generation);
        return;
      }
      if (_detected != _revision) {
        _failures = retryDelays.length + 1;
        return;
      }
      // An empty private working directory avoids project .env and commands.
      directory = await Directory.systemTemp.createTemp('ling-dsh-');
      if (!_same(generation) || !canRun()) return;
      final cancel = _cancelStart = Completer<void>();
      final instance = await launcher.start(
        cancelled: cancel.future,
        revision: _revision!,
        directory: directory.path,
      );
      if (!_same(generation) || !canRun() || !instance.running) {
        await instance.stop();
        if (_same(generation) && canRun()) _retry(generation);
        return;
      }
      _process = instance;
      final owned = directory;
      directory = null;
      _stable?.cancel();
      _stable = Timer(const Duration(minutes: 1), () {
        if (_same(generation) && identical(_process, instance)) _failures = 0;
      });
      unawaited(
        instance.exited.then<void>(
          (_) => _lost(instance, owned, generation),
          onError: (Object _) => _lost(instance, owned, generation),
        ),
      );
    } on Object {
      if (_same(generation)) _retry(generation);
    } finally {
      if (_generation == generation) _starting = false;
      if (directory != null) await _removeEmpty(directory);
    }
  }

  static Future<void> _removeEmpty(Directory directory) async {
    try {
      await directory.delete();
    } on FileSystemException {
      // Leave any output the CLI chose to place here untouched.
    }
  }

  Future<void> _lost(
    DesktopDshInstance instance,
    Directory directory,
    int generation,
  ) async {
    if (identical(_process, instance)) {
      _process = null;
      _stable?.cancel();
      _retry(generation);
      await _releaseAll();
    }
    await _removeEmpty(directory);
  }

  void _retry(int generation) {
    if (!_same(generation) || !enabled || !canRun()) return;
    final attempt = _failures++;
    if (attempt >= retryDelays.length) return;
    _restart = Timer(retryDelays[attempt], () {
      _restart = null;
      if (_same(generation)) _ensureRunning();
    });
  }

  Future<void> _releaseAll() async {
    final old = _links.values.toList();
    _links.clear();
    _opening.clear();
    await Future.wait(old.map((link) => link.revoke()));
  }

  Future<void> release(String id) async {
    await _links.remove(id)?.revoke();
  }

  Future<void> _stop() async {
    _generation++;
    _cancelStart?.complete();
    _cancelStart = null;
    _starting = false;
    _restart?.cancel();
    _restart = null;
    _stable?.cancel();
    final instance = _process;
    _process = null;
    await _releaseAll();
    if (instance != null) await instance.stop();
    await Future.wait(_pending.toList());
  }

  Future<void> reconcile({bool disabled = false}) async {
    await restore();
    if (!_current) return;
    if (disabled) {
      if (_process != null || _starting || _restart != null) await _stop();
      return;
    }
    _ensureRunning();
  }

  Future<RpcValues> control(String request, {String? expected}) {
    final task = _writes.then((_) => _control(request, expected));
    _writes = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  Future<RpcValues> _control(String request, String? expected) async {
    await restore();
    if (!_current) throw LocalRpcError.denied;
    if (request == 'disable') {
      await vault.delete(_key);
      _grant = null;
      _revision = null;
      _readError = false;
      await _stop();
      return {'ok': true};
    }
    await _scan(force: true);
    if (!_current) throw LocalRpcError.denied;
    if (request == 'enable') {
      if (expected == null || expected != _detected) {
        throw const WorkToolFailure('本机 DSH 已变化，请重新检测。');
      }
      if (enabled && _revision == expected && _process?.running == true) {
        return {'ok': true};
      }
      final id = const Uuid().v4();
      await vault.write(_key, jsonEncode({'grant': id, 'program': expected}));
      if (!_current) throw LocalRpcError.denied;
      _grant = id;
      _revision = expected;
      _readError = false;
    } else if (request != 'retry' || !enabled || _revision != _detected) {
      throw const WorkToolFailure('请重新检测并启用本机 DSH。');
    }
    if (request == 'retry' && _process?.running == true) return {'ok': true};
    await _stop();
    _failures = 0;
    _ensureRunning();
    return {'ok': true};
  }

  String get state {
    if (_readError) return 'failed';
    if (_starting || _restart != null) return 'starting';
    if (_detected == null) return 'missing';
    if (!enabled) return 'off';
    if (_revision != _detected) return 'changed';
    if (!canRun()) return 'paused';
    if (_alive) return 'ready';
    return 'failed';
  }

  Future<RpcValues> status({bool refresh = false}) async {
    await restore();
    final last = _detected;
    await _scan(force: refresh);
    if (last != _detected && _detected == _revision) _failures = 0;
    if (!_current) throw LocalRpcError.denied;
    // Discovery gates new work only. Existing jobs retain the verified
    // instance until explicit shutdown or loss of their actual grant.
    if (enabled && _revision == _detected) _ensureRunning();
    final current = state;
    return {
      'localInstalled': _detected != null,
      'localEnabled': enabled,
      'localState': current,
      'localRevision': ?_detected,
      if (current != 'ready')
        'localReason': switch (current) {
          'off' => '已检测到本机 DSH，启用后自动连接。',
          'starting' => '正在启动本机 DSH…',
          'paused' => '电脑已暂停接收工作或工具已停用。',
          'missing' => '未检测到 DSH，安装后请重新检测。',
          'changed' => '本机 DSH 安装已变化，请重新启用。',
          _ => '本机 DSH 未能启动，请重试。',
        },
    };
  }

  String choice(DesktopWorkspaceGrantRecord root) {
    if (!_alive ||
        _revision != _detected ||
        remoteReserved(root.rootId) ||
        !authorize(root)) {
      throw const WorkToolFailure('本机 DSH 暂不可用，请检查工具状态。');
    }
    return _binding(root);
  }

  String _binding(DesktopWorkspaceGrantRecord root) {
    return desktopToolScope([
      'managed',
      _scope,
      _revision,
      _grant,
      root.rootId,
      root.identityDigest,
      root.path,
      root.createdAt,
    ]);
  }

  Future<DesktopOfficeDsh> resolve(
    DesktopWorkspaceGrantRecord root,
    String expected,
  ) async {
    if (choice(root) != expected) throw LocalRpcError.conflict;
    final previous = _opening[expected];
    if (previous != null) return previous;
    final job = _connect(root, expected);
    _opening[expected] = job;
    try {
      return await job;
    } finally {
      if (identical(_opening[expected], job)) _opening.remove(expected);
    }
  }

  Future<DesktopOfficeDsh> _connect(
    DesktopWorkspaceGrantRecord root,
    String expected,
  ) async {
    final id = root.rootId;
    final prior = _links[id];
    if (prior != null) {
      final resolved = await prior.resolve(root);
      if (resolved != null &&
          resolved.option == expected &&
          choice(root) == expected) {
        return resolved;
      }
      if (identical(_links[id], prior)) await release(id);
    }
    if (choice(root) != expected) throw LocalRpcError.conflict;
    final instance = _process!;
    late final DesktopOfficeLocalDsh link;
    link = DesktopOfficeLocalDsh(
      currentGrant: () {
        if (!_current ||
            !enabled ||
            !identical(_process, instance) ||
            !instance.running ||
            _links[id] != link ||
            remoteReserved(id) ||
            !authorize(root) ||
            _binding(root) != expected) {
          return null;
        }
        return (accountId: _scope, root: root, control: true);
      },
    );
    _links[id] = link;
    try {
      await link.connect(
        address: instance.address,
        accountId: _scope,
        root: root,
        confirmed: true,
        registerIfMissing: true,
        managedChoice: expected,
      );
      final result = await link.resolve(root);
      if (result == null || choice(root) != expected) {
        throw LocalRpcError.denied;
      }
      return result;
    } on Object {
      if (identical(_links[id], link)) _links.remove(id);
      await link.revoke();
      rethrow;
    }
  }

  Future<void> close() async {
    _closed = true;
    await _writes;
    await _stop();
  }
}
