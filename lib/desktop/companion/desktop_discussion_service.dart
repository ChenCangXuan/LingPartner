import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:yaml/yaml.dart';

import '../../core/work/work_types.dart';
import '../../data/db/databases.dart';
import '../../data/db/work_index.dart';
import '../../data/session_history_store.dart';
import '../../features/leads/application/lead_dialogue_service.dart';
import '../../features/leads/data/lead_domain_schema.dart';
import '../../features/leads/data/lead_ownership_store.dart';
import '../../features/leads/data/partner_lead_registry.dart';
import '../../features/leads/domain/lead_models.dart';
import '../../router/model_client.dart';
import '../../router/session_entry_json.dart';
import '../../router/session_window.dart';
import '../background_entry.dart';
import '../desktop_work_rpc.dart' show DesktopWork;
import '../discussion/desktop_discussion.dart';
import '../local_rpc.dart';
import '../storage_root.dart';
import '../windows_named_pipe.dart';
import 'desktop_agent_tools.dart';
import 'desktop_assignment.dart';
import 'desktop_delivery.dart';
import 'desktop_model.dart';
import 'desktop_result_reader.dart';
import 'desktop_results_files.dart';
import 'desktop_turn.dart' show loadDesktopAsset;

part 'desktop_discussion_history.dart';

typedef _Mode = DesktopDiscussionMode;
typedef _Question = DesktopDiscussionRequest;

final _identifier = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

String _id(Object? value) {
  if (value is! String || !_identifier.hasMatch(value)) {
    throw LocalRpcError.invalidParams;
  }
  return value;
}

List<String> _ids(Object? value, {int limit = 64}) {
  if (value is! List || value.length > limit) throw LocalRpcError.invalidParams;
  final ids = value.map(_id).toList();
  if (ids.toSet().length != ids.length) throw LocalRpcError.invalidParams;
  return List.unmodifiable(ids);
}

class _Turn {
  _Turn(this.question, this.operation, this.version);
  final _Question question;
  final String operation;
  final int version;
  String? get peer =>
      question.mode == _Mode.group ? null : question.recipientIds.single;
  late final String fingerprint = _digest([
    version,
    question.workId,
    question.mode.name,
    question.memberIds,
    question.recipientIds,
    question.topic,
    question.text,
    question.materialIds,
  ]);

  factory _Turn.parse(String work, RpcValues p) {
    const keys = {
      'workId',
      'mode',
      'topic',
      'text',
      'memberIds',
      'recipientIds',
      'materialIds',
      'operationId',
      'expectedVersion',
    };
    final version = p['expectedVersion'];
    final topic = p['topic'];
    final text = p['text'];
    if (!keys.containsAll(p.keys) ||
        version is! int ||
        version < 0 ||
        topic is! String ||
        topic.trim().isEmpty ||
        topic.length > 512 ||
        text is! String ||
        text.trim().isEmpty ||
        text.length > 8000) {
      throw LocalRpcError.invalidParams;
    }
    final mode = _Mode.values.firstWhere(
      (m) => m.name == p['mode'],
      orElse: () => throw LocalRpcError.invalidParams,
    );
    final members = _ids(p['memberIds']);
    final recipients = _ids(p['recipientIds']);
    final materials = _ids(p['materialIds'], limit: 8);
    if (recipients.isEmpty ||
        !members.toSet().containsAll(recipients) ||
        (mode == _Mode.group && members.length != recipients.length) ||
        (mode != _Mode.group && recipients.length != 1) ||
        (mode == _Mode.private && members.length != 1) ||
        materials.any(
          (id) => !RegExp(r'^file_[0-9]+_[a-f0-9]{64}$').hasMatch(id),
        )) {
      throw LocalRpcError.invalidParams;
    }
    return _Turn(
      (
        workId: work,
        mode: mode,
        topic: topic,
        text: text,
        memberIds: members,
        recipientIds: recipients,
        materialIds: materials,
      ),
      _id(p['operationId']),
      version,
    );
  }
}

/// 每个已打开的桌面资料库共用一个实例。窗口断开不取消已经受理的提问。
final class DesktopDiscussionService {
  DesktopDiscussionService({
    required DesktopStorage storage,
    required DesktopLeads leads,
    required this._assignment,
    required this._delivery,
    this._checkReply,
    this._agentTools,
    Future<RouterModelClient?> Function()? client,
    this._assets = loadDesktopAsset,
  }) : _storage = storage,
       _vault = storage.vaultId,
       _leads = leads,
       _client =
           client ?? DesktopModelAccess.forChannel(storage.channel).client,
       _history = _DiscussionHistory(leads.database, leads.scope),
       _roster = PartnerLeadRegistry(leads.database),
       _owners = LeadOwnershipStore(leads.database, leads.scope) {
    if (leads.scope !=
        DesktopLeads.scopeFor(channel: storage.channel, user: storage.userId)) {
      throw LocalRpcError.denied;
    }
  }

  final DesktopStorage _storage;
  final String _vault;
  final DesktopLeads _leads;
  final DesktopAssignment _assignment;
  final DesktopDelivery _delivery;
  final Future<String> Function(String workId, String leadId)? _checkReply;
  final Future<RouterModelClient?> Function() _client;
  final Future<String> Function(String) _assets;
  final Future<DesktopAgentTools?> Function(String workId)? _agentTools;
  final _DiscussionHistory _history;
  final PartnerLeadRegistry _roster;
  final LeadOwnershipStore _owners;
  final _jobs = <String, ({String work, Future<void> done})>{};
  Future<void> _access = Future.value();
  bool _closed = false;
  bool get busy => _jobs.isNotEmpty;

  // 仅串行受理和分页，不让模型、原件读取或重试占用本机请求。
  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (_closed || _vault != _storage.vaultId) throw LocalRpcError.unavailable;
    if (caller.user != _storage.userId || caller.channel != _storage.channel) {
      throw LocalRpcError.denied;
    }
    if (method != 'discussion.read' && method != 'discussion.send') {
      throw LocalRpcError.forbidden;
    }
    final id = _id(params['workId']);
    final turn = method == 'discussion.send' ? _Turn.parse(id, params) : null;
    final request = Map<String, Object?>.of(params);
    final task = _access.then((_) async {
      if (turn != null) return _accept(turn);
      final work = await _work(id);
      return _history.read(id, work.version, request, {
        for (final job in _jobs.entries)
          if (job.value.work == id) job.key,
      });
    });
    _access = task.then<void>((_) {}, onError: (Object _) {});
    try {
      return await task;
    } on LocalRpcError {
      rethrow;
    } on Object {
      throw LocalRpcError.failed;
    }
  }

  Future<WorkState> _work(String id) async {
    if (_storage.vaultId != _vault) throw LocalRpcError.unavailable;
    final scope = (
      account: _leads.scope.account,
      persona: _leads.scope.persona,
    );
    final work = await WorkIndex(
      _leads.database,
      scope,
    ).read((scope: scope, workId: id));
    if (work == null || work.ownerId != DesktopWork.ownerId) {
      throw LocalRpcError.denied;
    }
    return work;
  }

  Future<Lead> _speaker(_Turn turn, WorkState work) async {
    final q = turn.question;
    final owner = work.leadId;
    if (work.version != turn.version) throw LocalRpcError.conflict;
    if (work.stage == WorkStage.cancelled ||
        work.pendingTransfer != null ||
        work.progress.frozen ||
        work.itemLeadIds[q.workId] != owner ||
        (owner != null && work.acceptedRev != work.current.rev) ||
        await _owners.fenceFor(q.workId, work.ownerGeneration) == true) {
      throw LocalRpcError.denied;
    }
    final roster = {
      for (final lead in await _roster.listLeads(_leads.scope))
        if (lead.status == LeadStatus.active) lead.id: lead,
    };
    final speaker = turn.peer ?? owner;
    if (speaker == null ||
        !q.recipientIds.contains(speaker) ||
        !q.memberIds.every(roster.containsKey)) {
      throw LocalRpcError.denied;
    }
    return roster[speaker]!;
  }

  Future<RpcValues> _accept(_Turn turn) async {
    final id = turn.question.workId;
    final accepted = await _storage.write(
      () => _leads.database.transaction(() async {
        final work = await _work(id);
        if (await _history.duplicate(turn)) return null;
        if (_jobs.length >= 8) throw LocalRpcError.busy;
        final lead = await _speaker(turn, work);
        final seq = await _history.accept(turn, lead);
        return (seq: seq, lead: lead);
      }),
    );
    if (accepted != null) {
      final job = Future<void>(() => _answer(turn, accepted.seq, accepted.lead))
          .whenComplete(() => _jobs.remove(turn.operation));
      _jobs[turn.operation] = (work: id, done: job);
    }
    return {
      'accepted': true,
      'operationId': turn.operation,
      'receiptId': turn.operation,
      'version': turn.version,
    };
  }

  Future<WorkState> _check(_Turn turn, Lead speaker) async {
    final work = await _work(turn.question.workId);
    final current = await _speaker(turn, work);
    if (current.id != speaker.id ||
        current.mandateRev != speaker.mandateRev ||
        current.name != speaker.name) {
      throw LocalRpcError.conflict;
    }
    return work;
  }

  // 独立的读取器不会挤掉成果窗口的选择。原件和职责资料都只在本轮内存里。
  Future<List<RpcValues>> _materials(
    _Question q,
    ModelCancellation stop,
  ) async {
    if (q.materialIds.isEmpty) return const [];
    final reader = DesktopResultReader(_delivery);
    final files = await DesktopResultFile.list(q.workId, reader.handle);
    final selected = <RpcValues>[];
    var remaining = 24000;
    for (final id in q.materialIds) {
      final file = files.firstWhere(
        (file) => file.id == id,
        orElse: () => throw LocalRpcError.conflict,
      );
      final body = await file.preview(active: () => !stop.isCancelled);
      remaining -= body.length;
      if (remaining < 0 || body.trim().isEmpty) throw LocalRpcError.tooLarge;
      selected.add({'名称': file.name, '正文': body});
    }
    return selected;
  }

  Future<String> _generate(
    _Turn turn,
    Lead speaker,
    ModelCancellation stop,
  ) async {
    final q = turn.question;
    final model = await _client();
    if (model == null) throw const _Failure('请先在设置里连接对话模型。');
    final yaml = loadYaml(
      await _assets('assets/prompts_src/business/desktop_discussion.yaml'),
    );
    final instructions = yaml is YamlMap ? yaml['content'] : null;
    if (instructions is! String || instructions.trim().isEmpty) {
      throw const _Failure('没能读取讨论设置，请检查安装文件。');
    }
    final work = await _check(turn, speaker);
    final materials = await _materials(q, stop);
    // 交办资料的受众是主办本人。群发或另请他人时，不能借用主办的历史交代。
    // 只读检查私聊由本件真实回执提供依据，不加入其他交办的原话。
    final context =
        !q.workId.startsWith('inspect_') &&
            q.mode != _Mode.group &&
            speaker.id == work.leadId
        ? await _assignment.context(q.workId)
        : '';
    final result = q.mode == _Mode.private && speaker.id == work.leadId
        ? await _checkReply?.call(q.workId, speaker.id) ?? ''
        : '';
    await _check(turn, speaker);
    if (stop.isCancelled) throw LocalRpcError.unavailable;
    final messages = <ModelMessage>[
      ModelMessage.system(instructions),
      if (context.isNotEmpty) ModelMessage.user(context),
      if (result.isNotEmpty) ModelMessage.user(result),
      ModelMessage.user(
        jsonEncode({
          '范围': switch (q.mode) {
            _Mode.private => '私聊',
            _Mode.directed => '群内定向',
            _Mode.group => '全群',
          },
          '答复人': speaker.name,
          '职责': speaker.mandate,
          if (speaker.exclusions.isNotEmpty) '职责以外': speaker.exclusions,
          '议题': q.topic,
          if (materials.isNotEmpty) '材料': materials,
          '本轮问题': q.text,
        }),
      ),
    ];
    final tools = await _agentTools?.call(q.workId);
    final ModelResponse response;
    if (tools == null) {
      response = await model.complete(
        ModelRequest(cancellation: stop, messages: messages),
      );
    } else {
      // 讨论只核查本件授权工作区：工具视图只读，写动作明确失败而不是静默跳过。
      try {
        final run = await runDesktopAgentLoop(
          model: model,
          messages: messages,
          tools: tools.readOnlyView(),
          guard: () async {
            await _check(turn, speaker);
          },
          cancellation: stop,
        );
        response = ModelResponse(
          content: run.text + desktopToolEvidence(run.traces),
          finishReason: 'stop',
        );
      } on DesktopToolFailure catch (error) {
        throw _Failure(error.message);
      }
    }
    final text = response.content.trim();
    if (response.interrupted ||
        response.wantsTools ||
        text.isEmpty ||
        (response.finishReason != null && response.finishReason != 'stop') ||
        text.length > 8000) {
      throw const _Failure('没有收到完整答复，请稍后再问。');
    }
    return text;
  }

  Future<void> _answer(_Turn turn, int seq, Lead speaker) async {
    final stop = ModelCancellation();
    String? text;
    String? error;
    try {
      text = await _generate(
        turn,
        speaker,
        stop,
      ).timeout(const Duration(minutes: 2));
    } on TimeoutException {
      stop.cancel();
      error = '等待答复超时，请稍后再问。';
    } on _Failure catch (e) {
      error = e.message;
    } on DesktopResultIssue {
      error = '所选材料已变化或无法读取，请重新选择。';
    } on LocalRpcError catch (failure) {
      error = failure == LocalRpcError.tooLarge
          ? '所选材料过长或没有正文，请重新选择。'
          : '工作、成员或所选材料已变化或不可用，请核对后再问。';
    } on Object {
      error = '这次没能收到答复，请稍后再问。';
    }
    try {
      await _storage.write(
        () => _leads.database.transaction(() async {
          if (text != null) {
            try {
              await _check(turn, speaker);
            } on LocalRpcError {
              text = null;
              error = '工作或负责人已变化，这次答复已停止。';
            }
          }
          await _history.settle(turn, seq, speaker, text, error);
        }),
      );
    } on Object {
      // 写入失败或后台被终止时，读端将无活动任务的未完成记录标为中断。
    }
  }

  Future<void> close() async {
    _closed = true;
    await _access;
    await Future.wait(_jobs.values.map((job) => job.done).toList());
  }
}

class _Failure implements Exception {
  const _Failure(this.message);
  final String message;
}
