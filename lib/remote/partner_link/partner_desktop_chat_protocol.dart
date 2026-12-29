import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../../core/partner/persona_keys.dart';
import '../../core/partner/present_result.dart';
import '../../core/partner/todo_batch.dart';
import '../../services/export/portable_note_exporter.dart'
    show PortableNoteAttachment;
import 'partner_chat_attachment.dart';
import 'partner_check_pages.dart';
import 'partner_link_base.dart';
import 'partner_note_creation.dart';

part 'partner_desktop_check_wire.dart';
part 'partner_desktop_collection_original.dart';
part 'partner_desktop_delivery_wire.dart';
part 'partner_desktop_draft.dart';
part 'partner_desktop_note_originals.dart';

typedef _Values = Map<String, Object?>;

/// 手机和电脑共用同一份对话字段约束。传输实现只负责已配对的请求与响应。
class PartnerDesktopChatProtocol {
  PartnerDesktopChatProtocol({
    required this.sessionId,
    required bool canRead,
    required bool sendGranted,
    Set<PartnerLinkScope> scopes = const {},
    required this._call,
    this._linkWorkFiles = false,
  }) : _canRead = canRead,
       canSend = canRead && sendGranted,
       _scopes = Set.unmodifiable(scopes);

  final String sessionId;
  final bool canSend;
  final bool _canRead;
  final bool _linkWorkFiles;
  final Set<PartnerLinkScope> _scopes;
  bool canDecide(String kind) =>
      canSend &&
      sessionId.isNotEmpty &&
      PartnerLinkScopes.canDecide(_scopes, kind);
  final Future<_Values> Function(String, _Values) _call;

  static const checkMethod = 'desktop.check';
  static const checkListSize = 40;
  bool get canCheck =>
      canSend &&
      sessionId.isNotEmpty &&
      _scopes.containsAll(PartnerLinkScopes.checkScopes);

  /// 一次只提交一个动作。伙伴始终取自已打开的电脑对话。
  Future<Map<String, Object?>> check(
    String personaId,
    Map<String, Object?> request,
  ) async {
    _check(personaId, send: true);
    if (!canCheck) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '请重新配对并允许“负责人只读检查”。',
      );
    }
    final sent = Map<String, Object?>.unmodifiable(request);
    _CheckWire.request(sent);
    final reply = await _call(checkMethod, {
      'personaId': personaId,
      ...sent,
    }).timeout(_timeout);
    _CheckWire.reply(sent, reply);
    if (!reply.containsKey('lines')) return reply;
    final pages = await readPartnerCheckPages(
      reply,
      (turn, offset) => _call(checkMethod, {
        'personaId': personaId,
        'action': 'chunk',
        'workId': reply['workId'],
        'turn': turn,
        'offset': offset,
      }),
    );
    if (!pages.pending) return pages.data;
    // 保留已送达的轮次与原话。详情页在待核实时只允许刷新，不重复提交。
    return {
      ...pages.data,
      if (reply['state'] == 'answered') 'state': 'unknown',
      'lines': [
        ...(pages.data['lines'] as List).cast<_Values>(),
        const {'role': 'notice', 'text': checkPagesPending},
      ],
    };
  }

  static const noteMethod = 'desktop.chat.note';
  static const noteOriginalsMethod = 'desktop.chat.noteOriginals';
  static const collectionOriginalMethod = 'desktop.chat.collectionOriginal';
  static const taskMethod = 'desktop.chat.task';
  static const readMethod = 'desktop.chat.read';
  static const sendMethod = 'desktop.chat.send';
  static const uploadMethod = 'desktop.chat.upload';
  static const decideMethod = 'desktop.chat.decide';
  static const pageSize = 50;
  static const _pageKeys = {'items', 'version', 'pending', 'error', 'cursor'};
  static const _timeout = Duration(seconds: 30);
  static final _id = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static final _control = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');

  static bool validId(Object? value) => value is String && _id.hasMatch(value);

  static bool validText(Object? value, {int limit = 32768}) =>
      value is String &&
      value.length <= limit &&
      value.trim().isNotEmpty &&
      !_control.hasMatch(value);

  static bool validHeader(Map<String, Object?> page, int? before) {
    final version = page['version'];
    final items = page['items'];
    final cursor = page['cursor'];
    final error = page['error'];
    return version is int &&
        version >= 0 &&
        page['pending'] is bool &&
        (error == null || validText(error, limit: 200)) &&
        items is List &&
        items.length <= pageSize &&
        (cursor == null ||
            (cursor is int &&
                cursor > 0 &&
                items.isNotEmpty &&
                (before == null || before == 0 || cursor < before)));
  }

  static bool validItem(Map<String, Object?> item) =>
      validId(item['id']) &&
      (item['role'] == 'user' || item['role'] == 'assistant') &&
      validText(item['text'], limit: 65536) &&
      partnerLinkMillis(item['at']) != null;

  void _check(String personaId, {bool send = false, bool allowed = true}) {
    if (!_canRead || (send && !canSend) || !allowed) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '这次配对没有授权此对话操作。',
      );
    }
    if (!PartnerPersonaKeys.productionPersonas.contains(personaId)) {
      partnerLinkInvalid();
    }
  }

  static bool permitsResult(Set<PartnerLinkScope> scopes, Object? kind) =>
      scopes.contains(PartnerLinkScope.work) &&
      scopes.contains(PartnerLinkScope.dialogue) &&
      switch (kind) {
        'note' => scopes.contains(PartnerLinkScope.note),
        'task' => scopes.containsAll(PartnerLinkScopes.schedule),
        _ => false,
      };

  bool canOpenResult(PresentKind kind) =>
      _canRead && sessionId.isNotEmpty && permitsResult(_scopes, kind.name);

  static DateTime? _time(_Values data) {
    if (!data.containsKey('start')) return null;
    final value = data['start'];
    if (value is! String || value.length > 48) partnerLinkInvalid();
    return DateTime.tryParse(value)?.toLocal() ?? partnerLinkInvalid();
  }

  PresentResult _parseResult(Object? raw) {
    const fields = {'kind', 'key', 'title', 'preview', 'start'};
    final data = partnerLinkObject(raw, fields);
    final kind = data['kind'];
    final preview = data['preview'];
    if (!permitsResult(_scopes, kind) ||
        sessionId.isEmpty ||
        !PartnerDesktopDraft.validPreview(data['key']) ||
        !validText(data['title'], limit: 256) ||
        (kind == 'note' &&
            (data.containsKey('start') ||
                preview is! String ||
                preview.length > 320 ||
                _control.hasMatch(preview) ||
                partnerNoteHasInternalReference(preview))) ||
        (kind == 'task' && data.containsKey('preview'))) {
      partnerLinkInvalid();
    }
    return PresentResult(
      source: PresentSource.pairedDesktop,
      kind: kind == 'note' ? PresentKind.note : PresentKind.task,
      id: data['key'] as String,
      title: data['title'] as String,
      preview: preview as String? ?? '',
      start: _time(data),
    );
  }

  /// 只用原消息与电脑回执定位结果，不从手机传入业务编号或标题。
  Future<PresentDetail?> readResult(
    String personaId,
    String messageId,
    PresentResult result,
  ) async {
    _check(personaId, allowed: canOpenResult(result.kind));
    if (result.source != PresentSource.pairedDesktop ||
        PartnerDesktopDraft.sequence(messageId) == null ||
        !PartnerDesktopDraft.validPreview(result.id)) {
      partnerLinkInvalid();
    }
    final task = result.kind == PresentKind.task;
    final reply = await _call(task ? taskMethod : noteMethod, {
      'personaId': personaId,
      'messageId': messageId,
      'key': result.id,
    }).timeout(_timeout);
    if (reply['key'] != result.id ||
        reply['messageId'] != messageId ||
        reply['kind'] != result.kind.name ||
        reply['found'] is! bool) {
      partnerLinkInvalid();
    }
    if (reply['found'] == false) {
      if (reply.length != 4) partnerLinkInvalid();
      return null;
    }
    final body = reply['body'];
    const fields = {'key', 'messageId', 'kind', 'found', 'title', 'body'};
    final allowed = task ? {...fields, 'start', 'parent', 'done'} : fields;
    if (!allowed.containsAll(reply.keys) ||
        !validText(reply['title']) ||
        body is! String ||
        body.length > 65536 ||
        _control.hasMatch(body) ||
        (task && reply['done'] is! bool) ||
        (reply.containsKey('parent') && !validText(reply['parent'])) ||
        (!task && partnerNoteHasInternalReference(body))) {
      partnerLinkInvalid();
    }
    return (
      title: reply['title'] as String,
      body: body,
      start: _time(reply),
      parent: reply['parent'] as String?,
      done: reply['done'] as bool?,
    );
  }

  Future<Map<String, Object?>> read(String personaId, {int? cursor}) async {
    _check(personaId);
    if (cursor != null && cursor < 0) partnerLinkInvalid();
    final request = <String, Object?>{
      'personaId': personaId,
      'cursor': ?cursor,
    };
    var linkWorkFiles =
        _linkWorkFiles &&
        sessionId.isNotEmpty &&
        _scopes.containsAll(PartnerLinkScopes.all);
    var present = PresentKind.values.any(canOpenResult);
    // 查看整批结果只需查看清单和日程，接收草稿和撤销还要另核对修改权限。
    var batches = canOpenResult(PresentKind.task);
    var deliveries =
        (canDecide('collection') || canDecide('note')) && (present || batches);
    late final _Values page;
    while (true) {
      try {
        page = await _call(readMethod, {
          ...request,
          if (present) 'present': true,
          if (batches) 'batches': true,
          if (deliveries) 'deliveries': true,
          if (linkWorkFiles) 'workFiles': true,
        }).timeout(_timeout);
        break;
      } on PartnerLinkRefusal catch (error) {
        // 旧电脑先退回原能力，仍拒绝才退纯文字；授权拒绝绝不重试。
        if (error.code != PartnerLinkCode.unavailable ||
            (!present && !batches && !linkWorkFiles)) {
          rethrow;
        }
        if (linkWorkFiles) {
          linkWorkFiles = false;
        } else if (deliveries) {
          deliveries = false;
        } else {
          present = false;
          batches = false;
        }
      }
    }
    if (!_pageKeys.containsAll(page.keys) || !validHeader(page, cursor)) {
      partnerLinkInvalid();
    }
    final ids = <String>{};
    final items = <_Values>[];
    for (final raw in page['items'] as List) {
      const fields = {'id', 'role', 'text', 'at', 'draft', 'result', 'results'};
      final item = partnerLinkObject(raw, {
        ...fields,
        if (deliveries) ...{'deliveryFirst', 'deliveryCount'},
        if (linkWorkFiles) 'workFiles',
      });
      final id = item['id'];
      final single = item.containsKey('result');
      final multiple = item.containsKey('results');
      final hasDraft = item.containsKey('draft');
      if (!validItem(item) ||
          PartnerDesktopDeliveryWire.group(item) == null ||
          !ids.add(id as String)) {
        partnerLinkInvalid();
      }
      if ((single || multiple || hasDraft) &&
          (item['role'] != 'assistant' ||
              PartnerDesktopDraft.sequence(id) == null)) {
        partnerLinkInvalid();
      }
      if (single) {
        if (!present || hasDraft || multiple) partnerLinkInvalid();
        item['result'] = _parseResult(item['result']);
      }
      PartnerDesktopDraft? draft;
      if (hasDraft) {
        draft = PartnerDesktopDraft.parse(item['draft']);
        if (!canDecide(draft.kind) || (draft.batch != null && !batches)) {
          partnerLinkInvalid();
        }
        item['draft'] = draft;
      }
      if (multiple) {
        final batch = draft?.batch;
        final rows = item['results'];
        if (!present ||
            !batches ||
            rows is! List ||
            rows.isEmpty ||
            rows.length > TodoBatch.limit ||
            (draft != null &&
                (draft.status != 'committed' ||
                    batch?.items.length != rows.length))) {
          partnerLinkInvalid();
        }
        // 仍保留整批草稿用于撤销。每张卡与冻结的同一位置对应，不能按标题猜目标。
        final keys = <String>{};
        final cards = <PresentResult>[];
        for (final (i, rawCard) in rows.indexed) {
          final card = _parseResult(rawCard);
          final expected = batch?.items[i];
          if (card.kind != PresentKind.task ||
              !keys.add(card.id) ||
              (expected != null &&
                  (card.title != expected['title'] ||
                      card.start != _time(expected)))) {
            partnerLinkInvalid();
          }
          cards.add(card);
        }
        item['results'] = List<PresentResult>.unmodifiable(cards);
      }
      if (item.containsKey('workFiles')) {
        final key = item['workFiles'];
        if (!linkWorkFiles ||
            draft == null ||
            draft.status != 'committed' ||
            (draft.kind != 'work' && draft.kind != 'revise') ||
            key is! String ||
            !RegExp(r'^[0-9a-f]{32}$').hasMatch(key)) {
          partnerLinkInvalid();
        }
        item['workFiles'] = (session: sessionId, work: key);
      }
      items.add(item);
    }
    // 同一毫秒内也可能有多条消息，沿用电脑存储顺序。
    return {'error': null, 'cursor': null, ...page, 'items': items};
  }

  /// 回执以电脑查到的实际状态为准。电脑先操作时，结果可与本次点击不同。
  Future<PartnerDesktopDraft> decide(
    String personaId, {
    required String messageId,
    required PartnerDesktopDraft draft,
    required int chatVersion,
    required bool confirm,
  }) => _decide(
    personaId,
    messageId,
    draft,
    chatVersion,
    confirm ? 'confirm' : 'cancel',
  );

  /// 用户主动撤销时仍核对原消息与整批预览，不从手机传入要删除的待办编号。
  Future<PartnerDesktopDraft> undoTasks(
    String personaId, {
    required String messageId,
    required PartnerDesktopDraft draft,
    required int chatVersion,
  }) => _decide(personaId, messageId, draft, chatVersion, 'undo');

  Future<PartnerDesktopDraft> _decide(
    String personaId,
    String messageId,
    PartnerDesktopDraft draft,
    int chatVersion,
    String action,
  ) async {
    _check(personaId, send: true, allowed: canDecide(draft.kind));
    final undo = action == 'undo';
    if ((undo && draft.batch == null) ||
        draft.status != (undo ? 'committed' : 'pending') ||
        PartnerDesktopDraft.sequence(messageId) == null ||
        chatVersion < 0) {
      partnerLinkInvalid();
    }
    final receipt = await _call(decideMethod, {
      'personaId': personaId,
      'messageId': messageId,
      'planId': draft.planId,
      'kind': draft.kind,
      'previewId': draft.previewId,
      'version': draft.version,
      'chatVersion': chatVersion,
      'action': action,
    }).timeout(_timeout);
    final undone = receipt['status'] == 'undone';
    final hasRemaining = receipt.containsKey('undoRemainingMs');
    final remaining = receipt['undoRemainingMs'];
    if (receipt.length != (undone ? 7 : 6) + (hasRemaining ? 1 : 0) ||
        (hasRemaining &&
            (undone ||
                receipt['status'] != 'committed' ||
                draft.kind != 'task' ||
                draft.batch == null ||
                remaining is! int ||
                remaining < 0 ||
                remaining > PartnerDesktopDraft.maxUndoRemainingMs)) ||
        (undo && !undone) ||
        receipt['messageId'] != messageId ||
        receipt['planId'] != draft.planId ||
        receipt['previewId'] != draft.previewId ||
        receipt['action'] != action ||
        receipt['status'] == 'pending' ||
        !PartnerDesktopDraft.validState(
          receipt['status'],
          receipt['version'],
        )) {
      partnerLinkInvalid();
    }
    return draft.withStatus(
      receipt['status'] as String,
      removed: receipt['removed'],
      undoRemainingMs: remaining as int?,
    );
  }

  /// 小附件兼容旧端。大原件只经独立的分片请求，拒绝或断开时禁止退回纯文字。
  Future<Map<String, Object?>> sendAttachments(
    String personaId, {
    required String text,
    required int version,
    required String operationId,
    required List<PartnerChatAttachment> files,
  }) async {
    _check(
      personaId,
      send: true,
      allowed:
          sessionId.isNotEmpty &&
          _scopes.containsAll(PartnerLinkScopes.sendScopes),
    );
    if (!validId(operationId) || version < 0 || !validText(text)) {
      partnerLinkInvalid();
    }
    final total = PartnerChatAttachment.checkBatch(files);
    final upload = total > PartnerChatAttachment.maxBytes;
    final digest = PartnerChatAttachment.requestDigest(
      sessionId: sessionId,
      persona: personaId,
      operationId: operationId,
      version: version,
      text: text,
      files: files,
    );
    final receipt = await _call(upload ? uploadMethod : sendMethod, {
      'personaId': personaId,
      'text': text,
      'version': version,
      'operationId': operationId,
      'attachments': upload
          ? List<PartnerChatAttachment>.unmodifiable(files)
          : [for (final file in files) file.toWire()],
    }).timeout(upload ? const Duration(seconds: 150) : _timeout);
    if (receipt.length != 4 ||
        receipt['operationId'] != operationId ||
        receipt['accepted'] != true ||
        receipt['attachmentDigest'] != digest ||
        PartnerDesktopDraft.sequence(receipt['messageId']) == null) {
      partnerLinkInvalid();
    }
    return receipt;
  }

  /// 收到受理回执不代表已生成回复。断线后可用原编号、版本和原文核对。
  Future<Map<String, Object?>> send(
    String personaId, {
    required String text,
    required int version,
    required String operationId,
    bool? quick,
  }) async {
    _check(personaId, send: true);
    if (quick != null &&
        (sessionId.isEmpty ||
            !_scopes.containsAll(PartnerLinkScopes.todoScopes))) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '请重新配对并允许“伙伴代建待办”。',
      );
    }
    if (!validId(operationId) || version < 0 || !validText(text)) {
      partnerLinkInvalid();
    }
    final eligible = quick != null;
    final receipt = await _call(sendMethod, {
      'personaId': personaId,
      'text': text,
      'version': version,
      'operationId': operationId,
      if (eligible) 'quick': quick,
    }).timeout(_timeout);
    if (receipt.length != (eligible ? 3 : 2) ||
        receipt['operationId'] != operationId ||
        receipt['accepted'] != true ||
        (eligible &&
            PartnerDesktopDraft.sequence(receipt['messageId']) == null)) {
      partnerLinkInvalid();
    }
    return {
      'operationId': operationId,
      'accepted': true,
      if (eligible) 'messageId': receipt['messageId'],
    };
  }
}
