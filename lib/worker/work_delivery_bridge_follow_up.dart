part of 'work_delivery_bridge.dart';

extension WorkDeliveryBridgeFollowUp on WorkDeliveryBridge {
  /// 串行执行一轮：先处理已登记材料，再按当前注入时间扫描持久工作跟进。
  ///
  /// 身份缺失、来源变更或任务不再存活时不会凭旧授权发动作。通知只交给
  /// [display] 登记候选，真实展示回执由下一次扫描按同一动作号复核。
  Future<WorkFollowUpCycleReport> runFollowUpTick({
    required DateTime now,
    required OwnerDisplayPort display,
    int limit = 16,
  }) {
    late final Future<WorkFollowUpCycleReport> result;
    result = _queue.then((_) => _runFollowUpTick(now, display, limit));
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<WorkFollowUpCycleReport> _runFollowUpTick(
    DateTime now,
    OwnerDisplayPort display,
    int limit,
  ) async {
    final proof = await _resolveProof();
    if (proof == null) {
      return const WorkFollowUpCycleReport(verified: false);
    }

    // Pending reports may have registered their original after the last event.
    // Apply those first so verification and closure can become due in this tick.
    await _processBatch(limit < 1 ? 1 : limit);
    if (!_sameProof(proof)) {
      return const WorkFollowUpCycleReport(verified: false);
    }

    final rows =
        await (database.select(database.assignmentWorkBindings)..where(
                (row) =>
                    row.accountKey.equals(proof.verified.account) &
                    row.provider.equals('dsh') &
                    row.sourceAccount.equals(proof.verified.account) &
                    row.device.equals(proof.verified.device) &
                    row.service.equals(proof.verified.service) &
                    row.revokedAtMicros.isNull(),
              ))
              .get()
          ..sort((left, right) {
            final work = left.workId.compareTo(right.workId);
            if (work != 0) return work;
            final persona = left.personaKey.compareTo(right.personaKey);
            if (persona != 0) return persona;
            return left.assignmentId.compareTo(right.assignmentId);
          });

    final registry = await _registry;
    final visited = <WorkKey>{};
    var works = 0;
    var actions = 0;
    var confirmed = 0;
    var unknown = 0;
    var rejected = 0;
    var failed = 0;

    for (final row in rows) {
      if (!_sameProof(proof)) break;
      final work = (
        scope: (account: row.accountKey, persona: row.personaKey),
        workId: row.workId,
      );
      if (visited.contains(work)) continue;
      AssignmentWorkRuntimeLease? lease;
      try {
        final binding = AssignmentWorkBinding(
          database: database,
          identity: _identity,
          current: _current,
          clock: _clock,
          delivery: support,
        );
        lease = await binding.deliveryRuntimeFor(
          bindingRow: row,
          verified: proof.verified,
        );
      } on Object {
        failed++;
        continue;
      }
      if (lease == null || !_sameProof(proof)) continue;
      try {
        final state = await lease.opened.runtime.read(work);
        if (state == null) continue;
        visited.add(work);
        works++;
        final results = await lease.opened.runtime.advance(
          work,
          now,
          collector: _RegisteredMaterialCollector(
            registry: registry,
            work: work,
            revision: state.current.rev,
          ),
          display: display,
          limit: limit,
        );
        final report = WorkFollowUpCycleReport.fromResults(
          results,
          verified: true,
        );
        actions += report.actions;
        confirmed += report.confirmed;
        unknown += report.unknown;
        rejected += report.rejected;
      } on Object {
        failed++;
        visited.add(work);
        works++;
      }
    }

    return WorkFollowUpCycleReport(
      verified: _sameProof(proof),
      works: works,
      actions: actions,
      confirmed: confirmed,
      unknown: unknown,
      rejected: rejected,
      failed: failed,
    );
  }
}
