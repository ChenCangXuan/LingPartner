import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../../core/partner/todo_batch.dart';
import '../../remote/partner_link/partner_desktop_chat_protocol.dart';
import '../../remote/partner_link/partner_device_exchange.dart';
import '../../remote/partner_link/partner_link_base.dart'
    show PartnerLinkRefusal, partnerLinkInvalid;
import '../../remote/partner_link/partner_link_channel.dart';
import '../../remote/partner_link/partner_todo_settings.dart';
import '../../remote/partner_link/partner_work_preview.dart';
import '../local_rpc.dart';
import 'desktop_peer_chat.dart';
import 'desktop_todo_authority.dart';

typedef _SeenTodo = ({
  String persona,
  String message,
  String plan,
  String preview,
  int version,
  String digest,
  List<Map<String, Object?>> items,
});

typedef _RevisionKey = ({
  String persona,
  String message,
  String plan,
  String preview,
  int version,
});

typedef _CompletedRevision = ({
  String operation,
  String fingerprint,
  String plan,
});

/// 专用路由只接收已授权的对话与日程，手机不会获得本机通用调用权。
final class DesktopPeer {
  DesktopPeer({
    required PartnerWorkPreview preview,
    required this._owner,
    required this._request,
    required this.onPersonalChanged,
    required this.active,
    this.check,
    this.models,
    this.enroll,
    this.office,
    this.todo,
    this.diagnostics,
  }) : _exchange = PartnerDeviceExchange(preview),
       _channel = preview.credential.channel;

  final String _channel;

  final Future<RpcValues> Function(RpcValues, Future<void> Function())? enroll;
  final Future<RpcValues> Function(RpcValues, Future<void> Function())? office;
  final PartnerDeviceExchange _exchange;
  final LocalRpcIdentity _owner;
  final LocalRpcHandler _request;
  final void Function() onPersonalChanged;
  final bool Function() active;
  final Future<RpcValues> Function(RpcValues, Future<void> Function())? check;
  final Future<RpcValues> Function(RpcValues, Future<void> Function())? models;
  final Future<RpcValues> Function(String, RpcValues, Future<void> Function())?
  todo;
  final Future<RpcValues> Function(RpcValues, Future<void> Function())?
  diagnostics;
  final _seen = <String, _SeenTodo>{};
  final _revisions = <_RevisionKey, _CompletedRevision>{};

  Future<void> _mutations = Future<void>.value();

  // 只串行已解析的变更，不让空闲连接、附件传输或慢工具阻挡会话首屏。
  Future<RpcValues> _run(
    PartnerLinkChannel channel,
    String method,
    RpcValues params,
  ) async {
    final action = params['action'];
    final readOnly =
        method == PartnerDesktopChatProtocol.readMethod ||
        (method == PartnerDeviceExchange.officeMethod &&
            const {
              'board',
              'list',
              'browse',
              'inspect',
              'threads',
              'read',
              'files',
              'preview',
            }.contains(action)) ||
        (method == 'desktop.models' && action == 'read') ||
        (method == PartnerDeviceExchange.enrollMethod && action == 'describe');
    if (readOnly) return _dispatch(channel, method, params);
    final previous = _mutations;
    final done = Completer<void>();
    _mutations = done.future;
    try {
      await previous;
      if (!active() || channel.isClosed) throw LocalRpcError.unavailable;
      await _exchange.verifyRequest(channel, method);
      return await _dispatch(channel, method, params);
    } finally {
      done.complete();
    }
  }

  Future<bool> handleFrame(PartnerLinkChannel channel, String raw) async {
    _SeenTodo? outgoing;
    final handled = await _exchange.handleFrame(channel, raw, (
      method,
      params,
    ) async {
      final result = await _run(channel, method, params);
      if (method == PartnerDesktopChatProtocol.readMethod && todo != null) {
        outgoing = _capture(params, result);
      }
      return result;
    });
    // 只有收到最后一片的接收回执，才允许核对和暂停。回执本身不启动计时。
    final delivered = outgoing;
    if (delivered != null && active() && channel.isReady && !channel.isClosed) {
      _seen[delivered.persona] = delivered;
      _revisions.removeWhere((key, _) => key.persona == delivered.persona);
    }
    return handled;
  }

  Future<RpcValues> _dispatch(
    PartnerLinkChannel channel,
    String method,
    RpcValues params,
  ) async {
    if (!active() || channel.isClosed) throw LocalRpcError.unavailable;
    switch (method) {
      case PartnerDeviceExchange.officeMethod:
        final handlerOffice = office;
        if (handlerOffice == null) throw LocalRpcError.forbidden;
        return handlerOffice(params, () async {
          if (!active()) throw LocalRpcError.denied;
          await _exchange.ownerAccess(channel, method);
        });
      case PartnerDeviceExchange.enrollMethod:
        final issue = enroll;
        if (issue == null) throw LocalRpcError.forbidden;
        return issue(params, () async {
          if (!active()) throw LocalRpcError.denied;
          await _exchange.ownerAccess(channel, method);
        });
      case PartnerDeviceExchange.diagnosticsMethod:
        final handler = diagnostics;
        if (handler == null) throw LocalRpcError.forbidden;
        if (params.length != 3 ||
            params['action'] != 'submit' ||
            params['id'] is! String ||
            params['payload'] is! String) {
          throw LocalRpcError.invalidParams;
        }
        final id = params['id']! as String;
        final payload = params['payload']! as String;
        return handler(
          {'action': 'submit', 'id': id, 'payload': payload},
          () async {
            if (!active()) throw LocalRpcError.denied;
            await _exchange.ownerAccess(channel, method);
          },
        );
      case PartnerDeviceExchange.todoMethod:
        return _todo(channel, params);
      case 'desktop.models':
        final manage = models;
        if (manage == null) throw LocalRpcError.forbidden;
        return manage(params, () async {
          if (!active()) throw LocalRpcError.denied;
          await _exchange.modelAccess(channel);
        });
      case 'desktop.check':
        final handler = check;
        if (handler == null) throw LocalRpcError.forbidden;
        return handler(params, _exchange.checkAccess);
      case PartnerDesktopChatProtocol.taskMethod:
      case PartnerDesktopChatProtocol.noteMethod:
      case PartnerDesktopChatProtocol.noteOriginalsMethod:
      case PartnerDesktopChatProtocol.collectionOriginalMethod:
      case 'desktop.chat.read':
      case 'desktop.chat.send':
      case 'desktop.chat.decide':
        if (method == PartnerDesktopChatProtocol.sendMethod &&
            params.containsKey('quick')) {
          await _exchange.todoAccess(channel);
        }
        final chat = DesktopPeerChat(
          owner: _owner,
          request: _request,
          drafts: _exchange.draftAccess(channel),
          workChannel: _channel,
          attachments: method == 'desktop.chat.send'
              ? _exchange.attachmentAccess(channel, active)
              : null,
          noteOriginalAccess:
              method == PartnerDesktopChatProtocol.noteOriginalsMethod
              ? _exchange.noteOriginalAccess(channel)
              : null,
          collectionOriginalAccess:
              method == PartnerDesktopChatProtocol.collectionOriginalMethod
              ? _exchange.collectionOriginalAccess(channel)
              : null,
        );
        return chat.handle(method, params);
      case 'desktop.tasks.read':
        return _request(_owner, 'checklist.read', params);
      case 'desktop.tasks.change':
        if (!const {
          'create',
          'update',
          'check',
          'uncheck',
        }.contains(params['action'])) {
          throw LocalRpcError.forbidden;
        }
        final id = params['operationId'];
        if (id is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,96}$').hasMatch(id)) {
          throw LocalRpcError.invalidParams;
        }
        // 避免与本机操作号混用，回执仍然使用手机最初的操作号。
        final localId = 'phone_$id';
        final done = await _request(_owner, 'checklist.change', {
          ...params,
          'operationId': localId,
        });
        if (done['operationId'] != localId || done['receiptId'] != localId) {
          throw LocalRpcError.invalidResult;
        }
        onPersonalChanged();
        return {...done, 'operationId': id, 'receiptId': id};
      default:
        throw LocalRpcError.forbidden;
    }
  }

  // 每个伙伴仅保留本次配对完整交付的最新一批摘要。翻历史、尚未收完的页面、
  // 仅有草稿文字的旧客户端都不能凭草稿编号取得计时信息。
  _SeenTodo? _capture(RpcValues request, RpcValues page) {
    if (request['batches'] != true ||
        request['cursor'] != null ||
        page['pending'] != false ||
        page['error'] != null) {
      return null;
    }
    final persona = request['personaId'];
    final version = page['version'];
    final items = page['items'];
    if (persona is! String ||
        version is! int ||
        version < 0 ||
        items is! List ||
        items.isEmpty) {
      return null;
    }
    final item = items.last;
    if (item is! RpcValues ||
        item['role'] != 'assistant' ||
        PartnerDesktopDraft.sequence(item['id']) == null ||
        item['draft'] is! RpcValues) {
      return null;
    }
    final PartnerDesktopDraft pending;
    try {
      pending = PartnerDesktopDraft.parse(item['draft']);
    } on PartnerLinkRefusal {
      return null;
    }
    if (pending.kind != 'task' ||
        pending.status != 'pending' ||
        pending.batch == null) {
      return null;
    }
    final entries = pending.batch!.items;
    return (
      persona: persona,
      message: item['id'] as String,
      plan: pending.planId,
      preview: pending.previewId,
      version: version,
      digest: _digest(entries),
      items: entries,
    );
  }

  static String _digest(Object data) =>
      sha256.convert(utf8.encode(jsonEncode(data))).toString();

  Future<RpcValues> _todo(PartnerLinkChannel channel, RpcValues params) async {
    final run = todo;
    if (run == null) throw LocalRpcError.forbidden;
    PartnerTodoWire.request(params);
    Future<void> recheck() async {
      await _exchange.todoAccess(channel);
      if (!active() || channel.isClosed) throw LocalRpcError.denied;
    }

    final action = params['action'];
    if (action == 'read') {
      final view = await run('companion.todoSettings', const {}, recheck);
      PartnerTodoWire.preferences(params, view);
      return view;
    }
    if (action == 'save') {
      final operation = params['operationId'] as String;
      final session = _exchange.draftAccess(channel).sessionId;
      final local = 'phone_todo_${_digest([session, operation])}';
      final saved = await run('companion.setTodoSettings', {
        'operationId': local,
        'expectedVersion': params['expectedVersion'],
        'mode': params['mode'],
        'seconds': params['seconds'],
      }, recheck);
      if (saved['operationId'] != local || saved['receiptId'] != local) {
        throw LocalRpcError.invalidResult;
      }
      final reply = {
        ...saved,
        'operationId': operation,
        'receiptId': operation,
      };
      PartnerTodoWire.preferences(params, reply);
      return reply;
    }

    // 撤销或暂停授权后，不能再借旧预览查询或操作待办状态。
    await recheck();
    final seen = _seen[params['personaId']];
    if (seen == null ||
        seen.message != params['messageId'] ||
        seen.plan != params['planId'] ||
        seen.preview != params['previewId'] ||
        seen.version != params['chatVersion']) {
      throw LocalRpcError.denied;
    }
    if (_digest(seen.items) != seen.digest) {
      throw LocalRpcError.failed;
    }

    TodoBatch? revision;
    String? revisionFingerprint;
    _RevisionKey? revisionKey;
    _CompletedRevision? completedRevision;
    if (action == 'revise') {
      try {
        revision = TodoBatch.parse(params['items']);
      } on FormatException {
        partnerLinkInvalid();
      }
      if (_todoChanges(seen.items, revision.items) != 1) {
        partnerLinkInvalid('只能修改原待办草稿中的一项。');
      }
      revisionKey = (
        persona: seen.persona,
        message: seen.message,
        plan: seen.plan,
        preview: seen.preview,
        version: seen.version,
      );
      revisionFingerprint = _digest([params['operationId'], revision.items]);
      completedRevision = _revisions[revisionKey];
      if (completedRevision != null) {
        if (completedRevision.operation != params['operationId'] ||
            completedRevision.fingerprint != revisionFingerprint) {
          throw LocalRpcError.denied;
        }
        final reply = <String, Object?>{
          'planId': completedRevision.plan,
          'previousPlanId': seen.plan,
          'status': 'pending',
          'version': 1,
          'operationId': completedRevision.operation,
          'receiptId': completedRevision.operation,
        };
        PartnerTodoWire.revise(params, reply);
        return reply;
      }
    }

    final page = await _request(_owner, 'chat.read', {
      'personaId': seen.persona,
      'chatId': 'main',
      'limit': 1,
    });
    final rows = page['items'];
    if (!PartnerDesktopChatProtocol.validHeader(page, null) ||
        page['version'] != seen.version ||
        page['pending'] != false ||
        page['error'] != null ||
        rows is! List ||
        rows.length != 1) {
      throw LocalRpcError.conflict;
    }
    final row = rows.single;
    if (row is! RpcValues ||
        row['role'] != 'assistant' ||
        row['id'] != seen.message ||
        row['planId'] != seen.plan) {
      throw LocalRpcError.denied;
    }

    if (action == 'revise') {
      final operationId = params['operationId'] as String;
      final session = _exchange.draftAccess(channel).sessionId;
      final local = 'phone_todo_revise_${_digest([session, operationId])}';
      final receipt = await run('companion.reviseTodo', {
        'personaId': seen.persona,
        'planId': seen.plan,
        'operationId': local,
        'expectedVersion': 1,
        'items': revision!.items,
        desktopTodoMessageField: seen.message,
      }, recheck);
      if (receipt.length != 6 ||
          receipt['planId'] is! String ||
          receipt['planId'] == seen.plan ||
          receipt['previousPlanId'] != seen.plan ||
          receipt['status'] != 'pending' ||
          receipt['version'] != 1 ||
          receipt['operationId'] != local ||
          receipt['receiptId'] != local) {
        throw LocalRpcError.invalidResult;
      }
      final reply = <String, Object?>{
        ...receipt,
        'operationId': operationId,
        'receiptId': operationId,
      };
      PartnerTodoWire.revise(params, reply);
      _revisions[revisionKey!] = (
        operation: operationId,
        fingerprint: revisionFingerprint!,
        plan: receipt['planId'] as String,
      );
      return reply;
    }

    final fields = <String, Object?>{
      'personaId': seen.persona,
      'planId': seen.plan,
      desktopTodoMessageField: seen.message,
      if (action == 'previewed')
        desktopTodoUtteranceField: params['utteranceId'],
    };
    void verify(RpcValues view) {
      final items = view['items'];
      if (view['planId'] != seen.plan ||
          view['kind'] != 'task' ||
          !PartnerDesktopDraft.validState(view['status'], view['version']) ||
          items == null) {
        throw LocalRpcError.conflict;
      }
      try {
        if (_digest(TodoBatch.parse(items).items) != seen.digest) {
          throw LocalRpcError.conflict;
        }
      } on FormatException {
        throw LocalRpcError.invalidResult;
      }
    }

    var view = await run('companion.todoStatus', fields, recheck);
    verify(view);
    final timer = view['timer'];
    if (timer != null) {
      if (timer is! RpcValues ||
          view['status'] != 'pending' ||
          !PartnerDesktopDraft.validPreview(timer['payloadHash'])) {
        throw LocalRpcError.invalidResult;
      }
      if (action == 'pause' || action == 'previewed') {
        // 只允许停止或开始这一批。冻结摘要来自电脑刚核实的原稿，
        // 不接受手机指定。到期提交只由电脑自己的领取事务触发。
        final operation =
            'phone_${action == 'pause' ? 'pause' : 'preview'}_${seen.preview}';
        view = await run('companion.todoTimer', {
          ...fields,
          'action': action,
          'expectedVersion': 1,
          'payloadHash': timer['payloadHash'],
          'operationId': operation,
        }, recheck);
        if (view['operationId'] != operation ||
            view['receiptId'] != operation) {
          throw LocalRpcError.invalidResult;
        }
        if (action == 'pause' && view.containsKey('timer')) {
          throw LocalRpcError.invalidResult;
        }
        verify(view);
        final next = view['timer'];
        if (next != null) {
          if (action != 'previewed' ||
              next is! RpcValues ||
              next['payloadHash'] != timer['payloadHash'] ||
              view['status'] != 'pending') {
            throw LocalRpcError.invalidResult;
          }
        }
      }
    }
    final activeTimer = (action == 'status' || action == 'previewed')
        ? view['timer']
        : null;
    final reply = {
      ...params,
      'status': view['status'],
      'version': view['version'],
      if (activeTimer is RpcValues)
        'timer': {
          'seconds': activeTimer['seconds'],
          'now': activeTimer['now'],
          if (activeTimer.containsKey('deadline'))
            'deadline': activeTimer['deadline'],
        },
    };
    PartnerTodoWire.status(params, reply);
    return reply;
  }
}

int _todoChanges(
  List<Map<String, Object?>> before,
  List<Map<String, Object?>> after,
) {
  if (before.length != after.length) return -1;
  var changed = 0;
  for (var index = 0; index < before.length; index++) {
    final previous = before[index];
    final next = after[index];
    if (previous['title'] != next['title'] ||
        previous['body'] != next['body'] ||
        previous['start'] != next['start']) {
      changed++;
    }
  }
  return changed;
}
