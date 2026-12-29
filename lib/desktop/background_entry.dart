import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show GeneratedDatabase;
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart';

import '../data/db/databases.dart';
import '../data/db/db_names.dart';
import '../core/work/work_types.dart' show WorkScope;
import '../features/leads/application/lead_domain_service.dart';
import '../features/leads/application/lead_ownership_service.dart';
import '../features/leads/application/lead_plan_service.dart';
import '../features/leads/data/lead_handover.dart';
import '../features/leads/data/partner_lead_registry.dart';
import '../features/leads/domain/lead_dialogue_models.dart';
import '../features/leads/domain/lead_models.dart';
import 'local_rpc.dart';
import 'storage_root.dart';
import 'windows_storage_host.dart';

part 'notes_upgrade.dart';

/// No startup stages from the Android application run in the desktop writer.
/// The caller must await server shutdown and close all database handles before
/// [serve] returns. Windows clients use the service, never its writable files.
Future<T> runDesktopBackground<T>({
  required DesktopChannel channel,
  required String accountId,
  required String deviceId,
  required Future<T> Function(DesktopStorage session) serve,
  Directory? firstUseParent,
  StorageEstimate? firstUsePreview,
  Duration callbackTimeout = const Duration(seconds: 30),
  Directory? reconnectParent,
  StorageHost? host,
  StorageCheck? checkBusinessData,
  MigrationValidation? resumeValidation,
  Directory? installationDirectory,
}) async {
  final session = await DesktopStorage.open(
    host: host ?? WindowsStorageHost(),
    channel: channel,
    accountId: accountId,
    deviceId: deviceId,
    firstUseParent: firstUseParent,
    firstUsePreview: firstUsePreview,
    callbackTimeout: callbackTimeout,
    reconnectParent: reconnectParent,
    resumeValidation: resumeValidation,
    installationDirectory: installationDirectory,
    check: (root) async {
      await checkDesktopDatabases(root);
      if (checkBusinessData != null) await checkBusinessData(root);
    },
  );
  try {
    return await serve(session);
  } finally {
    await session.finish();
  }
}

// Build the expected table layout once per domain from the actual Drift
// migrations. Never run onCreate/onUpgrade against the selected data files.
final _layouts = <PartnerDb, Future<Map<String, String>>>{};

String _layout(Database db, String table) {
  final rows = db.select('PRAGMA table_info("$table")');
  final columns = [
    for (final c in rows)
      [c['name'], c['type'], c['notnull'], c['pk']].join(':'),
  ]..sort();
  return columns.join(',');
}

Future<Map<String, String>> _expected(PartnerDb domain) async {
  final sql = sqlite3.openInMemory();
  final executor = NativeDatabase.opened(sql);
  final GeneratedDatabase db = switch (domain) {
    PartnerDb.task => TaskDatabase(executor),
    PartnerDb.records => RecordsDatabase(executor),
    PartnerDb.partner => PartnerDatabase(executor),
    PartnerDb.obs => ObsDatabase(executor),
  };
  try {
    await db.customSelect('SELECT 1').get();
    return {
      for (final table in db.allTables)
        table.actualTableName: _layout(sql, table.actualTableName),
    };
  } finally {
    await db.close();
  }
}

Future<void> checkDesktopDatabases(DesktopPaths root) async {
  ensureSqliteLibraryBinding();
  for (final name in PartnerDb.values) {
    final file = root.databaseFile(name);
    if (!file.existsSync()) continue;
    if (file.lengthSync() == 0) throw const StorageFailure('invalid-database');
    try {
      final expected = await _layouts.putIfAbsent(name, () => _expected(name));
      // A cleanly closed WAL database must not acquire new sidecars when
      // inspected. Existing WAL data must participate in the read.
      final wal = File('${file.path}-wal');
      final journal = File('${file.path}-journal');
      final clean = !wal.existsSync() && !journal.existsSync();
      final db = sqlite3.open(
        clean ? file.uri.replace(query: 'immutable=1').toString() : file.path,
        uri: clean,
        mode: OpenMode.readOnly,
      );
      try {
        final version =
            db.select('PRAGMA user_version').single.values.single as int;
        final integrity = db.select('PRAGMA quick_check');
        final tables = db
            .select("SELECT name FROM sqlite_master WHERE type = 'table'")
            .map((row) => row['name'])
            .toSet();
        if (version > 0 &&
            version < name.schemaVersion &&
            integrity.length == 1 &&
            integrity.single.values.single == 'ok') {
          // A legacy layout must be upgraded on a separate, verified copy.
          // Matching the domain alone never authorizes opening it for writes.
          final signature = switch (name) {
            PartnerDb.task => 'tasks',
            PartnerDb.records => 'records_v2',
            PartnerDb.partner => 'partner_sessions',
            PartnerDb.obs => 'obs_frames',
          };
          if (tables.contains(signature)) {
            throw const StorageFailure('database-upgrade-required');
          }
        }
        if (version <= 0 ||
            version > name.schemaVersion ||
            integrity.length != 1 ||
            integrity.single.values.single != 'ok' ||
            expected.entries.any(
              (e) => !tables.contains(e.key) || _layout(db, e.key) != e.value,
            ) ||
            db.select('PRAGMA foreign_key_check').isNotEmpty) {
          throw const StorageFailure('invalid-database');
        }
      } finally {
        db.dispose();
      }
    } on SqliteException {
      throw const StorageFailure('invalid-database');
    }
  }
}

/// The only desktop owner of the shared partner database and lead registry.
/// Requests carry no account, persona or filesystem path: scope is bound once
/// to the verified storage owner and build channel before the pipe is served.
final class DesktopLeads {
  DesktopLeads._(this._db, this._rpc);

  final PartnerDatabase _db;
  final DesktopLeadRpc _rpc;
  int _active = 0;
  Completer<void>? _idle;

  PartnerDatabase get database => _db;
  LeadScope get scope => _rpc.scope;

  static LeadScope scopeFor({
    required DesktopChannel channel,
    required String user,
  }) {
    final String clean = user.trim();
    if (clean.isEmpty) throw const StorageFailure('identity');
    final String account = sha256.convert(utf8.encode(clean)).toString();
    return LeadScope(
      account: 'windows:${channel.name}:$account',
      persona: 'default',
    );
  }

  static Future<DesktopLeads> open(DesktopStorage storage) async {
    ensureSqliteLibraryBinding();
    final String user = storage.userId;
    final DesktopChannel channel = storage.channel;
    final LeadScope scope = scopeFor(channel: channel, user: user);
    final File file = storage.prepareDatabase(PartnerDb.partner);
    final PartnerDatabase db = PartnerDatabase(NativeDatabase(file));
    try {
      await db.customSelect('SELECT 1').get();
      final LeadDomainService domain = await LeadDomainService.open(
        db,
        scope,
        workScope: (account: scope.account, persona: scope.persona),
        committer: localLeadPlanCommitter(db, (
          account: scope.account,
          persona: scope.persona,
        )),
      );
      final PartnerLeadRegistry registry = PartnerLeadRegistry(
        db,
        handoverInspector: domain.inspectHandover,
        workScopeProvider: (LeadScope requested) async => <WorkScope>{
          (account: requested.account, persona: requested.persona),
        },
      );
      await registry.listLeads(scope);
      storage.confirmDatabase(PartnerDb.partner);
      return DesktopLeads._(
        db,
        DesktopLeadRpc(
          registry: registry,
          scope: scope,
          channel: channel,
          user: user,
          domain: domain,
        ),
      );
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<void> close() async {
    if (_active != 0) await (_idle ??= Completer<void>()).future;
    await _db.close();
  }

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    _active++;
    try {
      return await _rpc.handle(caller, method, params);
    } finally {
      _active--;
      if (_active == 0) {
        _idle?.complete();
        _idle = null;
      }
    }
  }
}

final class DesktopLeadRpc {
  DesktopLeadRpc({
    required this.registry,
    required this.scope,
    required this.channel,
    required this.user,
    this.domain,
  });

  final PartnerLeadRegistry registry;
  final LeadScope scope;
  final DesktopChannel channel;
  final String user;
  final LeadDomainService? domain;

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (caller.user != user || caller.channel != channel) {
      throw LocalRpcError.denied;
    }
    if (method != 'lead.list' &&
        method != 'lead.read' &&
        method != 'lead.change' &&
        method != 'lead.dialogue.read' &&
        method != 'lead.dialogue.send' &&
        method != 'lead.ask' &&
        method != 'lead.reply' &&
        method != 'lead.transfer') {
      throw LocalRpcError.forbidden;
    }
    return switch (method) {
      'lead.list' => _list(params),
      'lead.read' => _read(params),
      'lead.change' => _change(params),
      'lead.dialogue.read' => _dialogueRead(params),
      'lead.dialogue.send' => _dialogueSend(params),
      'lead.ask' => _ask(params),
      'lead.reply' => _reply(params),
      'lead.transfer' => _transfer(params),
      _ => throw LocalRpcError.forbidden,
    };
  }

  Future<RpcValues> _list(RpcValues params) async {
    final int offset = params['cursor'] as int? ?? 0;
    final int count = ((params['limit'] as int?) ?? 200).clamp(1, 200);
    final List<Lead> all = await registry.listLeads(scope);
    final List<Lead> page = all
        .skip(offset)
        .take(count)
        .toList(growable: false);
    return <String, Object?>{
      'items': <RpcValues>[for (final Lead lead in page) lead.toJson()],
      if (offset + page.length < all.length) 'cursor': offset + page.length,
    };
  }

  Future<RpcValues> _read(RpcValues params) async {
    final String leadId = params['leadId'] as String;
    final Lead? lead = await registry.readLead(scope, leadId);
    if (lead == null) return <String, Object?>{'found': false};
    final List<LeadHandoverItem> handover = await registry.inspectHandover(
      scope,
      leadId,
    );
    return <String, Object?>{
      'found': true,
      ...lead.toJson(),
      'handoverItems': <RpcValues>[
        for (final LeadHandoverItem item in handover) item.toJson(),
      ],
    };
  }

  Future<RpcValues> _change(RpcValues params) async {
    final String operationId = params['operationId'] as String;
    final String action = params['action'] as String;
    final int expected = params['expectedVersion'] as int;
    final String? leadId = params['leadId'] as String?;
    final bool avatarRevision =
        action == 'update' && params.containsKey('avatarKey');
    final LeadCommandResult result = switch (action) {
      'create' => await _create(
        params,
        operationId: operationId,
        expected: expected,
      ),
      'update' when avatarRevision => await _recolor(
        params,
        operationId: operationId,
        expected: expected,
        leadId: leadId!,
      ),
      'update' => await _revise(
        params,
        operationId: operationId,
        expected: expected,
        leadId: leadId!,
      ),
      'pause' || 'resume' || 'retire' => await _status(
        params,
        operationId: operationId,
        expected: expected,
        leadId: leadId!,
        action: action,
      ),
      _ => const LeadCommandResult.denied('action'),
    };
    return _wireResult(
      operationId: operationId,
      action: action,
      result: result,
      avatarRevision: avatarRevision,
    );
  }

  Future<LeadCommandResult> _create(
    RpcValues params, {
    required String operationId,
    required int expected,
  }) {
    final String? avatarKey = params['avatarKey'] as String?;
    return registry.appointLead(
      scope,
      actionId: operationId,
      name: params['name'] as String,
      mandate: params['mandate'] as String,
      exclusions: params['exclusions'] as String? ?? '',
      workspaceRefs: _strings(params['workspaces']),
      skillRefs: _strings(params['skills']),
      defaultEngine: params['defaultEngine'] as String?,
      expectedRev: expected,
      avatar: avatarKey == null
          ? null
          : LeadAvatarChoice(
              paletteKey: avatarKey,
              source: _avatarSource(params),
            ),
    );
  }

  Future<LeadCommandResult> _revise(
    RpcValues params, {
    required String operationId,
    required int expected,
    required String leadId,
  }) async {
    final Lead? current = await registry.readLead(scope, leadId);
    if (current == null) return const LeadCommandResult.denied('not-found');
    return registry.reviseLead(
      scope,
      leadId: leadId,
      actionId: operationId,
      expectedMandateRev: expected,
      name: params['name'] as String,
      mandate: params['mandate'] as String,
      exclusions: params['exclusions'] as String? ?? current.exclusions,
      workspaceRefs: params.containsKey('workspaces')
          ? _strings(params['workspaces'])
          : current.workspaceRefs,
      skillRefs: params.containsKey('skills')
          ? _strings(params['skills'])
          : current.skillRefs,
      defaultEngine: params.containsKey('defaultEngine')
          ? params['defaultEngine'] as String?
          : current.defaultEngine,
    );
  }

  Future<LeadCommandResult> _recolor(
    RpcValues params, {
    required String operationId,
    required int expected,
    required String leadId,
  }) {
    final int expectedAvatar = params['avatarRev'] as int? ?? expected;
    return registry.setLeadAvatar(
      scope,
      leadId: leadId,
      actionId: operationId,
      expectedAvatarRev: expectedAvatar,
      paletteKey: params['avatarKey'] as String,
      source: _avatarSource(params),
    );
  }

  Future<LeadCommandResult> _status(
    RpcValues params, {
    required String operationId,
    required int expected,
    required String leadId,
    required String action,
  }) async {
    final LeadStatusAction statusAction = switch (action) {
      'pause' => LeadStatusAction.pause,
      'resume' => LeadStatusAction.resume,
      _ => LeadStatusAction.retire,
    };
    final List<LeadHandoverItem> handover = <LeadHandoverItem>[];
    final Object? rawItems = params['handoverItems'];
    if (rawItems != null) {
      if (rawItems is! List) {
        return const LeadCommandResult.denied('handover-invalid');
      }
      for (final Object? raw in rawItems) {
        final LeadHandoverItem? item = LeadHandoverItem.fromJson(raw);
        if (item == null) {
          return const LeadCommandResult.denied('handover-invalid');
        }
        handover.add(item);
      }
    }
    try {
      return await registry.setLeadStatus(
        scope,
        leadId: leadId,
        actionId: operationId,
        expectedMandateRev: expected,
        action: statusAction,
        handoverItems: handover,
      );
    } on LeadHandoverUnverified {
      return const LeadCommandResult.denied('handover-required');
    }
  }

  Future<RpcValues> _dialogueRead(RpcValues params) async {
    final LeadDomainService? service = domain;
    if (service == null) throw LocalRpcError.forbidden;
    final String leadId = params['leadId'] as String;
    final int offset = params['cursor'] as int? ?? 0;
    final int count = ((params['limit'] as int?) ?? 200).clamp(1, 200);
    final thread = await service.dialogue.readDirectThread(leadId);
    final List<DialogueMessage> all =
        thread?.messages ?? const <DialogueMessage>[];
    final List<DialogueMessage> page = all
        .skip(offset)
        .take(count)
        .toList(growable: false);
    return <String, Object?>{
      'leadId': leadId,
      if (thread != null) 'dialogueId': thread.dialogue.dialogueId,
      'items': <RpcValues>[
        for (final DialogueMessage message in page) message.toJson(),
      ],
      if (offset + page.length < all.length) 'cursor': offset + page.length,
    };
  }

  Future<RpcValues> _dialogueSend(RpcValues params) async {
    final LeadDomainService? service = domain;
    if (service == null) throw LocalRpcError.forbidden;
    final String operationId = params['operationId'] as String;
    final String leadId = params['leadId'] as String;
    final String text = params['text'] as String;
    final String origin = params['origin'] as String? ?? leadId;
    final String bodyRef =
        'body:${sha256.convert(utf8.encode(text)).toString().substring(0, 24)}';
    final DialoguePostResult result = await service.dialogue.postMessage(
      leadId: leadId,
      clientMessageId: operationId,
      origin: origin,
      bodyRef: bodyRef,
      workRef: params['workId'] as String?,
    );
    return <String, Object?>{
      'operationId': operationId,
      'version': result.seq,
      'receiptId': result.messageRef.isEmpty ? 'denied' : result.messageRef,
      'messageRef': result.messageRef,
      'dialogueId': result.dialogueId,
      'seq': result.seq,
      'duplicate': result.duplicate,
      'conflict': result.conflict,
    };
  }

  Future<RpcValues> _ask(RpcValues params) async {
    final LeadDomainService? service = domain;
    if (service == null) throw LocalRpcError.forbidden;
    final String operationId = params['operationId'] as String;
    final String workId = params['workId'] as String;
    final String recipient = params['recipient'] as String;
    final String text = params['text'] as String;
    final String origin = params['origin'] as String? ?? 'desktop-owner';
    final String kind = params['kind'] as String? ?? 'question';
    final String scopeName = params['scope'] as String? ?? 'private';
    final ConsultationVisibility visibility = scopeName == 'workGroup'
        ? ConsultationVisibility.workGroup
        : scopeName == 'public'
        ? ConsultationVisibility.public
        : ConsultationVisibility.private;
    final int rev = (await service.plans.currentPlan(workId))?.revision ?? 1;
    final int generation =
        (await service.dialogue.currentBinding(workId))?.executionGeneration ??
        1;
    final String bodyRef =
        'body:${sha256.convert(utf8.encode(text)).toString().substring(0, 24)}';
    final ConsultationAskResult result = await service.consultation.askLead(
      workId: workId,
      rev: rev,
      executionGeneration: generation,
      initiator: origin,
      recipient: recipient,
      kind: ConsultationKind.fromWire(kind),
      originals: <ConsultationOriginal>[
        ConsultationOriginal(
          ref: bodyRef,
          restricted: visibility == ConsultationVisibility.private,
        ),
      ],
      visibility: visibility,
      actionId: operationId,
    );
    final String requestId = result.consultation?.requestId ?? '';
    return <String, Object?>{
      'operationId': operationId,
      'version': 1,
      'receiptId': requestId.isEmpty ? 'denied' : requestId,
      'requestId': requestId,
      'state': result.consultation?.state.wireValue,
      'duplicate': result.duplicate,
    };
  }

  Future<RpcValues> _reply(RpcValues params) async {
    final LeadDomainService? service = domain;
    if (service == null) throw LocalRpcError.forbidden;
    final String operationId = params['operationId'] as String;
    final String requestId = params['requestId'] as String;
    final String text = params['text'] as String;
    final String origin = params['origin'] as String? ?? 'desktop-owner';
    final String bodyRef =
        'body:${sha256.convert(utf8.encode(text)).toString().substring(0, 24)}';
    final ConsultationReplyResult result = await service.consultation.replyLead(
      requestId: requestId,
      messageId: operationId,
      byRef: origin,
      bodyRef: bodyRef,
    );
    final String messageRef = result.reply?.messageRef ?? '';
    return <String, Object?>{
      'operationId': operationId,
      'version': 1,
      'receiptId': messageRef.isEmpty ? 'denied' : messageRef,
      'messageRef': messageRef,
      'state': result.state.wireValue,
      'duplicate': result.duplicate,
      'conflict': result.conflict,
    };
  }

  Future<RpcValues> _transfer(RpcValues params) async {
    final LeadDomainService? service = domain;
    if (service == null) throw LocalRpcError.forbidden;
    final String operationId = params['operationId'] as String;
    final int expected = params['expectedVersion'] as int;
    final String workId = params['workId'] as String;
    final String step = params['step'] as String;
    final String? recipient = params['recipient'] as String?;
    final String? item = params['item'] as String?;
    LeadTransferDecision decision;
    if (step == 'request') {
      final String? fromLead = (await service.ownership.ownerState(workId))
          ?.ownerLeadId;
      if (recipient == null || fromLead == null) {
        decision = const LeadTransferDecision(
          ok: false,
          duplicate: false,
          reason: 'not-owner',
        );
      } else {
        decision = await service.ownership.requestTransfer(
          workId: workId,
          fromLeadId: fromLead,
          toLeadId: recipient,
          expectedOwnerGeneration: expected,
          actionId: operationId,
          itemRefs: item == null ? const <String>[] : <String>[item],
        );
      }
    } else if (step == 'verify') {
      decision = await service.ownership.verifyOldWriterStopped(workId: workId);
    } else if (step == 'accept' && recipient != null) {
      decision = await service.ownership.acceptTransfer(
        workId: workId,
        acceptingLeadId: recipient,
      );
    } else {
      decision = const LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'step',
      );
    }
    final String transferId = decision.transfer?.transferId ?? '';
    return <String, Object?>{
      'operationId': operationId,
      'version': decision.owner?.ownerGeneration ?? 0,
      'receiptId': transferId.isEmpty ? 'denied' : transferId,
      'ok': decision.ok,
      'duplicate': decision.duplicate,
      if (decision.reason != null) 'reason': decision.reason,
      if (transferId.isNotEmpty) 'transferId': transferId,
      if (decision.owner != null) ...<String, Object?>{
        'ownerLeadId': decision.owner!.ownerLeadId,
        'ownerGeneration': decision.owner!.ownerGeneration,
      },
    };
  }

  static LeadAvatarSource _avatarSource(RpcValues params) {
    final Object? source = params['avatarSource'];
    return source is String
        ? LeadAvatarSource.fromWire(source)
        : LeadAvatarSource.picked;
  }

  static List<String> _strings(Object? raw) {
    if (raw is! List) return const <String>[];
    return raw.whereType<String>().toList(growable: false);
  }

  static RpcValues _wireResult({
    required String operationId,
    required String action,
    required LeadCommandResult result,
    required bool avatarRevision,
  }) {
    final Lead? lead = result.lead;
    final bool success = result.isSuccess && lead != null;
    return <String, Object?>{
      'operationId': operationId,
      'action': action,
      'outcome': result.status.name,
      if (result.reason != null) 'reason': result.reason,
      if (success) 'receiptId': operationId,
      if (success) 'version': avatarRevision ? lead.avatarRev : lead.mandateRev,
      if (lead != null) ...<String, Object?>{
        'leadId': lead.id,
        'lead': lead.toJson(),
        'status': lead.status.wireValue,
        'mandateRev': lead.mandateRev,
        'avatarKey': lead.avatarKey,
        'avatarRev': lead.avatarRev,
      },
    };
  }
}
