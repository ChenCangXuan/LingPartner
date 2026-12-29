part of 'partner_chat_runner_bridge.dart';

extension _PartnerChatReportFeed on PartnerChatRunnerBridge {
  void _startReportFeed(PartnerDataLayer layer, DshClient client) {
    final WorkerAssignmentStore store = WorkerAssignmentStore(
      db: layer.partnerDatabase,
    );
    DshClient? resolveClient() => services.client ?? client;
    final ReportTrafficBudget sharedBudget = ReportTrafficBudget();
    final Map<String, StewardUndeliveredReplay> replays =
        <String, StewardUndeliveredReplay>{};
    final LegacyWorkLinkage? legacyWorkLinkage = LegacyWorkLinkage.forLayer(
      layer,
      identity: AppRuntimeContainer.instance.assignmentWorkIdentity,
      clock: DateTime.now,
    );
    int feedIndex = 0;
    for (final String feedPersonaKey in layer.personaKeys) {
      final ReportIngest ingest = ReportIngest(
        store: store,
        hostIdOf: () => activeReportHost(services.remotePort, resolveClient()),
        generationOf: () => services.remotePort?.generation,
        lookup: DshStartupSessionLookup.dynamic(
          resolveClient,
          directory: () => services.remotePort?.sessionDirectory,
        ),
        personaKey: feedPersonaKey,
        personaScope: feedPersonaKey,
        includeUnmanagedSessions: true,
        unmanagedIdleCutoff: const Duration(hours: 1),
        unmanagedInitialMaxPages: 1,
        budget: sharedBudget,
        label: 'conversation#${feedIndex++}',
        legacyWorkLinkage: legacyWorkLinkage,
        onAutoCompleteLinkedTask: (taskId, assignmentId) =>
            completeLegacyUnboundLinkedTask(
              layer.taskDatabase,
              taskId,
              sourceId: assignmentId,
              at: DateTime.now(),
            ),
      );
      final StewardGate steward = StewardGate.ensure();
      final StewardUndeliveredReplay undelivered = replays.putIfAbsent(
        feedPersonaKey,
        () => StewardUndeliveredReplay.forProduction(
          db: layer.partnerDatabase,
          gate: steward,
          inbox: AttentionInbox.instance,
          personaKey: feedPersonaKey,
          ledger: StewardUndeliveredLedger(),
          hostIdOf: () => services.remotePort?.activeHostId ?? '',
        ),
      );
      final StewardTurnGate turnGuard = StewardTurnGate.production(
        portOf: () => AppRuntimeContainer.instance.remoteSessionPort,
        observerOf: () => prefs_watchers.hostSessionObserverInstance,
      );
      ReportInboxFeed.ensureStarted(
        personaKey: feedPersonaKey,
        turnGate: turnGuard,
        inbox: AttentionInbox.instance,
        dataScope: ReportInboxFeed.dataScopeOf(layer.partnerDatabase),
        ownershipOf: (IngestResult result) =>
            ReportIngest.resolveOwnership(store, result),
        staleUnmanagedCutoff: const Duration(hours: 2),
        stewardGate: (String sessionId, {required bool terminal}) {
          if (terminal) steward.noteTurnSettled(sessionId);
          return steward.decide(
            sessionId: sessionId,
            eventClass: terminal
                ? StewardEventClass.terminal
                : StewardEventClass.progress,
          );
        },
        undelivered: undelivered,
        drain: () async {
          if (resolveClient() == null) return const <IngestResult>[];
          return ingest.drainForDelivery();
        },
        drainSessions: (Set<String> sessionIds) async {
          if (resolveClient() == null) return const <IngestResult>[];
          return ingest.drainForDelivery(targetSessionIds: sessionIds);
        },
        reportStateOf: (String assignmentId) async {
          final WorkerAssignmentRow? row = await store.findById(assignmentId);
          return row?.latestReportState;
        },
        sourceLabelOf: reportSourceLabelFrom(layer.partnerDatabase),
        modelClientOf: () => meterProcessClient(
          ensure: () => ProcessModelClient.ensure(
            RouterSettings(secrets: KeystoreSecretStore()),
          ),
          store: TokenUsageStore(layer.partnerDatabase),
          caller: TokenUsageCaller.contextSummary,
        ),
        onReconnectWindow: rescanGlobalHostAsks,
        onReconnectWindowAsync: () async {
          final DshClient? live = resolveClient();
          if (live == null) return;
          await flushPendingProgressNudgeMinutes(live);
        },
      );
    }
  }
}
