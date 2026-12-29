part of 'acp_execution_service.dart';

/// 只有一次性选项。界面按 allow 显示固定语义，name 是未经信任的补充文字。
typedef AcpPermissionOption = ({String optionId, String name, bool allow});

final class AcpPermission {
  AcpPermission._(
    this.turnId,
    this.toolCallId,
    this.title,
    this.details,
    this.options,
    this.warning,
  );

  final String requestRef = _nonce();
  final String turnId;
  final String toolCallId;
  final String title;
  final String? warning;
  final Map<String, String> details;
  final List<AcpPermissionOption> options;
}

final class _Pending {
  _Pending(this.id, this.permission);
  final Object id;
  final AcpPermission permission;
  late final Timer timeout;
  bool submitting = false;
}

const _cancelled = {
  'outcome': {'outcome': 'cancelled'},
};

final class _Permissions {
  _Permissions(this.service);

  final AcpExecutionService service;
  final _requests = <String, _Pending>{};

  List<AcpPermission> get pending => List.unmodifiable([
    for (final p in _requests.values)
      if (!p.submitting) p.permission,
  ]);

  void request(Object id, _Json params) {
    if (_requests.values.any((p) => p.id == id)) throw _invalid;
    final turn = service.activeTurn;
    final session = service.sessionId;
    final meta = params['_meta'];
    if (turn == null ||
        session == null ||
        service._cancelling ||
        !service._rpc.dispatched ||
        params['sessionId'] != session ||
        (meta is _Json && meta['isReplay'] == true)) {
      _cancel(id);
      return;
    }
    final tool = params['toolCall'];
    final call = tool is _Json ? _id(tool['toolCallId']) : null;
    if (call != null && _childTool(session, call)) {
      _cancel(id);
      return;
    }
    // 无表单的 agy 会用 interaction_ 发送提问，不能当作执行授权。
    final question = call != null && call.startsWith('interaction_');
    final permission =
        !question &&
            tool is _Json &&
            call != null &&
            _requests.length < 16 &&
            !_requests.values.any((p) => p.permission.toolCallId == call)
        ? _parse(turn, call, tool, params['options'])
        : null;
    if (permission == null) {
      service._events.add(
        AcpEvent._(
          session,
          turn,
          question ? TimelineKind.question : TimelineKind.approval,
          TimelineStatus.cancelled,
          issue: question ? 'question-unsupported' : 'permission-unsupported',
        ),
      );
      _cancel(id);
      return;
    }
    final request = _Pending(id, permission);
    final ref = permission.requestRef;
    _requests[ref] = request;
    request.timeout = Timer(
      service._permissionTimeout,
      () => _remove(request, reply: true, issue: 'permission-timeout'),
    );
    _emit(request, TimelineStatus.awaitingApproval);
  }

  void _emit(_Pending request, TimelineStatus status, {String? issue}) {
    final permission = request.permission;
    service._events.add(
      AcpEvent._(
        service.sessionId!,
        permission.turnId,
        TimelineKind.approval,
        status,
        requestRef: permission.requestRef,
        toolCallId: permission.toolCallId,
        issue: issue,
      ),
    );
  }

  void _cancel(Object id) {
    service._rpc.background({'id': id, 'result': _cancelled});
  }

  void _remove(_Pending request, {required bool reply, String? issue}) {
    if (_requests.remove(request.permission.requestRef) == null) return;
    request.timeout.cancel();
    _emit(
      request,
      reply ? TimelineStatus.cancelled : TimelineStatus.unknown,
      issue: issue,
    );
    if (reply) _cancel(request.id);
  }

  void revoke(Object? id) {
    for (final request in _requests.values) {
      if (request.id == id) {
        _remove(request, reply: true);
        return;
      }
    }
  }

  void finishTool(String id) {
    for (final request in _requests.values) {
      if (request.permission.toolCallId == id) {
        _remove(request, reply: true);
        return;
      }
    }
  }

  void cancelAll({bool reply = true}) {
    for (final request in _requests.values.toList()) {
      _remove(request, reply: reply);
    }
  }

  Future<void> answer(String ref, String? selected) async {
    final request = _requests[ref];
    if (request == null ||
        request.submitting ||
        service._cancelling ||
        request.permission.turnId != service.activeTurn) {
      throw const AcpFailure('expired');
    }
    if (selected != null &&
        !request.permission.options.any((o) => o.optionId == selected)) {
      throw const AcpFailure('option-not-offered');
    }
    request.submitting = true;
    await service._rpc.send(
      {
        'id': request.id,
        'result': selected == null
            ? _cancelled
            : {
                'outcome': {'outcome': 'selected', 'optionId': selected},
              },
      },
      stillValid: () {
        // 排队写入期间可能已撤销、超时、中断或切换回合。最后一刻再核验。
        if (_requests[ref] != request ||
            service._cancelling ||
            request.permission.turnId != service.activeTurn) {
          return false;
        }
        _requests.remove(ref);
        request.timeout.cancel();
        _emit(
          request,
          selected == null ? TimelineStatus.cancelled : TimelineStatus.updated,
        );
        return true;
      },
    );
  }
}

AcpPermission? _parse(String turn, String call, _Json tool, Object? options) {
  final title = tool['title'];
  if (title is! String ||
      title.trim().isEmpty ||
      title.length > 4096 ||
      options is! List ||
      options.length > 32) {
    return null;
  }
  final ids = <String>{};
  final offered = <AcpPermissionOption>[];
  final warnings = <String>{};
  for (final option in options) {
    if (option is! _Json) return null;
    final id = _id(option['optionId']);
    if (id == null || !ids.add(id)) return null;
    final meta = option['_meta'];
    if (meta is _Json && meta.containsKey('agy.security.warning')) {
      final warning = meta['agy.security.warning'];
      if (warning is! _Json) return null;
      final message = warning['message'] ?? warning['title'];
      if (message is! String || message.length > 2048) return null;
      warnings.add(message);
    }
    final kind = option['kind'];
    if (kind != 'allow_once' && kind != 'reject_once') continue;
    final name = _id(option['name']);
    if (name == null) return null;
    offered.add((optionId: id, name: name, allow: kind == 'allow_once'));
  }
  if (offered.isEmpty) return null;

  // 只向当前待答卡展示可核实的命令、工作目录和目标。不转发环境、正文或原始载荷。
  final raw = tool['rawInput'];
  final details = <String, String>{};
  if (raw is _Json) {
    for (final key in const [
      'CommandLine',
      'command_line',
      'commandLine',
      'command',
      'Cwd',
      'WorkingDirectory',
      'working_dir',
      'workingDir',
      'cwd',
      'Path',
      'AbsolutePath',
      'TargetFile',
      'path',
      'file_path',
      'Action',
      'Target',
      'Reason',
    ]) {
      final value = raw[key];
      if (value == null) continue;
      if (value is! String || value.length > 8192) return null;
      details[key] = value;
    }
  }
  return AcpPermission._(
    turn,
    call,
    title,
    Map.unmodifiable(details),
    List.unmodifiable(offered),
    warnings.isEmpty ? null : warnings.join('\n'),
  );
}
