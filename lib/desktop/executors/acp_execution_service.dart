/// 一个实例独占一个经用户选择的 agy acp 进程和一条会话。
/// 调用方维护账号、已授权工作区和事项绑定，切换前必须关闭旧实例。
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'codex_app_server_process.dart' show codexLine;
import 'codex_protocol.dart' show CodexFrameReader;
import 'execution_view_contract.dart';

part 'acp_permissions.dart';
part 'acp_process.dart';
part 'acp_rpc.dart';
part 'acp_updates.dart';
part 'acp_windows.dart';

String _nonce() => const Uuid().v4();

final class AcpExecutionService {
  AcpExecutionService._(
    AcpTransport transport,
    this._cwd,
    this._permissionTimeout,
    this._turnTimeout,
    this._requestTimeout,
    this._idleTimeout,
  ) {
    _rpc = _AcpRpc(transport, _receive, _disconnected);
    _permissions = _Permissions(this);
  }

  /// 只握手。选择可信程序和工作区之后，由用户显式触发。
  static Future<AcpExecutionService> launch({
    required String executable,
    required String workspace,
  }) async {
    final transport = _AcpProcess.start(executable, workspace);
    return connect(transport: transport, workspace: transport.workspace);
  }

  /// 注入受控字节流，供协议回放。生产入口为 [launch]。
  static Future<AcpExecutionService> connect({
    required AcpTransport transport,
    required String workspace,
    Duration permissionTimeout = const Duration(minutes: 2),
    Duration turnTimeout = const Duration(minutes: 30),
    Duration requestTimeout = const Duration(seconds: 30),
    Duration idleTimeout = const Duration(minutes: 15),
  }) async {
    final client = AcpExecutionService._(
      transport,
      workspace,
      permissionTimeout,
      turnTimeout,
      requestTimeout,
      idleTimeout,
    );
    try {
      client._rpc.start();
      await client._rpc.call(
        'initialize',
        {
          'protocolVersion': 1,
          'clientCapabilities': {
            'fs': {'readTextFile': false, 'writeTextFile': false},
            'terminal': false,
          },
        },
        requestTimeout,
        client._initialized,
      );
      client._ensureConnected();
      client._idle();
      return client;
    } catch (_) {
      await client.close();
      rethrow;
    }
  }

  final String _cwd;
  final Duration _permissionTimeout,
      _turnTimeout,
      _requestTimeout,
      _idleTimeout;
  late final _AcpRpc _rpc;
  late final _Permissions _permissions;
  final _events = StreamController<AcpEvent>.broadcast();
  final _replay = <AcpEvent>[];
  int _replayLength = 0;
  bool _opening = false;
  String? _loading;
  String? _session;
  String? _turn;
  String? _restoreMethod;
  bool _cancelling = false;
  bool _hasOutput = false;
  Timer? _idleTimer;

  final String connectionId = _nonce();
  String? get sessionId => _session;
  String? get activeTurn => _turn;
  bool get canLoadSession => _restoreMethod != null && !isClosed;
  bool get isClosed => _rpc.failure != null;
  AcpFailure? get failure => _rpc.failure;
  Stream<AcpEvent> get events => _events.stream;
  List<AcpPermission> get pendingPermissions => _permissions.pending;

  void _initialized(_Json result) {
    final info = result['agentInfo'];
    if (result['protocolVersion'] is! int ||
        result['protocolVersion'] != 1 ||
        info is! _Json ||
        info['name'] != 'antigravity-acp') {
      throw const AcpFailure('unsupported-agent');
    }
    final capabilities = result['agentCapabilities'];
    if (capabilities is! _Json) return;
    final sessions = capabilities['sessionCapabilities'];
    if (capabilities['loadSession'] == true) {
      _restoreMethod = 'session/load';
    } else if (sessions is _Json && sessions['resume'] is _Json) {
      _restoreMethod = 'session/resume';
    }
  }

  void _ensureConnected() {
    if (failure != null) throw failure!;
  }

  void _idle() {
    _idleTimer?.cancel();
    _idleTimer = Timer(
      _idleTimeout,
      () => _rpc.stop(const AcpFailure('idle-timeout')),
    );
  }

  Future<String> newSession() => _open(null);

  /// 只传当前账号、工具与工作区已经核实的原生会话 ID。失败不另开会话。
  Future<String> loadSession(String sessionId) => _open(sessionId);

  Future<String> _open(String? existing) async {
    _ensureConnected();
    if (_opening || _session != null) throw const AcpFailure('already-open');
    if (existing != null) {
      if (_id(existing) == null) throw const AcpFailure('invalid-session');
      if (!canLoadSession) throw const AcpFailure('load-unsupported');
    }
    _idleTimer?.cancel();
    _opening = true;
    _loading = existing;
    await _rpc.call(
      existing == null ? 'session/new' : _restoreMethod!,
      {
        'cwd': _cwd,
        'mcpServers': const [],
        'sessionId': ?existing,
      },
      _requestTimeout,
      (result) {
        final id = _id(result['sessionId']);
        if ((existing == null && id == null) ||
            (existing != null &&
                result.containsKey('sessionId') &&
                id != existing) ||
            (result.containsKey('cwd') && result['cwd'] != _cwd)) {
          throw const AcpFailure('session-mismatch');
        }
        _checkMode(result, requireEvidence: true);
        _session = existing ?? id!;
        _opening = false;
        _loading = null;
        for (final event in _replay) {
          _events.add(event);
        }
        _replay.clear();
        _idle();
      },
    );
    _ensureConnected();
    return _session!;
  }

  /// 返回原生 stopReason。end_turn 只代表该轮结束，成果由事项层另行验收。
  Future<String> sendPrompt(String text) async {
    _ensureConnected();
    final session = _session;
    if (session == null) throw const AcpFailure('session-not-open');
    if (_turn != null) throw const AcpFailure('busy');
    if (text.trim().isEmpty || text.length > 128 * 1024) {
      throw const AcpFailure('invalid-prompt');
    }
    _idleTimer?.cancel();
    _turn = _nonce();
    _hasOutput = false;
    late String stopReason;
    await _rpc.call(
      'session/prompt',
      {
        'sessionId': session,
        'prompt': [
          {'type': 'text', 'text': text},
        ],
      },
      _turnTimeout,
      (result) {
        final reason = _id(result['stopReason']);
        if (reason == null) throw _invalid;
        stopReason = reason;
        final empty = reason == 'end_turn' && !_hasOutput;
        _permissions.cancelAll();
        _events.add(
          AcpEvent._(
            session,
            _turn,
            TimelineKind.turn,
            switch (reason) {
              'end_turn' =>
                empty ? TimelineStatus.unknown : TimelineStatus.completed,
              'cancelled' => TimelineStatus.cancelled,
              'refusal' => TimelineStatus.rejected,
              'max_tokens' || 'max_turn_requests' => TimelineStatus.interrupted,
              _ => TimelineStatus.unknown,
            },
            stopReason: reason,
            issue: empty ? 'empty-output' : null,
          ),
        );
        _turn = null;
        _cancelling = false;
        _idle();
      },
    );
    return stopReason;
  }

  /// 只确认中断通知已写出。以原 prompt 的回执判断是否真的停止。
  Future<void> interrupt(String expectedTurn) async {
    _ensureConnected();
    if (expectedTurn != _turn || _cancelling) throw const AcpFailure('expired');
    _cancelling = true;
    _rpc.deadline(const Duration(seconds: 10));
    final write = _rpc.send({
      'method': 'session/cancel',
      'params': {'sessionId': _session},
    }, stillValid: () => _turn == expectedTurn);
    _permissions.cancelAll();
    await write;
  }

  /// 唯一的审批入口。null 撤销本次请求，其他值必须来自本次可选项。
  Future<void> answerPermission(
    String requestRef, {
    required String? optionId,
  }) => _permissions.answer(requestRef, optionId);

  void _receive(String method, _Json params, Object? id) {
    if (id != null) {
      if (method == 'session/request_permission') {
        _permissions.request(id, params);
      } else {
        _rpc.background({
          'id': id,
          'error': {'code': -32601, 'message': 'Method not found'},
        });
      }
      return;
    }
    if (method == r'$/cancel_request') {
      _permissions.revoke(params['requestId']);
      return;
    }
    if (method != 'session/update') return;
    final session = _session ?? _loading;
    if (session == null || params['sessionId'] != session) return;
    final update = params['update'];
    if (update is! _Json) throw _invalid;
    final meta = params['_meta'];
    final replay =
        _loading != null || (meta is _Json && meta['isReplay'] == true);
    final type = update['sessionUpdate'];
    if (type == 'current_mode_update' || type == 'config_option_update') {
      _checkMode(update, requireEvidence: type == 'current_mode_update');
      return;
    }
    final event = _update(
      session,
      replay || !_rpc.dispatched ? null : _turn,
      update,
      replay,
    );
    if (event == null) return;
    if (_loading == null) {
      if (!replay && _turn != null && _rpc.dispatched) {
        if (event.text?.trim().isNotEmpty == true ||
            event.entries.isNotEmpty ||
            event.kind == TimelineKind.toolCall) {
          _hasOutput = true;
        }
        if (event.kind == TimelineKind.toolCall &&
            (event.status == TimelineStatus.completed ||
                event.status == TimelineStatus.failed)) {
          _permissions.finishTool(event.toolCallId!);
        }
      }
      _events.add(event);
    } else {
      _replayLength += event._length;
      if (_replay.length >= 8192 || _replayLength > 4 * 1024 * 1024) {
        throw const AcpFailure('history-limit');
      }
      _replay.add(event);
    }
  }

  void _disconnected(AcpFailure error) {
    _idleTimer?.cancel();
    _permissions.cancelAll(reply: false);
    _replay.clear();
    if (_session != null) {
      _events.add(
        AcpEvent._(
          _session!,
          _turn,
          TimelineKind.status,
          error.indeterminate
              ? TimelineStatus.unknown
              : error.code == 'closed'
              ? TimelineStatus.idle
              : TimelineStatus.failed,
          issue: error.code,
        ),
      );
    }
    _turn = null;
    unawaited(_events.close());
  }

  Future<void> close() => _rpc.close();
}

// agy 的 default 为普通询问模式。缺证据、冲突、自动编辑和全自动模式均停止。
void _checkMode(_Json data, {required bool requireEvidence}) {
  const unsafe = AcpFailure('unverified-permission-mode', indeterminate: true);
  final modes = data['modes'];
  if (modes != null && modes is! _Json) throw unsafe;
  final values = <Object?>[
    if (modes is _Json) modes['currentModeId'],
    if (data.containsKey('currentModeId')) data['currentModeId'],
  ];
  final config = data['configOptions'];
  if (config != null) {
    if (config is! List) throw unsafe;
    for (final option in config) {
      if (option is! _Json) throw unsafe;
      if (option['category'] == 'mode' || option['id'] == 'mode') {
        values.add(option['currentValue']);
      }
    }
  }
  if ((requireEvidence && values.isEmpty) ||
      values.any((v) => v != 'default')) {
    throw unsafe;
  }
}
