import 'dart:async';
import 'dart:convert';

import '../../remote/partner_link/partner_results.dart';
import '../../core/partner/persona_keys.dart';
import '../../router/model_client.dart';
import '../background_entry.dart';
import '../desktop_notes.dart';
import 'desktop_samples.dart';
import '../desktop_account.dart';
import '../executors/work_tool_port.dart' show WorkToolFailure;
import 'desktop_phone_enrollment.dart';
import 'desktop_office_assistance.dart';
import 'desktop_office_service.dart';
import 'desktop_office_dsh_resolver.dart';
import 'desktop_tool_policy.dart';
import 'workspace_lead_service.dart';
import 'desktop_flow_mailbox.dart';
import '../desktop_work_rpc.dart';
import '../local_rpc.dart';
import '../personal/desktop_task_rpc.dart';
import '../storage_root.dart';
import '../workspaces/desktop_workspace_service.dart';
import 'desktop_agent_tools.dart';
import 'desktop_assignment.dart';
import 'desktop_checks.dart';
import '../../data/memory/persona_settings_store.dart';
import '../../data/sync/personal_replica.dart';
import '../../data/sync/personal_documents.dart';
import '../../data/memory/memory_path_jail.dart';
import 'desktop_agenda.dart';
import 'desktop_author.dart';
import 'desktop_manuscript_review.dart';
import 'desktop_chat_service.dart';
import 'desktop_local_chat_upload.dart';
import 'desktop_memory.dart';
import 'desktop_delivery.dart';
import 'desktop_runs.dart';
import 'desktop_practice.dart';
import 'desktop_selected_delivery.dart';
import 'desktop_discussion_service.dart';
import 'desktop_model.dart';
import '../../remote/partner_link/partner_device_exchange.dart';
import '../../remote/partner_link/partner_work_preview.dart';
import 'desktop_phone_actions.dart';
import 'desktop_diagnostics_store.dart';
import 'desktop_peer.dart';
import '../../remote/partner_link/partner_link_base.dart'
    show PartnerLinkScopes;
import 'desktop_plans.dart';
import 'desktop_recall.dart';
import 'desktop_stage_recovery.dart';
import 'desktop_turn.dart';
import 'desktop_todo_authority.dart';
import 'desktop_todo_countdown.dart';
import 'desktop_todo_preferences.dart';
import 'desktop_tool_links.dart';
part 'desktop_companion_phone.dart';

/// One authenticated background owner per open vault. Keep long-running
/// generation outside the pipe request and keep the databases alive until
/// every accepted reply has settled.
final class DesktopCompanionHost {
  DesktopCompanionHost._(
    this._storage,
    this._notes,
    this._tasks,
    this._samples,
    this._partners,
    this._runs,
    this._adoption,
    this._practice,
    this._assignment,
    this._tools,
    this._checks,
    this._discussion,
    this._office,
    this._dsh,
  );

  final DesktopOfficeDshResolver _dsh;

  final DesktopOfficeService _office;

  late final _windowUploads = DesktopLocalChatUpload(channel: _storage.channel);
  final DesktopStorage _storage;
  final DesktopNotes _notes;
  final DesktopTaskRpc _tasks;
  final DesktopSampleChange? _samples;
  final Map<
    String,
    ({
      DesktopPlans plans,
      DesktopChatService chat,
      DesktopAgenda agenda,
      DesktopMemory memory,
    })
  >
  _partners;
  final DesktopRuns _runs;
  final DesktopSelectedDelivery _adoption;
  final DesktopPractice _practice;
  final DesktopAssignment _assignment;
  final DesktopToolLinks _tools;
  final DesktopChecks _checks;
  final DesktopDiscussionService _discussion;
  late final DesktopDiagnosticsStore _diagnostics = DesktopDiagnosticsStore(
    channel: switch (_storage.channel) {
      DesktopChannel.personal => 'personal',
      DesktopChannel.community => 'community',
    },
  );
  DesktopPhoneActions? _phone;
  final _profileContexts = <String, String>{};
  int _phoneTasks = 0;
  int _phoneDecisions = 0;
  Future<void> _todoTail = Future.value();

  // 电脑结算可能排队。手机须在轮到本次操作时再查授权，不能使用入队前的判断。
  Future<RpcValues> _todoCommand(
    LocalRpcIdentity caller,
    DesktopPlans plans,
    String method,
    RpcValues params, {
    Future<void> Function()? recheck,
    DesktopTodoAccess? todoAccess,
  }) {
    final command = _todoTail.then((_) async {
      if (recheck != null) {
        await recheck();
      }
      if (caller.user != _storage.userId ||
          caller.channel != _storage.channel) {
        throw LocalRpcError.denied;
      }
      if ((method == 'companion.todoTimer' ||
              method == 'companion.reviseTodo') &&
          _runs.work.pausedNewWork) {
        plans.countdown?.stop();
        throw LocalRpcError.unavailable;
      }
      if (recheck != null &&
          method == 'companion.setTodoSettings' &&
          _runs.work.pausedNewWork &&
          params['mode'] != 'manual') {
        throw LocalRpcError.unavailable;
      }
      return plans.handle(caller, method, params, todoAccess: todoAccess);
    });
    _todoTail = command.then<void>((_) {}, onError: (Object _) {});
    return command;
  }

  static Future<DesktopCompanionHost> open({
    required DesktopStorage storage,
    required DesktopLeads leads,
    required DesktopNotes notes,
    required DesktopWork work,
    required DesktopWorkspaces workspaces,
    required String device,
    Future<RouterModelClient?> Function()? client,
    Future<String> Function(String) assets = loadDesktopAsset,
    DesktopCheckEngine checkEngine = const DesktopCheckEngine(),
  }) async {
    late final DesktopCompanionHost host;
    final db = leads.database;
    await recoverDesktopMaterialStages(storage, db, notes.database);
    final resolve =
        client ?? DesktopModelAccess.forChannel(storage.channel).client;
    final tasks = await DesktopTaskRpc.open(storage);
    final dsh = DesktopOfficeDshResolver(
      storage,
      device: device,
      onVerified: (id, source) =>
          host._office.sessions.policy.recordDshSource(id, source),
      controlScope: (id) {
        final policy = host._office.sessions.policy;
        policy.require('dsh', id, writable: true);
        return policy.range(DesktopProvider.dsh, id).name;
      },
    );
    try {
      final scope = (
        account: leads.scope.account,
        persona: leads.scope.persona,
      );
      final root = storage.root.directory;
      final personas = storage.root.folder('personas').path;
      final settings = PersonaSettingsStore(
        personasRoot: personas,
        jail: MemoryPathJail(
          personasRoot: personas,
          allowedPersonaKeys: PartnerPersonaKeys.productionPersonas,
        ),
      );
      final delivery = DesktopDelivery(
        database: db,
        scope: scope,
        device: device,
        root: root,
        recordsDatabase: notes.database,
      );
      final assignment = DesktopAssignment(
        storage: storage,
        leads: leads,
        workspaces: workspaces,
        device: device,
      );
      final agentTools = DesktopAgentToolProvider(
        storage: storage,
        assignment: assignment,
      );
      final runs = DesktopRuns(
        database: db,
        scope: scope,
        device: device,
        storage: storage,
        work: work,
        delivery: delivery,
        author: DesktopAuthor(client: resolve, assets: assets, root: root),
        context: assignment.context,
      );
      final partners =
          <
            String,
            ({
              DesktopPlans plans,
              DesktopChatService chat,
              DesktopAgenda agenda,
              DesktopMemory memory,
            })
          >{};
      final todoPreferences = DesktopTodoPreferencesStore(storage);
      for (final persona in PartnerPersonaKeys.productionPersonas) {
        final countdown = DesktopTodoCountdown(todoPreferences);
        final memory = DesktopMemory(
          database: db,
          storage: storage,
          persona: persona,
        );
        final recall = DesktopRecall(database: db, persona: persona);
        final agenda = DesktopAgenda(
          personal: tasks.personal,
          database: db,
          persona: persona,
          defaults: () => settings.readReminderDefaults(persona),
        );
        final plans = DesktopPlans(
          countdown: countdown,
          database: db,
          persona: persona,
          tasks: tasks,
          notes: notes,
          work: work,
          onWork: runs.accepted,
          assignment: assignment,
          originals: runs.results.originals,
          onRevision: runs.revised,
          onTodoRevision: (_, _, _) => host._phoneDecisions++,
        );
        DesktopTurn turn(Future<RouterModelClient?> Function() model) =>
            DesktopTurn(
              persona: persona,
              client: model,
              assets: assets,
              propose: plans.propose,
              delivery: plans.delivery,
              workBrief: plans.workBrief,
              agenda: agenda.forTurn,
              currentWork: plans.currentWork,
              originals: runs.results.originals,
              agentTools: (id) => agentTools.forWork(id),
              memory: memory,
              recall: (current, recent) => recall.forTurn(
                current,
                recent: recent,
                exclude: DesktopMemory.isStatement,
              ),
            );
        final chat = DesktopChatService.live(
          countdown: countdown,
          database: db,
          persona: persona,
          generate: turn(resolve).generate,
          bind: () {
            // 受理时固定来源，排队只推迟生成。失败交由本条消息的错误处理。
            final pinned = Future<RouterModelClient?>.sync(resolve)..ignore();
            return turn(() => pinned).generate;
          },
        );
        partners[persona] = (
          plans: plans,
          chat: chat,
          agenda: agenda,
          memory: memory,
        );
      }
      final checks = DesktopChecks(
        engine: checkEngine,
        storage: storage,
        leads: leads,
        work: work,
        assignment: assignment,
        device: device,
      );
      work.onMutation = (id) {
        runs.results.invalidate(id);
        checks.invalidate(id);
      };
      final assistance = DesktopOfficeAssistance(
        sessions: () => host._office.sessions,
        describe: assignment.describe,
        peopleFor: assignment.peopleFor,
        accountScope: () =>
            jsonEncode([storage.channel.name, storage.userId, storage.vaultId]),
      );
      host = DesktopCompanionHost._(
        storage,
        notes,
        tasks,
        storage.channel == DesktopChannel.personal
            ? DesktopSamples.create?.call(
                tasks: tasks.replicaDatabase,
                records: notes.database,
                partner: db,
                readSampleAsset: assets,
              )
            : null,
        partners,
        runs,
        DesktopSelectedDelivery(
          root: root,
          delivery: delivery,
          work: work,
          reviewer: DesktopManuscriptReview(client: resolve, assets: assets),
        ),
        DesktopPractice(assignment: assignment, leads: leads, work: work),
        assignment,
        DesktopToolLinks(database: db, scope: scope, device: device),
        checks,
        DesktopDiscussionService(
          controllers: assistance.choices,
          handoffAssistance: assistance.handoff,
          work: work,
          checkReply: checks.privateReply,
          storage: storage,
          leads: leads,
          assignment: assignment,
          delivery: delivery,
          client: resolve,
          assets: assets,
          agentTools: (id) => agentTools.forWork(id, readOnly: true),
        ),
        DesktopOfficeService(
          storage,
          workspaces,
          () => work.pausedNewWork,
          dsh: dsh.resolve,
          remoteReserved: dsh.reserved,
          remoteRemembered: dsh.hasStoredTarget,
          peopleFor: assignment.peopleFor,
          appointments: WorkspaceLeadService(leads: leads, client: resolve),
          chatFor: (persona) => partners[persona]?.chat,
          client: resolve,
          assets: assets,
        ),
        dsh,
      );
      unawaited(host._office.restoreLocalDsh());
      return host;
    } catch (_) {
      await dsh.close();
      await tasks.close();
      rethrow;
    }
  }

  /// Return display fields for the already-authorized phone. Keep the
  /// revision, drafts, local paths and transcript inside the desktop vault.
  Future<RpcValues> phoneBoard(LocalRpcIdentity caller) async {
    final page = await _runs.work.handle(caller, 'work.read', const {
      'limit': 9,
    });
    final items = <RpcValues>[];
    for (final item in (page['items'] as List).cast<RpcValues>()) {
      if (item['group'] == 'history') {
        continue;
      }
      items.add(await _phoneSummary(caller, item));
    }
    return {'items': items};
  }

  bool get busy =>
      _partners.values.any((p) => p.chat.busy) ||
      _runs.busy ||
      _checks.busy ||
      _office.busy ||
      _discussion.busy;

  bool handles(String method) => const {
    'office.request',
    'samples.change',
    'companion.preferences',
    'companion.activity',
    'companion.busy',
    'chat.read',
    'chat.attach',
    'chat.send',
    'checklist.read',
    'checklist.change',
    'memory.read',
    'memory.keep',
    'memory.retract',
    'agenda.brief',
    'agenda.due',
    'agenda.shown',
    'agenda.snooze',
    'phone.questions',
    'phone.ask',
    'phone.pending',
    'phone.decide',
    'assignment.read',
    'assignment.choices',
    'assignment.change',
    'discussion.groups',
    'discussion.read',
    'discussion.send',
    'checks.folders',
    'checks.grant',
    'checks.revoke',
    'checks.follow',
    'checks.earlier',
    'checks.chunk',
    'checks.continue',
    'tools.read',
    'tools.history',
    'tools.bind',
    'tools.append',
    'practice.read',
    'practice.save',
    'practice.retract',
    'selected.begin',
    'selected.chunk',
    'selected.review',
    'selected.opinion',
    'selected.adopt',
    'selected.cancel',
    'runs.start',
    'runs.read',
    'results.offer',
    'results.revoke',
    'results.sharing',
    'results.list',
    'results.read',
    'note.assets.list',
    'note.assets.read',
    'companion.plan',
    'companion.decide',
    'companion.todoSettings',
    'companion.setTodoSettings',
    'companion.todoStatus',
    'companion.todoTimer',
    'companion.reviseTodo',
  }.contains(method);

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (caller.user != _storage.userId || caller.channel != _storage.channel) {
      throw LocalRpcError.denied;
    }
    if (!handles(method)) {
      throw LocalRpcError.forbidden;
    }
    if (method == 'samples.change') {
      if (_storage.channel != DesktopChannel.personal) {
        throw LocalRpcError.forbidden;
      }
      final samples = _samples;
      if (samples == null) throw LocalRpcError.unavailable;
      return _storage.write(() async {
        final result = switch (params['action']) {
          'inject' => await samples(true),
          'clear' => await samples(false),
          _ => throw LocalRpcError.invalidParams,
        };
        if (!result.ok) throw LocalRpcError.unavailable;
        _phoneTasks++;
        return <String, Object?>{
          'tasks': result.tasks,
          'records': result.records,
          'assignments': result.assignments,
        };
      });
    }
    if (method == 'office.request') {
      // Local window only. The paired phone never reaches this branch.
      if (params['action'] == 'localDsh') {
        if (caller.channel != _storage.channel ||
            caller.user != _storage.userId) {
          throw LocalRpcError.denied;
        }
        return _office.localDsh(params);
      }
      if (params['action'] == 'dshMapping') {
        if (const {'restore', 'confirm'}.contains(params['request']) &&
            params['root'] is String) {
          try {
            await _office.prepareRemote(params['root'] as String);
          } on WorkToolFailure catch (error) {
            return {'error': error.message};
          }
        }
        return _dsh.handle(params);
      }
      if (const {
        'flowQueue',
        'flowCancel',
        'flowStatus',
      }.contains(params['action'])) {
        return DesktopFlowMailbox(_office.sessions.db)
            .window(_phone?.flowPair, params);
      }
      return _office.handle(params, () async {
        if (caller.channel != _storage.channel ||
            caller.user != _storage.userId) {
          throw LocalRpcError.denied;
        }
      });
    }
    if (method == 'note.assets.list' || method == 'note.assets.read') {
      return _notes.handle(caller, method, params);
    }
    final partner =
        _partners[params['personaId'] ?? PartnerPersonaKeys.dafeiyu];
    if (partner == null) {
      throw LocalRpcError.denied;
    }
    final scoped = params.containsKey('personaId')
        ? (Map<String, Object?>.of(params)..remove('personaId'))
        : params;
    if (method == 'companion.preferences') {
      final key = params['personaId'] as String;
      _profileContexts[key] = params['preferences'] as String;
      return {'updated': true};
    }
    if (method == 'companion.activity') {
      return {
        'chat': partner.chat.version,
        'tasks': _phoneTasks,
        'decisions': _phoneDecisions,
        'linked': _phone != null && !_phone!.closed,
      };
    }
    if (method == 'companion.busy') {
      return {'busy': busy};
    }
    if (method == 'memory.read') {
      return partner.memory.inspect();
    }
    if (method == 'memory.keep' || method == 'memory.retract') {
      final item = method == 'memory.keep'
          ? await partner.memory.remember(params['text'] as String)
          : await partner.memory.retract(params['memoryId'] as String);
      return {
        'operationId': params['operationId'],
        'receiptId': params['operationId'],
        'version': item['revision'] ?? 1,
        'item': item,
      };
    }
    if (method == 'results.sharing') {
      final inbox = _phone;
      if (inbox == null || inbox.closed) {
        return {'items': []};
      }
      final outbox = inbox.outbox;
      await outbox.load();
      final generation = outbox.generation;
      final files = await outbox.offeredDetails();
      if (generation != outbox.generation) {
        throw LocalRpcError.conflict;
      }
      return {
        'version': generation,
        'items': [
          for (final f in files)
            {
              'name': f.name,
              'received': f.received,
              'title': f.title,
              'available': f.available,
            },
          if (outbox.expired > 0)
            {
              'name': '有 ${outbox.expired} 批成品已换版或失效',
              'available': false,
              'received': false,
            },
        ],
      };
    }
    if (method == 'results.offer' || method == 'results.revoke') {
      final inbox = _phone;
      if (inbox == null || inbox.closed) {
        throw LocalRpcError.unavailable;
      }
      if (method == 'results.offer') {
        final id = params['workId'] as String;
        final current = await _runs.work.handle(caller, 'work.read', {
          'workId': id,
        });
        if (current['version'] != params['expectedVersion'] ||
            current['stage'] != 'done') {
          throw LocalRpcError.conflict;
        }
        await _runs.results.offer(
          inbox.outbox,
          _phoneTitle(current),
          id,
          (params['fileIds'] as List).cast<String>(),
          origin: inbox.outbox.originFor(
            id,
            current['version'] as int,
            current['rev'] as int,
          ),
          currentVersion: () async {
            if (_phone != inbox || inbox.closed) {
              return false;
            }
            final latest = await _runs.work.handle(caller, 'work.read', {
              'workId': id,
            });
            return latest['stage'] == 'done' &&
                latest['version'] == current['version'] &&
                latest['rev'] == current['rev'];
          },
        );
      } else {
        await inbox.outbox.load();
        if (inbox.outbox.generation != params['expectedVersion']) {
          throw LocalRpcError.conflict;
        }
        await inbox.outbox.revoke();
      }
      return {
        'operationId': params['operationId'],
        'receiptId': params['operationId'],
        'version': params['expectedVersion'],
        'selection': inbox.outbox.generation,
      };
    }
    if (method == 'agenda.brief') {
      return partner.agenda.brief();
    }
    if (method == 'agenda.due') {
      return await partner.agenda.due() ?? {};
    }
    if (method == 'agenda.shown' || method == 'agenda.snooze') {
      DateTime? next;
      if (method == 'agenda.snooze') {
        if (params['expectedVersion'] != 0) {
          throw LocalRpcError.conflict;
        }
        next = await partner.agenda.snooze(params['reminderId'] as String);
        if (next == null) {
          throw LocalRpcError.conflict;
        }
      } else {
        await partner.agenda.acknowledge(params['slot'] as String);
      }
      return {
        if (next != null) 'remindAt': next.millisecondsSinceEpoch,
        'operationId': params['operationId'],
        'receiptId': params['operationId'],
        'version': 1,
      };
    }
    if (method.startsWith('phone.')) {
      final inbox = _phone;
      if (inbox == null || inbox.closed) {
        if (method == 'phone.pending') {
          return {'count': 0};
        }
        throw LocalRpcError.unavailable;
      }
      return inbox.local(caller, method, params);
    }
    if (method == 'assignment.choices') {
      return _assignment.associationChoices(
        caller,
        _runs.work,
        params['cursor'] as int? ?? 0,
      );
    }
    if (method == 'assignment.read') {
      return _assignment.describe(params['workId'] as String);
    }
    if (method == 'assignment.change') {
      final change = await _assignment.assign(caller, params);
      _runs.work.notifyChanged(params['workId'] as String);
      return change;
    }
    if (method.startsWith('discussion.')) {
      return _discussion.handle(caller, method, params);
    }
    if (method.startsWith('checks.')) {
      return await _checks.local(caller, method, params) ??
          (throw LocalRpcError.denied);
    }
    if (method == 'tools.read' || method == 'tools.history') {
      final check = await _checks.local(caller, method, params);
      if (check != null) {
        if (method == 'tools.history') {
          return check;
        }
        final other = await _tools.handle(method, params);
        return {
          'items': [...(other['items'] as List), check],
        };
      }
    }
    if (method.startsWith('tools.')) {
      final result = await _tools.handle(method, params);
      if (method == 'tools.bind') {
        _runs.work.notifyChanged(params['workId'] as String);
      }
      return result;
    }
    if (method == 'chat.attach') {
      return _windowUploads.stage(caller, params);
    }
    if (method.startsWith('chat.')) {
      if (method == 'chat.send' && params.containsKey('uploadDigest')) {
        final upload = _windowUploads.take(caller, params);
        scoped.remove('uploadDigest');
        scoped['phoneAttachments'] = upload;
      }
      return partner.chat.handle(
        caller,
        method,
        scoped,
        directOrigin: DesktopTodoOrigin.conversation,
      );
    }
    if (method.startsWith('companion.')) {
      if (const {
        'companion.todoSettings',
        'companion.setTodoSettings',
        'companion.todoStatus',
        'companion.todoTimer',
        'companion.reviseTodo',
      }.contains(method)) {
        return _todoCommand(caller, partner.plans, method, scoped);
      }
      return partner.plans.handle(caller, method, scoped);
    }
    if (method.startsWith('practice.')) {
      return _practice.handle(caller, method, params);
    }
    if (method.startsWith('selected.')) {
      return _adoption.handle(caller, method, params);
    }
    if (method.startsWith('runs.') || method.startsWith('results.')) {
      return _runs.handle(method, params);
    }
    return _tasks.handle(caller, method, params);
  }

  Future<void> close() async {
    _windowUploads.dispose();
    try {
      _phone?.close();
      await Future.wait(_partners.values.map((p) => p.chat.close()));
      await Future.wait(_partners.values.map((p) => p.memory.close()));
      await _office.close();
      await _dsh.close();
      await _checks.close();
      await _discussion.close();
      _adoption.dispose();
      await _runs.close();
    } finally {
      await _tasks.close();
    }
  }
}
