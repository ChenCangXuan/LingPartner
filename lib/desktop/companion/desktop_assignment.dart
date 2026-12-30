import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;

import '../../core/time/testable_clock.dart';
import '../../core/work/work_types.dart';
import '../../data/db/databases.dart';
import '../../data/db/work_index.dart';
import '../../data/db/work_ownership_store.dart';
import '../../data/db/work_store.dart' show decodeWorkRevision;
import '../../features/leads/data/lead_domain_schema.dart';
import '../../features/leads/data/lead_ownership_store.dart';
import '../../features/leads/data/partner_lead_registry.dart';
import '../../features/leads/domain/lead_models.dart';
import '../background_entry.dart';
import '../desktop_work_rpc.dart' show DesktopWork;
import '../local_rpc.dart';
import '../storage_root.dart';
import '../workspaces/desktop_workspace_service.dart';
import '../workspaces/workspace_root_registry.dart';

part 'desktop_assignment_context.dart';

/// 本机交办与名册共用 DesktopLeads 绑定的 Windows 用户、渠道和伙伴。
/// 版本为 work.read 的事项版本。确认单件改派不改名册中的长期分工。
final class DesktopAssignment {
  DesktopAssignment({
    required DesktopStorage storage,
    required DesktopLeads leads,
    required this._workspaces,
    required String device,
  }) : _storage = storage,
       _vaultId = storage.vaultId,
       _db = leads.database,
       _scope = leads.scope,
       _roster = PartnerLeadRegistry(leads.database),
       _owners = LeadOwnershipStore(leads.database, leads.scope),
       _actor = _digest([
         leads.scope.account,
         leads.scope.persona,
         device,
         DesktopWork.ownerId,
       ]) {
    if (device.trim().isEmpty ||
        _scope !=
            DesktopLeads.scopeFor(
              channel: storage.channel,
              user: storage.userId,
            )) {
      throw LocalRpcError.denied;
    }
  }

  final DesktopStorage _storage;
  final String _vaultId;
  final DesktopWorkspaces _workspaces;
  final PartnerDatabase _db;
  final LeadScope _scope;
  final PartnerLeadRegistry _roster;
  final LeadOwnershipStore _owners;
  final String _actor;
  late final WorkScope _workScope = (
    account: _scope.account,
    persona: _scope.persona,
  );
  late final WorkIndex _index = WorkIndex(_db, _workScope);

  static const _links = 'desktop_work_workspaces';
  static final _identifier = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  static final _folderId = RegExp(r'^w_[0-9a-f]{24}$');

  static String _digest(List<Object?> fields) =>
      sha256.convert(utf8.encode(jsonEncode(fields))).toString();

  static String _id(Object? value) {
    if (value is! String || !_identifier.hasMatch(value)) {
      throw LocalRpcError.invalidParams;
    }
    return value;
  }

  // 前端的长期分工使用名册中的工作区原名。目录路径不能作业务编号。
  static String _workspaceRef(Object? value) {
    if (value is! String ||
        value.length > 240 ||
        value.isEmpty ||
        value != value.trim() ||
        value == '.' ||
        value == '..' ||
        value.contains(RegExp(r'[/\\:\x00-\x1f\x7f]'))) {
      throw LocalRpcError.invalidParams;
    }
    return value;
  }

  List<Variable<Object>> get _scopeArgs => [
    Variable<String>(_scope.account),
    Variable<String>(_scope.persona),
  ];

  Future<WorkState> _work(String workId) async {
    if (_storage.vaultId != _vaultId) throw LocalRpcError.unavailable;
    final state = await _index.read((scope: _workScope, workId: _id(workId)));
    if (state == null || state.ownerId != DesktopWork.ownerId) {
      throw LocalRpcError.denied;
    }
    return state;
  }

  // 仅补事项与工作区的关联。姓名、职责、当前主办、版本和回执仍从原处读取。
  Future<String?> _linked(String workId) async {
    final exists = await _db
        .customSelect(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='$_links'",
        )
        .getSingleOrNull();
    if (exists == null) return null;
    final row = await _db
        .customSelect(
          'SELECT workspace_id FROM $_links '
          'WHERE account_key=? AND persona_key=? AND work_id=?',
          variables: [..._scopeArgs, Variable<String>(workId)],
        )
        .getSingleOrNull();
    return row?.read<String>('workspace_id');
  }

  Future<void> _link(String workId, String workspaceId) async {
    await _db.customStatement(
      'CREATE TABLE IF NOT EXISTS $_links ('
      'account_key TEXT NOT NULL, persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, workspace_id TEXT NOT NULL, '
      'PRIMARY KEY(account_key, persona_key, work_id), '
      'FOREIGN KEY(account_key, persona_key, work_id) '
      'REFERENCES work_roots(account_key, persona_key, work_id) ON DELETE CASCADE)',
    );
    await _db.customStatement(
      'INSERT INTO $_links(account_key, persona_key, work_id, workspace_id) '
      'VALUES(?, ?, ?, ?) ON CONFLICT(account_key, persona_key, work_id) '
      'DO UPDATE SET workspace_id=excluded.workspace_id',
      [_scope.account, _scope.persona, workId, workspaceId],
    );
  }

  // 观察根只认原编号。绝不用同名文件夹猜测分工，也不把职责解释成文件授权。
  Future<String?> _name(String? workspaceId, {List<Lead>? roster}) async {
    if (workspaceId == null) return null;
    if (_folderId.hasMatch(workspaceId)) {
      final roots = DesktopWorkspaceRegistry.open(_storage).load();
      final target = roots[workspaceId];
      return target == null ? null : workspaceRootLabel(target, roots.values);
    }
    final leads = roster ?? await _roster.listLeads(_scope);
    return leads.any((lead) => lead.workspaceRefs.contains(workspaceId))
        ? workspaceId
        : null;
  }

  Future<RpcValues> _description(
    String workId,
    int version,
    String? workspace,
    String? leadId,
    String? pending,
  ) async {
    final lead = leadId == null ? null : await _roster.readLead(_scope, leadId);
    return {
      'workId': workId,
      'version': version,
      'workspaceId': workspace,
      'workspaceName': await _name(workspace),
      'leadId': leadId,
      'leadName': lead?.name,
      'pendingLeadId': ?pending,
    };
  }

  /// Resolve a display name only while forming a new proposal. The saved
  /// identity and mandate must still match before a later approval.
  Future<({String id, int revision})?> recipientNamed(String name) async {
    if (_storage.vaultId != _vaultId) throw LocalRpcError.denied;
    final matches = (await _roster.listLeads(_scope))
        .where((p) => p.status == LeadStatus.active && p.name == name)
        .toList();
    if (matches.length != 1 || !await _owners.leadIsActive(matches.single.id)) {
      return null;
    }
    return (id: matches.single.id, revision: matches.single.mandateRev);
  }

  Future<List<RpcValues>> peopleFor(String workspace) async {
    if (_storage.vaultId != _vaultId || !_folderId.hasMatch(workspace)) {
      throw LocalRpcError.denied;
    }
    return [
      for (final lead in await _roster.listLeads(_scope))
        if (lead.status == LeadStatus.active &&
            lead.workspaceRefs.contains(workspace))
          {
            'id': lead.id,
            'name': lead.name,
            'avatarKey': lead.avatarKey,
            'mandate': lead.mandate,
            'exclusions': lead.exclusions,
            'mandateRev': lead.mandateRev,
            'defaultEngine': ?lead.defaultEngine,
          },
    ];
  }

  Future<RpcValues> describe(String workId) => _db.transaction(() async {
    final work = await _work(workId);
    return _description(
      workId,
      work.version,
      await _linked(workId),
      work.leadId,
      work.pendingTransfer?.toLeadId,
    );
  });

  /// Only local work headings and verified assignment labels are offered.
  /// Read a bounded page without fetching task bodies or native histories.
  Future<RpcValues> associationChoices(
    LocalRpcIdentity caller,
    DesktopWork service,
    int cursor,
  ) async {
    if (_storage.vaultId != _vaultId ||
        caller.channel != _storage.channel ||
        caller.user != _storage.userId ||
        caller.user != service.user) {
      throw LocalRpcError.denied;
    }
    final page = await service.handle(caller, 'work.read', {
      'cursor': cursor,
      'limit': 20,
    });
    final items = <RpcValues>[];
    final roster = await _roster.listLeads(_scope);
    final roots = DesktopWorkspaceRegistry.open(_storage).load();
    var history = false;
    for (final row in (page['items'] as List).cast<RpcValues>()) {
      if (row['group'] == 'history') {
        history = true;
        break;
      }
      if (row['stage'] != 'open' ||
          row['phase'] != 'active' ||
          row['stopped'] == true ||
          row['blocked'] == true) {
        continue;
      }
      final id = row['workId'] as String;
      final ref = await _linked(id);
      final root = roots[ref];
      final name = root != null
          ? workspaceRootLabel(root, roots.values)
          : (ref == null || _folderId.hasMatch(ref)
                ? null
                : await _name(ref, roster: roster));
      items.add({
        'workId': id,
        'version': row['version'],
        'rev': row['rev'],
        'title': row['topic'] ?? row['title'],
        'workspaceName': ?name,
        'updatedAt': row['updatedAt'],
      });
    }
    return {
      'items': items,
      'revision': page['revision'],
      if (!history) 'cursor': ?page['cursor'],
    };
  }

  Future<Lead> _recipient(
    LocalRpcIdentity caller,
    String? workspace,
    String? explicit,
  ) async {
    final roster = await _roster.listLeads(_scope);
    if (workspace != null) {
      if (_folderId.hasMatch(workspace)) {
        final view = await _workspaces.handleRpc(
          caller,
          'workspace.read',
          const {},
        );
        final roots = (view['roots'] as List).whereType<RpcValues>();
        if (!roots.any((root) => root['rootId'] == workspace)) {
          throw LocalRpcError.denied;
        }
      }
      if (await _name(workspace, roster: roster) == null) {
        throw LocalRpcError.denied;
      }
    }
    final matches = roster.where(
      (lead) =>
          lead.status == LeadStatus.active &&
          (explicit != null
              ? lead.id == explicit
              : workspace != null && lead.workspaceRefs.contains(workspace)),
    );
    if (matches.isEmpty) throw LocalRpcError.denied;
    if (matches.length != 1) throw LocalRpcError.conflict;
    final lead = matches.single;
    if (!await _owners.leadIsActive(lead.id)) throw LocalRpcError.denied;
    return lead;
  }

  /// 省略工作区沿用当前关联。省略负责人时只接受唯一在任的长期负责人。
  /// 待移交时 leadId 仍为原主办，pendingLeadId 只表示移交意向。
  Future<RpcValues> assign(LocalRpcIdentity caller, RpcValues params) async {
    if (caller.user != _storage.userId || caller.channel != _storage.channel) {
      throw LocalRpcError.denied;
    }
    const keys = {
      'workId',
      'operationId',
      'expectedVersion',
      'workspaceId',
      'leadId',
    };
    if (params.keys.any((key) => !keys.contains(key))) {
      throw LocalRpcError.invalidParams;
    }
    final workId = _id(params['workId']);
    final operation = _id(params['operationId']);
    final expected = params['expectedVersion'];
    if (expected is! int || expected < 0) throw LocalRpcError.invalidParams;
    final requested = params.containsKey('workspaceId')
        ? _workspaceRef(params['workspaceId'])
        : null;
    final explicit = params.containsKey('leadId')
        ? _id(params['leadId'])
        : null;
    final fingerprint = _digest([
      'desktop-assignment',
      _actor,
      workId,
      expected,
      requested,
      explicit,
    ]);

    return _storage.write(
      () => _db.transaction(() async {
        final state = await _work(workId);
        final prior = await PartnerWorkOwnershipStore.readReceipt(
          _db,
          _workScope,
          operation,
        );
        if (prior != null) {
          if (prior.fingerprint != fingerprint) throw LocalRpcError.conflict;
          return _receipt(operation, prior.mutation);
        }
        if (state.version != expected) throw LocalRpcError.conflict;
        if (state.stage != WorkStage.open) throw LocalRpcError.denied;

        final oldWorkspace = await _linked(workId);
        final workspace = requested ?? oldWorkspace;
        final target = await _recipient(caller, workspace, explicit);
        final now = TestableClock.now().toUtc();
        final result = await _bind(
          state,
          operation,
          target.id,
          workspace,
          oldWorkspace,
          now,
        );
        await PartnerWorkOwnershipStore.writeReceipt(
          database: _db,
          scope: _workScope,
          actionId: operation,
          fingerprint: fingerprint,
          result: result,
          now: now,
        );
        final receipt = await _receipt(operation, result);
        if (workspace != null && receipt['workspaceName'] == null) {
          throw LocalRpcError.denied;
        }
        return receipt;
      }),
    );
  }

  // 回放原版本和原编号，不能在名册变化后重新指派。回执不复制姓名或正文。
  Future<RpcValues> _receipt(String operation, Mutation mutation) async {
    final ids = mutation.changedIds;
    final pending = mutation.status == MutationStatus.pending;
    final requiredIds = pending ? 3 : 2;
    if ((!pending &&
            mutation.status != MutationStatus.applied &&
            mutation.status != MutationStatus.duplicate) ||
        (ids.length != requiredIds && ids.length != requiredIds + 1)) {
      throw LocalRpcError.invalidResult;
    }
    final workspace = ids.length > requiredIds ? ids[2] : null;
    return {
      ...await _description(
        ids.first,
        mutation.currentVersion,
        workspace,
        ids[1],
        pending ? ids.last : null,
      ),
      'operationId': operation,
      'receiptId': operation,
    };
  }

  /// 与 WorkRuntimeOwnership 相同的写者核对。桌面本机范围没有远程账号连接，
  /// 直接复用工作归属写入和回执存储，不构造虚假的远程身份。
  static bool _awaitingVerification(WorkState state) {
    if (state.progress.operations.isNotEmpty) return true;
    for (final item in state.current.materials.entries) {
      final check = state.current.checks[item.key];
      if (check == null ||
          check.materialId != item.value.id ||
          check.version != item.value.version ||
          check.checkedBy == item.value.producer) {
        return true;
      }
    }
    return false;
  }

  Future<Mutation> _bind(
    WorkState state,
    String operation,
    String target,
    String? workspace,
    String? oldWorkspace,
    DateTime now,
  ) async {
    final workId = state.key.workId;
    final current = state.leadId;
    final changing = current != target;
    final moving = workspace != oldWorkspace;
    final pending = state.pendingTransfer;
    // 若另一条移交流程已冻结旧写者，本入口不能越过核实或接手确认。
    if (await _owners.fenceFor(workId, state.ownerGeneration) == true ||
        state.itemLeadIds[workId] != current) {
      throw LocalRpcError.busy;
    }
    if (pending != null && (pending.toLeadId != target || moving)) {
      throw LocalRpcError.busy;
    }
    if (!changing && !moving && state.acceptedRev == state.current.rev) {
      return Mutation(
        MutationStatus.duplicate,
        state.version,
        changedIds: [workId, target, ?workspace],
      );
    }
    final items = {...state.itemLeadIds};
    final selected = [
      workId,
      for (final entry in items.entries)
        if (entry.key != workId && entry.value == current) entry.key,
      if (current == null)
        for (final question in state.progress.questions) '$workId:$question',
    ];
    if (current != null && _awaitingVerification(state)) {
      if (moving || !changing) throw LocalRpcError.busy;
      if (pending == null &&
          !await PartnerWorkOwnershipStore.writePending(
            database: _db,
            state: state,
            pending: PendingWorkTransfer(
              toLeadId: target,
              itemRefs: selected,
              expectedOwnerGeneration: state.ownerGeneration,
              acceptedRev: state.current.rev,
              requestedAt: now,
            ),
            actorRef: _actor,
            actionId: operation,
            now: now,
          )) {
        throw LocalRpcError.conflict;
      }
      return Mutation(
        MutationStatus.pending,
        state.version + (pending == null ? 1 : 0),
        reason: 'awaiting-verification',
        changedIds: [workId, current, ?oldWorkspace, target],
      );
    }
    for (final ref in selected) {
      items[ref] = target;
    }
    if (!await PartnerWorkOwnershipStore.writeApplied(
      database: _db,
      state: state,
      leadId: target,
      ownerGeneration: state.ownerGeneration + (changing ? 1 : 0),
      acceptedRev: state.current.rev,
      itemLeads: items,
      clearPendingTransfer: changing,
      actorRef: _actor,
      actionId: operation,
      eventKind: changing
          ? (current == null ? 'assign' : 'transfer')
          : 'assign',
      now: now,
    )) {
      throw LocalRpcError.conflict;
    }
    if (moving && workspace != null) await _link(workId, workspace);
    return Mutation(
      MutationStatus.applied,
      state.version + 1,
      changedIds: [workId, target, ?workspace],
    );
  }

  Future<String> context(
    String workId, {
    Future<bool> Function(String)? allowExternalRule,
  }) async {
    try {
      return await _db.transaction(
        () => _AssignmentContext(this)._context(workId, allowExternalRule),
      );
    } on Object {
      // 授权或可核资料不可用时不向执行端附带任何资料。
      return '';
    }
  }
}
