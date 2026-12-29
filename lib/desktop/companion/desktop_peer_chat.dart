import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../../core/partner/persona_keys.dart';
import '../../core/partner/present_result.dart';
import '../../core/partner/todo_batch.dart';
import '../../data/repositories/file_library_repository.dart'
    show FileLibrarySource;
import '../../remote/partner_link/partner_chat_attachment.dart';
import '../../remote/partner_link/partner_desktop_chat_protocol.dart';
import '../../remote/partner_link/partner_device_exchange.dart'
    show PartnerAttachmentAccess, PartnerDraftAccess, PartnerNoteOriginalAccess;
import '../../remote/partner_link/partner_link_base.dart'
    show PartnerLinkScopes, PartnerLinkRefusal, partnerLinkMaxFrameBytes;
import '../../remote/partner_link/partner_note_creation.dart';
import '../../services/export/portable_note_exporter.dart'
    show PortableNoteAttachment;
import '../desktop_note_file.dart';
import '../local_rpc.dart';
import '../../remote/partner_link/partner_result_origin.dart';
import 'desktop_note_display.dart';
import 'desktop_chat_attachments.dart';

part 'desktop_peer_materials.dart';
part 'desktop_peer_decisions.dart';
part 'desktop_peer_send.dart';
part 'desktop_peer_note_originals.dart';
part 'desktop_peer_collection_original.dart';

/// 仅供 PartnerDeviceExchange 完成设备认证和逐项授权后派发。
/// 本机身份、主对话和提案来源均由电脑确定。
class DesktopPeerChat {
  DesktopPeerChat({
    required this._owner,
    required this._request,
    this._drafts,
    this._workChannel,
    this._attachments,
    this._noteOriginalAccess,
    this._collectionOriginalAccess,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final LocalRpcIdentity _owner;
  final LocalRpcHandler _request;
  final PartnerDraftAccess? _drafts;
  final String? _workChannel;
  final PartnerAttachmentAccess? _attachments;
  final PartnerNoteOriginalAccess? _noteOriginalAccess;
  final PartnerNoteOriginalAccess? _collectionOriginalAccess;
  final DateTime Function() _clock;

  Future<RpcValues> handle(String method, RpcValues params) async {
    if (method != PartnerDesktopChatProtocol.readMethod &&
        method != PartnerDesktopChatProtocol.noteMethod &&
        method != PartnerDesktopChatProtocol.noteOriginalsMethod &&
        method != PartnerDesktopChatProtocol.collectionOriginalMethod &&
        method != PartnerDesktopChatProtocol.taskMethod &&
        method != PartnerDesktopChatProtocol.sendMethod &&
        method != PartnerDesktopChatProtocol.decideMethod) {
      throw LocalRpcError.forbidden;
    }
    final persona = params['personaId'];
    if (persona is! String ||
        !PartnerPersonaKeys.productionPersonas.contains(persona)) {
      throw LocalRpcError.invalidParams;
    }
    if (method == PartnerDesktopChatProtocol.sendMethod) {
      return _send(persona, params);
    }
    if (method == PartnerDesktopChatProtocol.decideMethod) {
      return _decide(persona, params);
    }
    if (method == PartnerDesktopChatProtocol.noteOriginalsMethod) {
      return _readNoteOriginals(persona, params);
    }
    if (method == PartnerDesktopChatProtocol.collectionOriginalMethod) {
      return _readCollectionOriginal(persona, params);
    }
    if (method == PartnerDesktopChatProtocol.taskMethod ||
        method == PartnerDesktopChatProtocol.noteMethod) {
      return _detail(persona, method, params);
    }
    final cursor = params['cursor'];
    if (!const {
          'personaId',
          'cursor',
          'present',
          'batches',
          'deliveries',
          'workFiles',
        }.containsAll(params.keys) ||
        (params.containsKey('batches') && params['batches'] != true) ||
        (params.containsKey('present') && params['present'] != true) ||
        (params.containsKey('workFiles') && params['workFiles'] != true) ||
        (params.containsKey('deliveries') && params['deliveries'] != true) ||
        (cursor != null && (cursor is! int || cursor < 0))) {
      throw LocalRpcError.invalidParams;
    }
    return _read(
      persona,
      cursor as int?,
      present: params['present'] == true,
      batches: params['batches'] == true,
      deliveries: params['deliveries'] == true,
      workFiles:
          params['workFiles'] == true &&
          _drafts?.scopes.containsAll(PartnerLinkScopes.all) == true,
    );
  }

  // 仅在只读展示时把保存的换页符映射为换行。标识、标题、授权、
  // 确认预览及其摘要仍按原值核验，不改写历史或放宽协议的字符限制。
  static Object? _displayBody(Object? body) =>
      body is String ? body.replaceAll('\f', '\n') : body;

  static RpcValues _displayMessage(RpcValues row) {
    final text = _displayBody(row['text']);
    return text == row['text'] ? row : {...row, 'text': text};
  }

  static bool _taskId(String value) {
    final number = int.tryParse(value);
    return number != null && number > 0 && number.toString() == value;
  }

  Future<RpcValues> _read(
    String persona,
    int? before, {
    required bool present,
    required bool batches,
    required bool deliveries,
    required bool workFiles,
  }) async {
    final page = await _request(_owner, 'chat.read', {
      'personaId': persona,
      'chatId': 'main',
      'limit': PartnerDesktopChatProtocol.pageSize,
      'cursor': ?before,
    });
    if (!PartnerDesktopChatProtocol.validHeader(page, before)) {
      throw LocalRpcError.invalidResult;
    }
    final result = <String, Object?>{
      'version': page['version'],
      'pending': page['pending'],
      'error': page['error'],
    };
    final newest = <RpcValues>[];
    final seen = <String>{};
    var cursor = page['cursor'] as int?;
    // 留出加密请求的响应封装和游标空间。按转义后的 UTF-8 字节数
    // 从最新一条开始取整条消息。单条长消息也保留原文，交传输层处理。
    var remaining = partnerLinkMaxFrameBytes - 512 - _bytes(result);
    for (final row in (page['items'] as List).reversed) {
      if (row is! RpcValues) throw LocalRpcError.invalidResult;
      final raw = _displayMessage(row);
      if (!PartnerDesktopChatProtocol.validItem(raw) ||
          !seen.add(raw['id'] as String)) {
        throw LocalRpcError.invalidResult;
      }
      final group = PartnerDesktopDeliveryWire.group(raw);
      if (group == null) throw LocalRpcError.invalidResult;
      final plan = raw['planId'];
      final item = <String, Object?>{
        'id': raw['id'],
        'role': raw['role'],
        'at': raw['at'],
        if (deliveries) ...group,
        if (plan == null)
          'text': raw['text']
        else
          ...await _proposal(
            persona,
            raw,
            plan,
            present: present,
            batches: batches,
            workFiles: workFiles,
          ),
      };
      remaining -= _bytes(item) + 1;
      if (remaining < 0 && newest.isNotEmpty) {
        // DesktopChatService 的 chat_<seq> 对应历史读取的排他上界。
        final first = newest.last['id'] as String;
        cursor = first.startsWith('chat_')
            ? int.tryParse(first.substring(5))
            : null;
        if (cursor == null ||
            cursor <= 0 ||
            (before != null && before > 0 && cursor >= before)) {
          throw LocalRpcError.invalidResult;
        }
        break;
      }
      newest.add(item);
    }
    return {
      ...result,
      'items': newest.reversed.toList(growable: false),
      'cursor': cursor,
    };
  }

  static int _bytes(Object? value) => utf8.encode(jsonEncode(value)).length;

  Future<RpcValues> _proposal(
    String persona,
    RpcValues message,
    Object id, {
    required bool present,
    required bool batches,
    required bool workFiles,
  }) async {
    if (message['role'] != 'assistant' ||
        !PartnerDesktopChatProtocol.validId(id)) {
      throw LocalRpcError.invalidResult;
    }
    final RpcValues plan;
    try {
      plan = await _request(_owner, 'companion.plan', {
        'personaId': persona,
        'planId': id,
      });
    } on LocalRpcError catch (error) {
      // 旧提案已移除、归属不符或缺少可核对的步骤。只保留消息位置，
      // 不回显原消息、提案编号或异常。整页读取和详情、确认仍各自严格校验。
      if (error != LocalRpcError.denied && error != LocalRpcError.failed) {
        rethrow;
      }
      return {'text': '暂时无法核对这份草稿，请回电脑查看。'};
    }
    final rawKind = plan['kind'];
    final title = plan['title'];
    final body = _displayBody(plan['body']);
    final start = plan['start'];
    if (plan['planId'] != id ||
        !PartnerDesktopChatProtocol.validText(title, limit: 256) ||
        !PartnerDesktopChatProtocol.validText(body) ||
        (plan.containsKey('start') &&
            (plan['kind'] != 'task' ||
                start is! String ||
                !validTodoStart(start)))) {
      throw LocalRpcError.invalidResult;
    }
    if (rawKind == 'collection') {
      return _collectionMessage(persona, message['id'] as String, plan);
    }
    final rawNote = rawKind == 'note';
    final noteDraft = rawNote
        ? _projectNotePlan(plan, committed: plan['status'] == 'committed')
        : null;
    if (rawNote && noteDraft == null) throw LocalRpcError.invalidResult;
    final String phoneBody = noteDraft?.body ?? (body as String);
    final (kind, committed) = switch (plan['kind']) {
      'task' => ('待办', '已记到电脑的待办中。'),
      'note' => ('笔记', '已保存到电脑的笔记中。'),
      'work' => ('交办', '电脑已接下这件事，请回电脑查看进度。'),
      'revise' => ('修改交办', '电脑已收到修改要求，请回电脑查看进度。'),
      _ => ('草稿', '请回电脑核对处理结果。'),
    };
    final messageId = message['id'] as String;
    final batch = _batchOf(plan);
    final access = _drafts;
    final personal = plan['kind'] == 'task' || plan['kind'] == 'note';
    final saved = plan['status'] == 'committed';
    final undone = plan['status'] == 'undone';
    if (personal &&
        (access != null || present || batch != null) &&
        (access == null ||
            access.sessionId.isEmpty ||
            !PartnerDesktopChatProtocol.permitsResult(
              access.scopes,
              plan['kind'],
            ))) {
      return {'text': '请回电脑查看$kind，或重新配对并允许读取$kind。'};
    }
    if (undone && batch == null) throw LocalRpcError.invalidResult;
    if (personal && (saved || undone)) {
      final targets = _targets(persona, messageId, plan, batch);
      if (batch != null) {
        // 只有同时支持两项能力的设备才收到整组卡片。撤销仍绑定整份预览。
        final cards = <RpcValues>[
          if (present && batches)
            for (final target in targets)
              {
                'kind': 'task',
                'key': target.key,
                'title': batch.items[target.index!]['title'],
                'start': ?batch.items[target.index!]['start'],
              },
        ];
        if (undone) {
          final count = (plan['removedIds'] as List).length;
          final kept = batch.items.length - count;
          return {
            'text': '已撤销 $count 项待办。${kept == 0 ? '' : '另有 $kept 项已变动，未撤销。'}',
            if (cards.isNotEmpty) 'results': cards,
          };
        }
        if (cards.isNotEmpty) {
          final count = cards.length;
          return {
            'text': '已新增 $count 项待办。',
            'results': cards,
            'draft': ?_projectDraft(persona, messageId, plan, batch),
          };
        }
      } else {
        final target = targets.firstOrNull;
        if (target != null && present) {
          return {
            'text': '$committed${planMaterialSummary(plan['materials'])}',
            'result': {
              'kind': plan['kind'],
              'key': target.key,
              'title': title,
              if (plan['kind'] == 'note') 'preview': presentPreview(phoneBody),
              'start': ?start,
            },
          };
        }
        if (access != null && target == null) {
          return {'text': '暂时无法核对保存结果，请回电脑查看。'};
        }
      }
    }
    final draft = _projectDraft(persona, messageId, plan, batch);
    if (draft != null) {
      // 旧版仍看到全部编号和正文，预览摘要绑定原顺序和每一项。
      if (!batches) {
        draft.remove('items');
        draft.remove('undoRemainingMs');
      }
      final record = plan['recordId'];
      final channel = _workChannel;
      return {
        'text': rawNote ? '请核对电脑上的笔记提案。' : '请核对电脑上的草稿。',
        'draft': draft,
        if (workFiles &&
            channel != null &&
            access != null &&
            saved &&
            (rawKind == 'work' || rawKind == 'revise') &&
            record is String &&
            record.length <= 128)
          'workFiles': PartnerResultOrigin.reference(
            channel,
            access.sessionId,
            record,
          ),
      };
    }
    if (rawNote && plan['status'] != 'committed') {
      return {
        'text': switch (plan['status']) {
          'pending' => '这份笔记提案需要回电脑核对并确认。',
          'confirming' => '电脑正在处理这份笔记，请回电脑查看结果。',
          'cancelled' => '已取消这份笔记草稿。',
          'failed' => '这份笔记未能保存，请回电脑核对原记录。',
          'unknown' => '这份笔记的结果尚未核实，请回电脑核对原记录。',
          _ => throw LocalRpcError.invalidResult,
        },
      };
    }
    final state = switch (plan['status']) {
      'pending' => '待确认。请回电脑核对内容并确认。',
      'confirming' => '电脑正在处理这次确认，请回电脑查看结果。',
      'cancelled' => '已取消这份草稿。',
      'committed' => committed,
      'failed' => '执行失败，请回电脑核对原记录。',
      'unknown' => '结果尚未核实，请回电脑核对原记录。',
      _ => throw LocalRpcError.invalidResult,
    };
    if (!rawNote && phoneBody != plan['body']) {
      // 不能用排版变化后的正文替代原稿授权。
      return {'text': '这份草稿含有换页符，请回电脑核对原文和处理结果。'};
    }
    return {
      'text': [
        '$kind「$title」',
        if (start != null) '时间 $start',
        phoneBody,
        state,
      ].join('\n'),
    };
  }

  // 同一组真实回执用于生成卡片和反查目标。只给手机不透明的凭据，不接受手机指定下标。
  Iterable<({String key, String record, int? index})> _targets(
    String persona,
    String message,
    RpcValues plan,
    TodoBatch? batch,
  ) sync* {
    final access = _drafts;
    if (access == null ||
        access.sessionId.isEmpty ||
        !PartnerDesktopChatProtocol.permitsResult(
          access.scopes,
          plan['kind'],
        ) ||
        PartnerDesktopDraft.sequence(message) == null ||
        !PartnerDesktopChatProtocol.validId(plan['planId']) ||
        !PartnerDesktopDraft.validState(plan['status'], plan['version']) ||
        (plan['status'] != 'committed' && plan['status'] != 'undone')) {
      return;
    }
    String key(String record, [int? index]) => sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'present-v1',
              access.sessionId,
              persona,
              message,
              plan['planId'],
              plan['kind'],
              record,
              ?index,
            ]),
          ),
        )
        .toString();

    if (batch == null) {
      final record = plan['recordId'];
      if (plan['status'] != 'committed' ||
          record is! String ||
          !PartnerDesktopChatProtocol.validId(record) ||
          (plan['kind'] == 'task' && !_taskId(record)) ||
          !{
            'planId',
            'kind',
            'status',
            'version',
            'recordId',
            'title',
            'body',
            if (plan['kind'] == 'task') 'start',
            'materials',
          }.containsAll(plan.keys) ||
          !planMaterialsAllowed(plan)) {
        return;
      }
      yield (key: key(record), record: record, index: null);
      return;
    }
    final ids = (plan['recordIds'] as List).cast<String>();
    final removed = plan['removedIds'] as List?;
    for (final (index, record) in ids.indexed) {
      if (removed?.contains(record) == true) continue;
      yield (key: key(record, index), record: record, index: index);
    }
  }

  Future<RpcValues> _detail(
    String persona,
    String method,
    RpcValues params,
  ) async {
    final kind = method == PartnerDesktopChatProtocol.taskMethod
        ? 'task'
        : 'note';
    final message = params['messageId'];
    final seq = PartnerDesktopDraft.sequence(message);
    final key = params['key'];
    final access = _drafts;
    if (access == null ||
        access.sessionId.isEmpty ||
        !PartnerDesktopChatProtocol.permitsResult(access.scopes, kind)) {
      throw LocalRpcError.forbidden;
    }
    if (params.length != 3 ||
        message is! String ||
        seq == null ||
        !PartnerDesktopDraft.validPreview(key)) {
      throw LocalRpcError.invalidParams;
    }
    // Lookup always starts with the assistant message. Never accept a phone
    // supplied plan, task, note or file identifier, even on replay.
    final original = await _original(persona, message, seq);
    final id = original['planId'];
    if (!PartnerDesktopChatProtocol.validId(id)) throw LocalRpcError.denied;
    final request = {'personaId': persona, 'planId': id};
    final plan = await _request(_owner, 'companion.plan', request);
    if (plan['planId'] != id || plan['kind'] != kind) {
      throw LocalRpcError.denied;
    }
    final target = _targets(
      persona,
      message,
      plan,
      _batchOf(plan),
    ).where((item) => item.key == key).firstOrNull;
    if (target == null) throw LocalRpcError.denied;
    final result = await _request(_owner, 'companion.plan', {
      ...request,
      'readResult': true,
      'itemIndex': ?target.index,
    });
    if (result['planId'] != id ||
        result['kind'] != kind ||
        result['recordId'] != target.record ||
        result['itemIndex'] != target.index ||
        (result.containsKey('itemIndex') && result['itemIndex'] is! int) ||
        result['found'] is! bool) {
      throw LocalRpcError.invalidResult;
    }
    final found = result['found'] as bool;
    final body = found
        ? kind == 'note'
              ? desktopNoteDisplayBody(plan, result['body'])
              : _displayBody(result['body'])
        : null;
    if (found && body == null) throw LocalRpcError.invalidResult;
    return {
      'messageId': message,
      'key': key,
      'kind': kind,
      'found': found,
      if (found) ...{
        'title': result['title'],
        'body': body!,
        if (kind == 'task') ...{
          'start': ?result['start'],
          'parent': ?result['parent'],
          'done': result['done'],
        },
      },
    };
  }

  Future<RpcValues> _original(String persona, String message, int seq) async {
    final page = await _request(_owner, 'chat.read', {
      'personaId': persona,
      'chatId': 'main',
      'cursor': seq + 1,
      'limit': 1,
    });
    if (!PartnerDesktopChatProtocol.validHeader(page, seq + 1)) {
      throw LocalRpcError.invalidResult;
    }
    final rows = page['items'] as List;
    if (rows.length != 1 || rows.single is! RpcValues) {
      throw LocalRpcError.denied;
    }
    final original = _displayMessage(rows.single as RpcValues);
    if (!PartnerDesktopChatProtocol.validItem(original) ||
        original['id'] != message ||
        original['role'] != 'assistant') {
      throw LocalRpcError.denied;
    }
    return {...original, 'chatVersion': page['version']};
  }

  // Only a complete, validated inbox batch can become a phone decision.
  // Never forward business row ids or accept a replacement list on decide.
  TodoBatch? _batchOf(RpcValues plan) {
    if (!plan.containsKey('items')) return null;
    final TodoBatch batch;
    try {
      batch = TodoBatch.parse(plan['items']);
    } on FormatException {
      throw LocalRpcError.invalidResult;
    }
    final ids = plan['recordIds'];
    final removed = plan['removedIds'];
    final undone = plan['status'] == 'undone';
    final saved = undone || plan['status'] == 'committed';
    if (plan['kind'] != 'task' ||
        !PartnerDesktopDraft.validState(plan['status'], plan['version']) ||
        plan['title'] != batch.title ||
        plan['body'] != batch.body ||
        !{
          'planId',
          'kind',
          'title',
          'body',
          'status',
          'version',
          'items',
          if (saved) 'recordIds',
          if (undone) 'removedIds' else if (saved) 'undoUntil',
        }.containsAll(plan.keys) ||
        (saved &&
            (ids is! List ||
                ids.length != batch.items.length ||
                ids.toSet().length != ids.length ||
                ids.any((id) => id is! String || !_taskId(id)))) ||
        (saved && !undone && plan['undoUntil'] is! int) ||
        (undone &&
            (removed is! List ||
                removed.toSet().length != removed.length ||
                ids is! List ||
                !ids.toSet().containsAll(removed)))) {
      throw LocalRpcError.invalidResult;
    }
    return batch;
  }

  /// companion.plan 已核实本人主对话、单步冻结稿、内容摘要及执行记录。
  /// 在这里进一步收窄到手机可以作决定的子集。新增字段默认只能回电脑核对。
  RpcValues? _projectDraft(
    String persona,
    String messageId,
    RpcValues plan,
    TodoBatch? batch,
  ) {
    final access = _drafts;
    final kind = plan['kind'];
    final isNote = kind == 'note';
    final isCollection = kind == 'collection';
    final hasMaterials = isNote || isCollection;
    final status = plan['status'];
    final target = plan['workId'];
    final revision = plan['workVersion'];
    final materialKeys = {
      'planId',
      'kind',
      'title',
      'body',
      'status',
      'version',
      'materials',
      'collectionSlots',
      if (status == 'committed') 'collectionReadings',
      if (status == 'committed') 'recordId',
    };
    if (access == null ||
        access.sessionId.isEmpty ||
        !PartnerLinkScopes.canDecide(access.scopes, kind) ||
        PartnerDesktopDraft.sequence(messageId) == null ||
        !PartnerDesktopDraft.validState(status, plan['version']) ||
        !PartnerDesktopChatProtocol.validId(plan['planId']) ||
        !PartnerDesktopChatProtocol.validText(plan['title'], limit: 256) ||
        (!hasMaterials &&
            !PartnerDesktopChatProtocol.validText(plan['body'])) ||
        (batch == null && status == 'undone') ||
        (isCollection && !materialKeys.containsAll(plan.keys)) ||
        (isCollection &&
            status != 'committed' &&
            plan.containsKey('recordId')) ||
        (batch == null &&
            !isCollection &&
            !{
              'planId',
              'kind',
              'title',
              'body',
              'status',
              'version',
              if (status == 'committed') 'recordId',
              if (kind == 'task') 'start',
              if (kind == 'revise') ...{'workId', 'workVersion'},
              if (hasMaterials) 'materials',
            }.containsAll(plan.keys)) ||
        (batch == null &&
            status == 'committed' &&
            (!PartnerDesktopChatProtocol.validId(plan['recordId']) ||
                (kind == 'revise' && plan['recordId'] != target))) ||
        (kind == 'revise' &&
            (!PartnerDesktopChatProtocol.validId(target) ||
                revision is! int ||
                revision < 1))) {
      return null;
    }
    final noteDraft = hasMaterials
        ? _projectNotePlan(plan, committed: status == 'committed')
        : null;
    if (hasMaterials && noteDraft == null) {
      return null;
    }
    final collectionSlots = isCollection
        ? PartnerDesktopDraft.parseCollectionSlots(
            plan['collectionSlots'],
            count: noteDraft!.materials.length,
          )
        : null;
    if (isCollection && collectionSlots == null) return null;
    final undoRemainingMs = status == 'committed' && batch != null
        ? _undoRemainingMs(plan)
        : null;
    final start = plan['start'];
    if (plan.containsKey('start') &&
        (start is! String || !validTodoStart(start))) {
      return null;
    }
    // 固定为本机合同的批准前版本，终态也可与当初看到的那份预览核对。
    // 改稿的原事及其版本参与摘要，不把内部编号传到手机。
    final String previewId;
    if (hasMaterials) {
      final draft = noteDraft!;
      previewId = partnerNoteDraftDigest(
        collection: isCollection,
        sessionId: access.sessionId,
        persona: persona,
        messageId: messageId,
        planId: plan['planId'],
        title: plan['title'],
        rawBody: plan['body'],
        visibleBody: draft.body,
        materials: draft.materials,
        binding: draft.binding,
      );
    } else {
      previewId = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                'desktop-draft-v1',
                access.sessionId,
                persona,
                'main',
                messageId,
                plan['planId'],
                1,
                kind,
                plan['title'],
                plan['body'],
                start,
                target,
                revision,
                if (batch != null) batch.items,
              ]),
            ),
          )
          .toString();
    }
    return {
      'planId': plan['planId'],
      'previewId': previewId,
      'kind': kind,
      'title': plan['title'],
      'body': hasMaterials ? noteDraft!.body : plan['body'],
      'start': ?start,
      'version': plan['version'],
      'status': status,
      if (batch != null) 'items': batch.items,
      if (isCollection && status == 'committed')
        'added': [
          for (final m in (plan['materials'] as List).cast<RpcValues>())
            m['result'] == 'saved',
        ],
      if (hasMaterials && noteDraft!.materials.isNotEmpty)
        'materials': [
          for (final (index, material) in noteDraft.materials.indexed)
            {
              ...material.toWire(),
              if (collectionSlots != null) 'slot': collectionSlots[index],
            },
        ],
      if (status == 'undone') 'removed': (plan['removedIds'] as List).length,
      'undoRemainingMs': ?undoRemainingMs,
    };
  }

  int? _undoRemainingMs(RpcValues plan) {
    final undoUntil = plan['undoUntil'];
    if (undoUntil is! int) return null;
    final current = _clock().toUtc().millisecondsSinceEpoch;
    final left = undoUntil - current;
    if (left <= 0) return 0;
    return left > PartnerDesktopDraft.maxUndoRemainingMs
        ? PartnerDesktopDraft.maxUndoRemainingMs
        : left;
  }
}
