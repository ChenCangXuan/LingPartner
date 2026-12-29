/// 长期往来的稳定私聊地址、消息幂等、引用分开保存与执行代次切换。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../data/db/databases.dart';
import '../data/lead_consultation_store.dart';
import '../data/lead_dialogue_store.dart';
import '../data/lead_domain_schema.dart';
import '../domain/lead_dialogue_models.dart';
import '../domain/lead_models.dart';

final class LeadDialogueService {
  LeadDialogueService(
    PartnerDatabase database,
    LeadScope scope, {
    DateTime Function()? clock,
  }) : _database = database,
       _scope = scope,
       _clock = clock ?? DateTime.now,
       _store = LeadDialogueStore(database, scope),
       _consultations = LeadConsultationStore(database, scope);

  final PartnerDatabase _database;
  final LeadScope _scope;
  final DateTime Function() _clock;
  final LeadDialogueStore _store;
  final LeadConsultationStore _consultations;
  Future<void>? _schemaReady;

  Future<void> _ensureSchema() async {
    final Future<void>? existing = _schemaReady;
    if (existing != null) {
      await existing;
      return;
    }
    final Future<void> pending = LeadDomainSchema.ensure(_database);
    _schemaReady = pending;
    try {
      await pending;
    } on Object {
      _schemaReady = null;
      rethrow;
    }
  }

  static String _digest(String seed) =>
      sha256.convert(utf8.encode(seed)).toString().substring(0, 32);

  /// 同一账户、伙伴与负责人身份只有一个直接往来地址；改名不改地址。
  String directDialogueId(String leadId) =>
      'dlg-${_digest('lead|${_scope.account}|${_scope.persona}|$leadId')}';

  String groupDialogueId(String groupRef) =>
      'dlg-${_digest('group|${_scope.account}|${_scope.persona}|$groupRef')}';

  String partnerDialogueId() =>
      'dlg-${_digest('partner|${_scope.account}|${_scope.persona}')}';

  Future<Dialogue?> ensureDirectDialogue(String leadId, {DateTime? now}) async {
    if (leadId.trim().isEmpty) return null;
    await _ensureSchema();
    final String clean = leadId.trim();
    return _store.ensureDialogue(
      dialogueId: directDialogueId(clean),
      kind: DialogueKind.lead,
      leadId: clean,
      addressKey: 'lead|$clean',
      participants: <String>[clean],
      now: now ?? _clock(),
    );
  }

  Future<Dialogue?> ensureGroupDialogue(
    String groupRef, {
    Iterable<String> participants = const <String>[],
    DateTime? now,
  }) async {
    if (groupRef.trim().isEmpty) return null;
    await _ensureSchema();
    final String clean = groupRef.trim();
    return _store.ensureDialogue(
      dialogueId: groupDialogueId(clean),
      kind: DialogueKind.group,
      leadId: clean,
      addressKey: 'group|$clean',
      participants: participants.toList(growable: false),
      now: now ?? _clock(),
    );
  }

  Future<Dialogue?> ensurePartnerDialogue({DateTime? now}) async {
    await _ensureSchema();
    return _store.ensureDialogue(
      dialogueId: partnerDialogueId(),
      kind: DialogueKind.partner,
      addressKey: 'partner',
      participants: const <String>[],
      now: now ?? _clock(),
    );
  }

  /// 发送一条消息；同一对话内按源消息号幂等，重发返回原引用与序号。
  Future<DialoguePostResult> postMessage({
    String? leadId,
    String? groupRef,
    bool partner = false,
    required String clientMessageId,
    required String origin,
    required String bodyRef,
    String? quoteRef,
    String? workRef,
    DateTime? now,
  }) async {
    final String cleanClientId = clientMessageId.trim();
    final String cleanBodyRef = bodyRef.trim();
    if (cleanClientId.isEmpty ||
        cleanClientId.length > 200 ||
        cleanBodyRef.isEmpty ||
        origin.trim().isEmpty) {
      return const DialoguePostResult(
        dialogueId: '',
        messageRef: '',
        seq: 0,
        duplicate: false,
        conflict: true,
      );
    }
    await _ensureSchema();
    final Dialogue? dialogue = partner
        ? await ensurePartnerDialogue(now: now)
        : groupRef != null && groupRef.trim().isNotEmpty
        ? await ensureGroupDialogue(groupRef, now: now)
        : leadId != null && leadId.trim().isNotEmpty
        ? await ensureDirectDialogue(leadId, now: now)
        : null;
    if (dialogue == null) {
      return const DialoguePostResult(
        dialogueId: '',
        messageRef: '',
        seq: 0,
        duplicate: false,
        conflict: true,
      );
    }
    final DateTime stamp = (now ?? _clock()).toUtc();
    return _database.transaction(() async {
      final DialogueMessage? existing = await _store.readMessage(
        dialogue.dialogueId,
        cleanClientId,
      );
      if (existing != null) {
        final bool sameContent =
            existing.bodyRef == cleanBodyRef &&
            existing.origin == origin.trim() &&
            existing.quoteRef == quoteRef &&
            existing.workRef == workRef;
        return DialoguePostResult(
          dialogueId: dialogue.dialogueId,
          messageRef: existing.messageRef,
          seq: existing.seq,
          duplicate: sameContent,
          conflict: !sameContent,
          message: existing,
        );
      }
      final int seq = await _store.nextSequence(dialogue.dialogueId);
      final String messageRef =
          'msg-${_digest('${dialogue.dialogueId}|$cleanClientId|$cleanBodyRef')}';
      final DialogueMessage message = DialogueMessage(
        dialogueId: dialogue.dialogueId,
        clientMessageId: cleanClientId,
        messageRef: messageRef,
        seq: seq,
        origin: origin.trim(),
        bodyRef: cleanBodyRef,
        quoteRef: quoteRef,
        workRef: workRef,
        createdAt: stamp,
      );
      await _store.insertMessage(message);
      return DialoguePostResult(
        dialogueId: dialogue.dialogueId,
        messageRef: messageRef,
        seq: seq,
        duplicate: false,
        conflict: false,
        message: message,
      );
    });
  }

  Future<DialogueThread?> readDirectThread(String leadId) async {
    await _ensureSchema();
    final Dialogue? dialogue = await _store.dialogueForLead(leadId);
    if (dialogue == null) return null;
    return DialogueThread(
      dialogue: dialogue,
      messages: await _store.readMessages(dialogue.dialogueId),
    );
  }

  Future<DialogueThread?> readGroupThread(String groupRef) async {
    await _ensureSchema();
    final Dialogue? dialogue = await _store.readDialogue(
      groupDialogueId(groupRef),
    );
    if (dialogue == null) return null;
    return DialogueThread(
      dialogue: dialogue,
      messages: await _store.readMessages(dialogue.dialogueId),
    );
  }

  Future<DialogueThread?> readPartnerThread() async {
    await _ensureSchema();
    final Dialogue? dialogue = await _store.readDialogue(partnerDialogueId());
    if (dialogue == null) return null;
    return DialogueThread(
      dialogue: dialogue,
      messages: await _store.readMessages(dialogue.dialogueId),
    );
  }

  Future<int> countDirectDialoguesForLead(String leadId) async {
    await _ensureSchema();
    return _store.countDirectDialoguesForLead(leadId);
  }

  Future<List<DialogueMessage>> messagesReferencingWork(String workId) async {
    await _ensureSchema();
    return _store.messagesReferencingWork(workId);
  }

  /// 初始绑定一个执行代次；同一工具且上下文可用时复用原线程。
  Future<RebindResult> bindExecution({
    required String workId,
    String partId = 'main',
    required String tool,
    required String sessionRef,
    String cursor = '',
    String checkpointRef = '',
    DateTime? now,
  }) async {
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final ExecutionBinding? latest = await _store.latestBinding(workId, partId);
    if (latest != null && latest.tool == tool && latest.state == 'active') {
      return RebindResult(
        binding: latest,
        previousGeneration: latest.executionGeneration,
        changed: false,
        carriedOpenRequests: 0,
      );
    }
    final int generation = (latest?.executionGeneration ?? 0) + 1;
    if (latest != null) {
      await _store.supersedeBinding(
        workId,
        partId,
        latest.executionGeneration,
        stamp,
      );
    }
    final ExecutionBinding binding = ExecutionBinding(
      workId: workId,
      partId: partId,
      executionGeneration: generation,
      tool: tool,
      sessionRef: sessionRef,
      cursor: cursor,
      checkpointRef: checkpointRef,
      state: 'active',
      createdAt: stamp,
      updatedAt: stamp,
    );
    await _store.insertBinding(binding);
    final int carried = await _consultations.carryOpenToGeneration(
      workId,
      partId == 'main' ? null : partId,
      generation,
      stamp,
    );
    return RebindResult(
      binding: binding,
      previousGeneration: latest?.executionGeneration ?? 0,
      changed: true,
      carriedOpenRequests: carried,
    );
  }

  /// 切换执行工具只递增代次；旧绑定与 checkpoint 保留，未结问询随当前代次。
  Future<RebindResult> rebind({
    required String workId,
    String partId = 'main',
    required String fromTool,
    required String toTool,
    required String sessionRef,
    String cursor = '',
    String checkpointRef = '',
    bool contextAvailable = true,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final ExecutionBinding? latest = await _store.latestBinding(workId, partId);
    if (latest != null &&
        latest.tool == toTool &&
        fromTool == toTool &&
        contextAvailable &&
        latest.state == 'active') {
      return RebindResult(
        binding: latest,
        previousGeneration: latest.executionGeneration,
        changed: false,
        carriedOpenRequests: 0,
      );
    }
    final int previous = latest?.executionGeneration ?? 0;
    if (latest != null) {
      await _store.supersedeBinding(workId, partId, previous, stamp);
    }
    final int generation = previous + 1;
    final ExecutionBinding binding = ExecutionBinding(
      workId: workId,
      partId: partId,
      executionGeneration: generation,
      tool: toTool,
      sessionRef: sessionRef,
      cursor: cursor,
      checkpointRef: checkpointRef,
      state: 'active',
      createdAt: stamp,
      updatedAt: stamp,
    );
    await _store.insertBinding(binding);
    final int carried = await _consultations.carryOpenToGeneration(
      workId,
      partId == 'main' ? null : partId,
      generation,
      stamp,
    );
    return RebindResult(
      binding: binding,
      previousGeneration: previous,
      changed: true,
      carriedOpenRequests: carried,
    );
  }

  Future<ExecutionBinding?> currentBinding(
    String workId, {
    String partId = 'main',
  }) async {
    await _ensureSchema();
    return _store.latestBinding(workId, partId);
  }

  Future<List<ExecutionBinding>> bindingHistory(String workId) async {
    await _ensureSchema();
    return _store.bindingsFor(workId);
  }

  /// 旧窗口关闭只结束界面视图，不删除历史消息、绑定或未结问询。
  Future<bool> closeView() async {
    await _ensureSchema();
    return true;
  }
}
