/// `partner.sync` 增量同步客户端的启动与异常复位（`remote_session_bootstrap.dart` 的拆分部分）。
///
/// 旧主机的自动重连重试已退役：启动失败只解绑本轮绑定，等页面上的显式动作重新建连。
part of 'remote_session_bootstrap.dart';

/// 进程级 `partner.sync` 增量同步客户端（宿主声明 `sync` 能力时激活）。
PartnerSyncClient? _partnerSyncClient;
void _stopPartnerSyncClient() {
  final PartnerSyncClient? existing = _partnerSyncClient;
  _partnerSyncClient = null;
  if (existing != null) unawaited(existing.stop());
}

Future<void> _startPartnerSyncIfSupported(
  RemoteSessionPort? port,
  DshClient client,
  PartnerDataLayer layer,
) async {
  _stopPartnerSyncClient();
  if (port == null || !port.partnerCapabilities.sync) return;
  final RemoteHostSession? session = _hostSessionOf(client);
  if (session == null || session.isClosed) return;
  final String hostId = port.activeHostId ?? '';
  if (hostId.isEmpty) return;

  PartnerSyncClient? syncClient;
  try {
    // 先确保水位线协调器已持久化水合完成，再启动 partner.sync，消除冷启与首包竞态。
    await ensureMissionControlSyncConfigured(layer);
    if (!identical(_wiredConnectedClient, client) ||
        !identical(_wiredHostSession, session) ||
        session.isClosed) {
      return;
    }

    final PartnerDatabase db = layer.partnerDatabase;
    final HostSessionMirrorStore mirrorStore = HostSessionMirrorStore(db: db);
    final File cursorFile = File(
      p.join(layer.filesDir, 'runtime', 'partner_sync_cursor.json'),
    );
    syncClient = PartnerSyncClient(
      hostId: hostId,
      capabilities: port.partnerCapabilities,
      transport: RemoteTunnelSyncTransport(session),
      cursorStore: FilePartnerSyncCursorStore(cursorFile),
      readLocalReportCursor: (String sessionId) async {
        final key = reportCursorKey(sessionId, hostId: hostId);
        final row = await (db.select(db.reportCursors)
              ..where((t) => t.sessionId.equals(key)))
            .getSingleOrNull();
        return row?.lastProcessedSeq ?? -1;
      },
      onPullSessionReports: (Map<String, int> targetReportSeqs) async {
        final Set<String> targetIds = targetReportSeqs.keys
            .map((String id) => id.trim())
            .where((String id) => id.isNotEmpty)
            .toSet();
        for (final String key in layer.personaKeys) {
          await ReportInboxFeed.forPersona(
            key,
          )?.tick(targetSessionIds: targetIds.isEmpty ? null : targetIds);
        }
      },
      onApplyDelta: (PartnerSyncDelta delta) async {
        port.sessionDirectory.applySyncDelta(delta);
        for (final PartnerSyncSessionChange change in delta.sessions) {
          if (change.removed) continue;
          await mirrorStore.upsertMirror(
            sessionId: change.sessionId,
            hostId: hostId,
            title: change.title,
            dispatchedParentId: delta.dispatchParents[change.sessionId],
            activity: change.running ? 'working' : 'idle',
            handedOffToSessionId: delta.handoffs[change.sessionId],
            touchObservedIfUnchanged: false,
          );
        }
        for (final PartnerSyncMissionAck syncAck in delta.missionAcks) {
          await MissionControlSyncCoordinator.shared.applyAck(
            MissionAck(
              rootSessionId: syncAck.rootSessionId,
              uptoReportSeq: syncAck.uptoReportSeq,
              action: MissionAckAction.parseOrDefault(syncAck.action),
              origin: MissionAckOrigin.parseOrDefault(
                syncAck.origin,
                fallback: MissionAckOrigin.desktopSync,
              ),
              at: syncAck.at,
            ),
          );
        }
      },
      onFallbackDirectoryReconcile: ({
        required DateTime? sinceUpdatedAt,
        required String reason,
      }) async {
        await port.sessionDirectory.sessionsUpdatedSince(sinceUpdatedAt);
        for (final String key in layer.personaKeys) {
          await ReportInboxFeed.forPersona(key)?.tick();
        }
      },
    );
    _partnerSyncClient = syncClient;
    await syncClient.start();
  } on Object catch (error) {
    AppLogger.instance.w(
      'partner.sync 启动失败 type=${error.runtimeType}',
      tag: LogTag.ipc,
    );
    if (syncClient != null && identical(_partnerSyncClient, syncClient)) {
      _stopPartnerSyncClient();
    }
    // 失败不再自动重试：只清掉本轮绑定，等页面上的显式动作重新建连。
    if (identical(_wiredConnectedClient, client) &&
        identical(_wiredHostSession, session)) {
      _wiredHostSession = null;
    }
  }
}
