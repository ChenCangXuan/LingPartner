library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:dsh_client/dsh_client.dart'
    show DshClient, DshConnectionState, SessionSummary;
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../remote/host_link.dart' show HostLinkState;
import '../../remote/remote_session_port.dart' show RemoteSessionPort;
import '../../features/remote_workbench/workbench/execution_view.dart'
    show ExecutionViewTimeline, ThreadTimelineSnapshot;
import 'codex_execution_view_mapper.dart';
import 'codex_app_server_client.dart';
import 'codex_app_server_process.dart';
import 'codex_execution_port.dart';
import 'codex_protocol.dart' show CodexObject;

import 'package:uuid/uuid.dart';

import 'codex_execution_view_adapter.dart';
import 'codex_execution_service.dart';
import 'desktop_codex_thread_contract.dart';
import 'desktop_local_conversation_contract.dart';
import 'dsh_execution_models.dart';
import 'dsh_execution_port.dart';
import 'dsh_execution_view_adapter.dart';
import 'dsh_execution_write_grant.dart';
import 'execution_view_contract.dart';

part 'desktop_execution_controls.dart';
part 'desktop_execution_codex_threads.dart';
part 'desktop_resume_origin.dart';

enum DesktopExecutionProviderStatus { connected, unavailable, unknown, blocked }

final class DesktopExecutionProvider {
  const DesktopExecutionProvider({
    required this.provider,
    required this.status,
    required this.reason,
    this.threads = const <DesktopExecutionThread>[],
    this.canControl = false,
  });

  final ExecutionProvider provider;
  final DesktopExecutionProviderStatus status;
  final String reason;
  final List<DesktopExecutionThread> threads;

  /// 当前来源是否具备用户已授予的写入能力（排队发送、停止整个会话或
  /// 发起 Codex 回合）。它不等于服务端一定会接受，只表示界面可以尝试。
  final bool canControl;

  bool get canRead =>
      status == DesktopExecutionProviderStatus.connected && threads.isNotEmpty;

  Map<String, Object?> toWire() => <String, Object?>{
    'provider': provider.name,
    'status': status.name,
    'reason': reason,
    'canRead': canRead,
    'canControl': canControl,
    'threads': <Map<String, Object?>>[
      for (final thread in threads) thread.toWire(),
    ],
  };
}

final class DesktopExecutionThread {
  const DesktopExecutionThread({
    required this.thread,
    required this.title,
    required this.status,
    this.running,
  });

  final String thread;
  final String title;
  final TimelineStatus status;
  final bool? running;

  Map<String, Object?> toWire() => <String, Object?>{
    'thread': thread,
    'title': title,
    'status': status.name,
    'running': running,
  };
}

final class DesktopExecutionSnapshot {
  DesktopExecutionSnapshot({required List<DesktopExecutionProvider> providers})
    : providers = List<DesktopExecutionProvider>.unmodifiable(providers);

  final List<DesktopExecutionProvider> providers;

  Map<String, Object?> toWire() => <String, Object?>{
    'providers': <Map<String, Object?>>[
      for (final provider in providers) provider.toWire(),
    ],
  };
}

typedef DesktopDshClientProvider = DshClient? Function();
typedef DesktopDshSourcePresenceProvider = bool Function();
typedef DesktopCodexTransportProvider =
    Future<CodexInjectedTransport?> Function();
typedef DesktopCodexServiceProvider = Future<CodexExecutionService?> Function();
typedef DesktopDshAuthorizationProvider =
    Future<DshExecutionAuthorization> Function();

/// 队列里一条等待发送的输入。只保留身份与正文，供界面展示和取消。
final class DesktopQueuedPrompt {
  const DesktopQueuedPrompt({required this.id, required this.text});

  final String id;
  final String text;
}

/// One process-local read surface shared by the window and future workbench
/// hosts. It accepts only already trusted clients and transports. Missing or
/// changing sources stay unknown or blocked instead of becoming empty success.
final class DesktopExecutionRuntime {
  DesktopExecutionRuntime({
    required this.dshClientOf,
    this.dshSourcePresentOf,
    this.codexTransportOf,
    this.codexServiceOf,
    this.dshAuthorizationOf,
    this.inspectOverride,
  });

  factory DesktopExecutionRuntime.unavailable() =>
      DesktopExecutionRuntime(dshClientOf: () => null, codexTransportOf: null);

  factory DesktopExecutionRuntime.fromRemotePort(
    RemoteSessionPort? Function() portOf,
  ) => DesktopExecutionRuntime(
    dshClientOf: () {
      final RemoteSessionPort? port = portOf();
      if (port == null ||
          port.state != HostLinkState.connected ||
          !port.isHostConnected) {
        return null;
      }
      return port.client;
    },
    dshSourcePresentOf: () => portOf() != null,
    codexServiceOf: CodexExecutionService.tryLaunchDefault,
    dshAuthorizationOf: () async => await DshExecutionWriteGrant.read()
        ? const DshExecutionAuthorization.desktopControl()
        : const DshExecutionAuthorization.desktopReadOnly(),
  );

  final DesktopDshClientProvider dshClientOf;
  final DesktopDshSourcePresenceProvider? dshSourcePresentOf;
  final DesktopCodexTransportProvider? codexTransportOf;
  final DesktopCodexServiceProvider? codexServiceOf;
  final DesktopDshAuthorizationProvider? dshAuthorizationOf;
  final Future<DesktopExecutionSnapshot> Function()? inspectOverride;
  final Map<String, DshExecutionViewAdapter> _dsh =
      <String, DshExecutionViewAdapter>{};
  DshExecutionPort? _dshPort;
  DshClient? _dshClient;
  String? _dshGenerationKey;
  CodexReadOnlySession? _codexSession;
  CodexExecutionService? _codexService;
  Future<CodexExecutionService?>? _codexServiceOpening;
  StreamSubscription<CodexReadOnlyFact>? _codexFacts;
  DshExecutionAuthorization? _dshAuthorization;
  CodexExecutionViewAdapter? _codex;
  final ExecutionViewTimeline _timeline = ExecutionViewTimeline();
  Future<CodexReadOnlySession?>? _codexOpening;
  String? _codexReason;
  final Map<String, _CodexThreadRecord> _codexThreadRecords =
      <String, _CodexThreadRecord>{};
  final List<CodexReadOnlyFact> _pendingCodexFacts = <CodexReadOnlyFact>[];
  bool _closed = false;
  final Map<String, StreamSubscription<ExecutionFollowUpdate>> _dshFollows =
      <String, StreamSubscription<ExecutionFollowUpdate>>{};
  final Map<String, List<DesktopQueuedPrompt>> _dshQueues =
      <String, List<DesktopQueuedPrompt>>{};

  Future<DesktopExecutionSnapshot> inspect() async {
    final override = inspectOverride;
    if (override != null) return override();
    if (_closed) return _blockedSnapshot();
    final DesktopExecutionProvider dsh = await _inspectDsh();
    final DesktopExecutionProvider codex = await _inspectCodex();
    if (_closed) return _blockedSnapshot();
    return DesktopExecutionSnapshot(
      providers: <DesktopExecutionProvider>[dsh, codex],
    );
  }

  Future<ExecutionHistoryPage> readDshHistory(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int? limit,
  }) async {
    final adapter = _dsh[sessionId];
    if (_closed || adapter == null) {
      return ExecutionHistoryPage.unavailable(
        _closed ? 'runtime-closed' : 'source-unavailable',
      );
    }
    final page = await adapter.readHistory(
      throughSeq: throughSeq,
      beforeSeq: beforeSeq,
      limit: limit,
    );
    _reducePage(page);
    return page;
  }

  Future<ExecutionHistoryPage> readCodexTurns(
    String threadId, {
    String? cursor,
    int limit = 50,
  }) async {
    final adapter = _codex;
    if (_closed || adapter == null) {
      return ExecutionHistoryPage.unavailable(
        _closed ? 'runtime-closed' : 'source-unavailable',
      );
    }
    final page = await adapter.readTurns(
      threadId,
      cursor: cursor,
      limit: limit,
    );
    _reducePage(page);
    return page;
  }

  ThreadTimelineSnapshot? snapshotFor(ExecutionSourceRef source) {
    if (_closed) return null;
    return _timeline.snapshot(source);
  }

  /// 按最近一次核实的顶层 Codex 会话返回可操作性与短标签；未知或已清除时为 null。
  DesktopCodexThreadFacts? codexThreadFacts(String threadId) =>
      _codexThreadFactsFor(this, threadId);

  void applyFollow(ExecutionFollowUpdate update) {
    if (_closed) return;
    final thread = update.thread;
    if (thread == null) return;
    if (update.issue == 'authorization-revoked' ||
        update.issue == 'unauthorized') {
      _clearCodexThreadRecords(this);
      _timeline.revokeSource(thread.source);
      return;
    }
    if (!update.sourceActive) return;
    if (!_timeline.putThread(thread)) return;
    _applyCodexThreadStatusFollow(this, update);
    for (final item in update.items) {
      _timeline.applyItem(item);
    }
  }

  @visibleForTesting
  void startDshFollows() {
    if (_closed) return;
    for (final entry in _dsh.entries) {
      if (_dshFollows.containsKey(entry.key)) continue;
      _dshFollows[entry.key] = entry.value.followReadOnly().listen(
        applyFollow,
        onError: (Object _) {},
      );
    }
  }

  void _reducePage(ExecutionHistoryPage page) {
    final thread = page.thread;
    if (thread == null || page.issue != null) return;
    if (!_timeline.putThread(thread)) return;
    for (final item in page.items) {
      _timeline.applyItem(item);
    }
  }

  Future<DesktopExecutionProvider> _inspectDsh() async {
    final client = dshClientOf();
    if (client == null) {
      _clearDsh();
      if (dshSourcePresentOf?.call() == true) {
        return const DesktopExecutionProvider(
          provider: ExecutionProvider.dsh,
          status: DesktopExecutionProviderStatus.unavailable,
          reason: 'dsh-service-unavailable',
        );
      }
      return const DesktopExecutionProvider(
        provider: ExecutionProvider.dsh,
        status: DesktopExecutionProviderStatus.unknown,
        reason: 'dsh-service-not-provided',
      );
    }
    final generation = client.mux.generation;
    final generationKey = generation == null
        ? null
        : '${generation.number}:${generation.clientId}';
    if (!identical(client, _dshClient) ||
        generationKey != _dshGenerationKey ||
        client.mux.state != DshConnectionState.connected) {
      _clearDsh();
      _dshClient = client;
      _dshGenerationKey = generationKey;
    }
    if (client.mux.state != DshConnectionState.connected ||
        client.mux.generation == null) {
      return const DesktopExecutionProvider(
        provider: ExecutionProvider.dsh,
        status: DesktopExecutionProviderStatus.unavailable,
        reason: 'dsh-service-unavailable',
      );
    }
    try {
      final sessions = await client.listSessions();
      if (!identical(dshClientOf(), client) ||
          client.mux.state != DshConnectionState.connected ||
          client.mux.generation == null ||
          '${client.mux.generation!.number}:${client.mux.generation!.clientId}' !=
              generationKey) {
        _clearDsh();
        return const DesktopExecutionProvider(
          provider: ExecutionProvider.dsh,
          status: DesktopExecutionProviderStatus.unknown,
          reason: 'dsh-generation-changed',
        );
      }
      final visible = <String>{
        for (final session in sessions)
          if (!session.isSubagent &&
              !session.blank &&
              session.agentAvailable &&
              session.sessionId.trim().isNotEmpty)
            session.sessionId,
      };
      final authorization = await _resolveDshAuthorization();
      if (_closed) return _blockedDshProvider();
      if (!identical(dshClientOf(), client) ||
          client.mux.state != DshConnectionState.connected ||
          client.mux.generation == null ||
          '${client.mux.generation!.number}:${client.mux.generation!.clientId}' !=
              generationKey) {
        _clearDsh();
        return const DesktopExecutionProvider(
          provider: ExecutionProvider.dsh,
          status: DesktopExecutionProviderStatus.unknown,
          reason: 'dsh-generation-changed',
        );
      }
      _dshAuthorization = authorization;
      final source = await DshExecutionSource.authorize(
        client: client,
        serviceId: 'dsh-web:${client.mux.generation!.clientId}',
        kind: DshExecutionSourceKind.authorizedWebService,
        connectedSessionIds: visible,
        authorization: authorization,
      );
      final port = DshExecutionPort(
        source: source,
        allowMutation:
            authorization.canContinue || authorization.canCancelWholeSession,
      );
      _dshPort = port;
      _dsh
        ..clear()
        ..addEntries(
          visible.map(
            (id) => MapEntry<String, DshExecutionViewAdapter>(
              id,
              DshExecutionViewAdapter.bind(port, id),
            ),
          ),
        );
      startDshFollows();
      final threads = <DesktopExecutionThread>[
        for (final session in sessions)
          if (visible.contains(session.sessionId))
            DesktopExecutionThread(
              thread: session.sessionId,
              title: _safeTitle(session.title, session.sessionId),
              status: session.running
                  ? TimelineStatus.running
                  : _dshIdleStatus(session),
              running: session.raw.containsKey('running')
                  ? session.running
                  : null,
            ),
      ];
      return DesktopExecutionProvider(
        provider: ExecutionProvider.dsh,
        status: DesktopExecutionProviderStatus.connected,
        reason: port.allowMutation
            ? 'dsh-authorized-control'
            : 'dsh-authorized-read-only',
        canControl: port.allowMutation,
        threads: threads,
      );
    } on DshExecutionException catch (error) {
      _clearDsh();
      return DesktopExecutionProvider(
        provider: ExecutionProvider.dsh,
        status: _blockedStatus(error.code),
        reason: _safeDshReason(error.code),
      );
    } on Object {
      _clearDsh();
      return const DesktopExecutionProvider(
        provider: ExecutionProvider.dsh,
        status: DesktopExecutionProviderStatus.unknown,
        reason: 'dsh-inspection-unknown',
      );
    }
  }

  Future<DesktopExecutionProvider> _inspectCodex() async {
    if (codexServiceOf == null && codexTransportOf == null) {
      await _closeCodex();
      return const DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.blocked,
        reason: 'codex-trusted-launch-not-configured',
      );
    }
    if (codexServiceOf != null) return _inspectCodexService();
    return _inspectCodexTransport();
  }

  Future<DesktopExecutionProvider> _inspectCodexService() async {
    final service = await (_codexServiceOpening ??= _openCodexService());
    if (service != null) _codexService = service;
    if (_closed) {
      await _closeCodex();
      return _blockedCodexProvider();
    }
    if (service == null) {
      final reason = _codexReason ?? 'codex-executable-not-found';
      await _closeCodex();
      return DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: reason == 'codex-trusted-launch-not-configured'
            ? DesktopExecutionProviderStatus.blocked
            : DesktopExecutionProviderStatus.unavailable,
        reason: reason,
      );
    }
    _codex ??= CodexExecutionViewAdapter.bindSource(service);
    _drainPendingCodexFacts();
    try {
      final page = await service.listThreads(limit: 100);
      if (_closed) {
        await _closeCodex();
        return _blockedCodexProvider();
      }
      final records = _storeCodexThreadRecords(this, page.threads);
      final canControl = records.any(
        (record) => service.canControlThread(record.id),
      );
      return DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.connected,
        reason: canControl
            ? 'codex-authorized-control'
            : 'codex-authorized-read-only',
        canControl: canControl,
        threads: <DesktopExecutionThread>[
          for (final record in records) record.toThread(),
        ],
      );
    } on CodexAppServerFailure catch (error) {
      await _closeCodex();
      return DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: _blockedStatus(error.code),
        reason: _safeCodexReason(error.code),
      );
    } on Object {
      await _closeCodex();
      return const DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.unknown,
        reason: 'codex-inspection-unknown',
      );
    }
  }

  Future<DesktopExecutionProvider> _inspectCodexTransport() async {
    final session = await (_codexOpening ??= _openCodex());
    if (_closed) {
      return const DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.blocked,
        reason: 'runtime-closed',
      );
    }
    if (session == null) {
      _clearCodexThreadRecords(this);
      return DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.unknown,
        reason: _codexReason ?? 'codex-inspection-unknown',
      );
    }
    _codex ??= CodexExecutionViewAdapter.bindSource(session);
    _drainPendingCodexFacts();
    try {
      final page = await session.listThreads(limit: 100);
      if (_closed) {
        await _closeCodex();
        return _blockedCodexProvider();
      }
      final records = _storeCodexThreadRecords(this, page.threads);
      return DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.connected,
        reason: 'codex-authorized-read-only',
        threads: <DesktopExecutionThread>[
          for (final record in records) record.toThread(),
        ],
      );
    } on CodexReadOnlyFailure catch (error) {
      await _closeCodex();
      return DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: _blockedStatus(error.code),
        reason: _safeCodexReason(error.code),
      );
    } on Object {
      await _closeCodex();
      return const DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.unknown,
        reason: 'codex-inspection-unknown',
      );
    }
  }

  Future<CodexReadOnlySession?> _openCodex() async {
    try {
      final transport = await codexTransportOf!();
      if (transport == null) {
        _codexReason = 'codex-trusted-transport-unavailable';
        return null;
      }
      final session = await const CodexExecutionPort().openReadOnly(
        transport,
        onFact: (fact) {
          final adapter = _codex;
          if (adapter == null) {
            if (_pendingCodexFacts.length >= 128) {
              _pendingCodexFacts.removeAt(0);
            }
            _pendingCodexFacts.add(fact);
            return;
          }
          applyFollow(adapter.mapFact(fact));
        },
      );
      if (_closed) {
        await session.close();
        return null;
      }
      _codexSession = session;
      _codexReason = null;
      return session;
    } on CodexReadOnlyFailure catch (error) {
      _codexReason = _safeCodexReason(error.code);
      return null;
    } on Object {
      _codexReason = 'codex-transport-unavailable';
      return null;
    }
  }

  Future<CodexExecutionService?> _openCodexService() async {
    try {
      final service = await codexServiceOf!();
      if (service == null) {
        _codexReason = 'codex-executable-not-found';
        return null;
      }
      _codexFacts = service.facts.listen((fact) {
        final adapter = _codex;
        if (adapter == null) {
          if (_pendingCodexFacts.length >= 128) {
            _pendingCodexFacts.removeAt(0);
          }
          _pendingCodexFacts.add(fact);
          return;
        }
        applyFollow(adapter.mapFact(fact));
      });
      _codexReason = null;
      return service;
    } on CodexAppServerFailure catch (error) {
      _codexReason = _safeCodexReason(error.code);
      return null;
    } on Object {
      _codexReason = 'codex-launch-failed';
      return null;
    }
  }

  Future<DshExecutionAuthorization> _resolveDshAuthorization() async {
    final provider = dshAuthorizationOf;
    if (provider == null) {
      return const DshExecutionAuthorization.desktopReadOnly();
    }
    try {
      return await provider();
    } on Object {
      return const DshExecutionAuthorization.desktopReadOnly();
    }
  }

  void _drainPendingCodexFacts() {
    final adapter = _codex;
    if (adapter == null || _pendingCodexFacts.isEmpty) return;
    final pending = List<CodexReadOnlyFact>.of(_pendingCodexFacts);
    _pendingCodexFacts.clear();
    for (final fact in pending) {
      applyFollow(adapter.mapFact(fact));
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _clearCodexThreadRecords(this);
    final opening = _codexOpening;
    if (opening != null) {
      try {
        await opening;
      } on Object {
        // The opening path already released or rejected its own transport.
      }
    }
    final serviceOpening = _codexServiceOpening;
    if (serviceOpening != null) {
      try {
        await serviceOpening;
      } on Object {
        // The opening path already released or rejected its own service.
      }
    }
    _clearDsh();
    await _closeCodex();
  }

  void _clearDsh() {
    for (final follow in _dshFollows.values) {
      unawaited(follow.cancel());
    }
    _dshFollows.clear();
    _dshPort?.revoke();
    _dshPort = null;
    _dsh.clear();
    _dshClient = null;
    _dshGenerationKey = null;
  }

  Future<void> _closeCodex() async {
    _clearCodexThreadRecords(this);
    final session = _codexSession;
    final service = _codexService;
    _codexSession = null;
    _codexService = null;
    _codex = null;
    _codexOpening = null;
    _codexServiceOpening = null;
    final facts = _codexFacts;
    _codexFacts = null;
    _pendingCodexFacts.clear();
    await facts?.cancel();
    if (session != null) await session.close();
    if (service != null) await service.close();
  }

  DesktopExecutionProvider _blockedDshProvider() =>
      const DesktopExecutionProvider(
        provider: ExecutionProvider.dsh,
        status: DesktopExecutionProviderStatus.blocked,
        reason: 'runtime-closed',
      );

  DesktopExecutionProvider _blockedCodexProvider() =>
      const DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.blocked,
        reason: 'runtime-closed',
      );

  DesktopExecutionSnapshot _blockedSnapshot() => DesktopExecutionSnapshot(
    providers: const <DesktopExecutionProvider>[
      DesktopExecutionProvider(
        provider: ExecutionProvider.dsh,
        status: DesktopExecutionProviderStatus.blocked,
        reason: 'runtime-closed',
      ),
      DesktopExecutionProvider(
        provider: ExecutionProvider.codex,
        status: DesktopExecutionProviderStatus.blocked,
        reason: 'runtime-closed',
      ),
    ],
  );
}

DesktopExecutionProviderStatus _blockedStatus(String code) =>
    code == 'authorization-revoked' ||
        code == 'unauthorized' ||
        code == 'unauthorized-thread' ||
        code == 'unsupported-protocol'
    ? DesktopExecutionProviderStatus.blocked
    : DesktopExecutionProviderStatus.unknown;

String _safeDshReason(String code) =>
    const <String>{
      'authorization-revoked',
      'service-unavailable',
      'session-out-of-scope',
      'transport',
      'unexpected',
    }.contains(code)
    ? code
    : 'dsh-inspection-unknown';

String _safeCodexReason(String code) =>
    const <String>{
      'authorization-revoked',
      'unauthorized-thread',
      'unsupported-protocol',
      'not-initialized',
      'not-ready',
      'request-timeout',
      'disconnected',
      'transport',
      'codex-executable-not-found',
      'codex-launch-failed',
      'codex-trusted-launch-not-configured',
    }.contains(code)
    ? code
    : 'codex-inspection-unknown';

String _safeTitle(Object? raw, String fallback) {
  final value = raw is String ? raw.trim() : '';
  if (value.isEmpty) return fallback;
  return value.length <= 80 ? value : '${value.substring(0, 80)}…';
}

String? _codexThreadId(Map<String, Object?> thread) {
  final value = thread['id'];
  return _isValidCodexThreadId(value) ? value as String : null;
}

TimelineStatus _dshIdleStatus(SessionSummary session) {
  final running = session.raw['running'];
  return running == false ? TimelineStatus.idle : TimelineStatus.unknown;
}

TimelineStatus _codexThreadStatus(Map<String, Object?> thread) =>
    CodexExecutionViewMapper.turnStatus(
      thread['status'],
      completed: false,
      hasError: false,
      threadStatus: true,
    );

bool? _codexThreadRunning(Map<String, Object?> thread) {
  final status = _codexThreadStatus(thread);
  return switch (status) {
    TimelineStatus.active || TimelineStatus.running => true,
    TimelineStatus.idle => false,
    _ => null,
  };
}
