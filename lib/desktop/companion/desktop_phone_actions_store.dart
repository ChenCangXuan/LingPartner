part of 'desktop_phone_actions.dart';

const _uuid = Uuid();
const _contract = 'desktop-phone-work-v1';

String _digestOf(Object value) =>
    sha256.convert(utf8.encode(CanonicalJson.encode(value))).toString();

String _receiptHash(WorkActionReceipt receipt) => _digestOf(receipt.toJson());

/// 使用伙伴库现有的提案、步骤和提交凭据。原始账号、设备公钥与会话号
/// 不进入提案，电脑工作号只在本机使用，手机只能看到本次配对的引用。
final class _PhonePlans {
  _PhonePlans(this.db, this.scope, this.preview)
    : store = ProposalStore(db: db),
      session = _digestOf([
        _contract,
        scope.account,
        scope.persona,
        preview.credential.toJson(),
      ]);

  static const limit = 16;
  final PartnerDatabase db;
  final WorkScope scope;
  final PartnerWorkPreview preview;
  final String session;
  final ProposalStore store;
  final _boot = _uuid.v4();
  int _generation = 0;

  String reference(String localId) {
    if (localId.trim().isEmpty || localId.length > 128) {
      throw LocalRpcError.invalidResult;
    }
    final c = preview.credential;
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'lingpartner.work',
              c.channel,
              c.sessionId,
              'work',
              localId,
            ]),
          ),
        )
        .toString()
        .substring(0, 32);
  }

  // 所有本机键都由后台生成。相同配对下的重传只能指向同一个计划。
  String idFor(String requestId) =>
      _uuid.v5(preview.credential.sessionId, '$session/$requestId');
  String operation(String id) => _uuid.v5(id, 'plan:$id:0');
  String target(DesktopPhoneRequest saved) =>
      saved.workId ?? _uuid.v5(saved.planId, 'workId');

  FrozenStep _step(WorkActionRequest request, String? workId) {
    if (request.pair != PartnerWorkActions(preview).pair ||
        (workId == null) != (request.kind == WorkActionKind.create) ||
        (workId != null && reference(workId) != request.workId)) {
      throw LocalRpcError.denied;
    }
    return FrozenStep(
      stepIndex: 0,
      domain: 'partner',
      module: 'work',
      operation: request.kind.name,
      baseVersion: request.version,
      payload: {'request': request.toJson(), 'target': ?workId},
    );
  }

  Future<void> freeze(WorkActionRequest request, String? workId) async {
    final step = _step(request, workId);
    await ProposalStore(db: db, idFactory: () => idFor(request.id)).freeze(
      personaKey: scope.persona,
      sessionId: session,
      clientTurnId: request.id,
      contractVersion: _contract,
      steps: [step],
    );
  }

  Future<List<PlanRow>> waiting() =>
      (db.select(db.plans)
            ..where(
              (p) =>
                  p.personaKey.equals(scope.persona) &
                  p.sessionId.equals(session) &
                  p.contractVersion.equals(_contract) &
                  p.status.equals('proposed'),
            )
            ..orderBy([(p) => OrderingTerm.asc(p.createdAt)])
            ..limit(limit))
          .get();

  Future<PlanRow> requirePlan(String id) async =>
      await store.findPlan(id) ?? (throw LocalRpcError.denied);

  Future<DesktopPhoneRequest> load(PlanRow plan) async {
    if (plan.personaKey != scope.persona ||
        plan.sessionId != session ||
        plan.contractVersion != _contract) {
      throw LocalRpcError.denied;
    }
    final rows = await store.stepsOf(plan.id);
    if (rows.length != 1) throw LocalRpcError.invalidResult;
    final row = rows.single;
    final data = CanonicalJson.decode(row.payloadJson);
    if (data == null) throw LocalRpcError.invalidResult;
    final request = WorkActionRequest.parse(data['request']);
    final workId = data['target'] as String?;
    final step = _step(request, workId);
    final status = switch (plan.status) {
      'proposed' || 'cancelled' || 'superseded' => 'pending',
      'completed' => 'committed',
      'failed' => 'failed',
      _ => throw LocalRpcError.invalidResult,
    };
    if (plan.id != idFor(request.id) ||
        plan.clientTurnId != request.id ||
        row.stepIndex != 0 ||
        row.operationId != step.operationId(plan.id) ||
        row.domain != step.domain ||
        row.module != step.module ||
        row.operation != step.operation ||
        row.baseVersion != step.baseVersion ||
        row.status != status ||
        row.payloadJson != CanonicalJson.encode(step.payload) ||
        plan.payloadHash != PayloadHash.of([step])) {
      throw LocalRpcError.invalidResult;
    }
    return (
      planId: plan.id,
      payloadHash: plan.payloadHash,
      workId: workId,
      request: request,
    );
  }

  Future<String> claim(DesktopPhoneRequest saved) async {
    final id = saved.planId;
    if (!await store.confirm(id)) throw LocalRpcError.conflict;
    final owner = ExecutorGeneration(
      engineBootId: _boot,
      generation: ++_generation,
    ).wire;
    final claim = await store.claimNext(
      planId: id,
      executorGeneration: owner,
      expectedPayloadHash: saved.payloadHash,
    );
    final step = _step(saved.request, saved.workId);
    if (!claim.granted ||
        claim.claimedBy != owner ||
        claim.stepIndex != 0 ||
        claim.operationId != step.operationId(id) ||
        claim.specJson != CanonicalJson.encode(step.payload)) {
      throw LocalRpcError.conflict;
    }
    return owner;
  }

  Future<WriteLedgerPartnerRow?> _receipt(String id) => (db.select(
    db.writeLedgerPartner,
  )..where((r) => r.operationId.equals('plan:$id:0'))).getSingleOrNull();

  Future<bool> hasReceipt(String id) async => await _receipt(id) != null;

  WorkActionReceipt applied(
    DesktopPhoneRequest saved,
    Object? version,
    Object? rev,
    Object? phase,
  ) {
    final request = saved.request;
    return WorkActionReceipt.parse({
      'id': request.id,
      'fingerprint': request.fingerprint,
      'status': WorkActionStatus.applied.name,
      'workId': reference(target(saved)),
      'version': version,
      'rev': rev,
      'phase': phase,
    }, request);
  }

  /// 重读当次工作操作的持久凭据，并对照提交时实际回读的摘要。
  /// 此后用户再次改要求或转入历史，不能用最新版本冒充这次办理的版本。
  Future<WorkActionReceipt> result(
    PlanRow plan,
    DesktopPhoneRequest saved,
  ) async {
    final request = saved.request;
    final status = switch (plan.status) {
      'proposed' => WorkActionStatus.pending,
      'cancelled' => WorkActionStatus.declined,
      'superseded' => WorkActionStatus.stale,
      'failed' => WorkActionStatus.failed,
      'completed' => WorkActionStatus.applied,
      _ => throw LocalRpcError.invalidResult,
    };
    final receipt = await _receipt(plan.id);
    if (status != WorkActionStatus.applied) {
      if (receipt != null) throw LocalRpcError.invalidResult;
      return WorkActionReceipt.status(WorkActionFrame.query(request), status);
    }
    final local = target(saved);
    final op = operation(plan.id);
    final mutation =
        await (db.select(db.workReceipts)..where(
              (r) =>
                  r.accountKey.equals(scope.account) &
                  r.personaKey.equals(scope.persona) &
                  r.workId.equals(local) &
                  r.commandId.equals(op),
            ))
            .getSingleOrNull();
    if (mutation == null ||
        mutation.outcome != 'applied' ||
        receipt == null ||
        receipt.status != 'committed' ||
        receipt.recordIdsJson != CanonicalJson.encode([local])) {
      throw LocalRpcError.invalidResult;
    }
    final pause = request.kind == WorkActionKind.pause;
    final verified = applied(
      saved,
      mutation.recordVersion,
      (request.rev ?? 0) + (pause ? 0 : 1),
      pause ? 'paused' : 'active',
    );
    if (receipt.readBackHash != _receiptHash(verified)) {
      throw LocalRpcError.invalidResult;
    }
    return verified;
  }
}
