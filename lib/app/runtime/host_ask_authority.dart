/// 宿主审批与提问在真正回投前的授权核验。
///
/// 请求入桥时捕获连接、来源代次与时间。每次提交前重新检查同一条连接、
/// 同一主机和账号作用域、当前伙伴以及派工行、血缘根和真实绑定证据。
/// 普通手开会话保留既有手动路径，受管工作缺少可核实的归属时一律拒绝。
library;

import '../../core/partner/companion_profile.dart'
    show CompanionProfileStore;
import '../../data/db/databases.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../data/partner_data_layer.dart';
import '../../remote/host_ask_bridge.dart'
    show
        HostAskBridge,
        HostAskOrigin,
        HostAskRequest,
        HostAskResponseBinding;
import '../../remote/host_link.dart' show HostLinkState;
import '../../remote/remote_session_port.dart';
import '../../worker/assignment_work_identity.dart' show VerifiedWorkSource;
import 'app_runtime_container.dart';

typedef _RowProof = ({
  String id,
  String sessionId,
  String hostId,
  String personaKey,
  String kind,
  String createdAt,
  int reopenCount,
});

typedef _BindingProof = ({
  String assignmentId,
  String accountKey,
  String personaKey,
  String workId,
  String provider,
  String sourceAccount,
  String device,
  String service,
  String scope,
  String messageId,
  String messageDigest,
  String requestId,
  String authorityDigest,
  int createdAtMicros,
});

/// 生产入口与伙伴代答共用的一份应答授权器。
final class HostAskAuthority {
  const HostAskAuthority();

  static const HostAskAuthority instance = HostAskAuthority();

  /// 为一次宿主请求建立可在提交前复核的应答绑定。
  HostAskResponseBinding bindRequest(HostAskRequest request) => admission(
    sessionId: request.sessionId,
    origin: request.origin,
    requireManaged: false,
  );

  /// 建立一条授权核验。伙伴代答传 [requireManaged] 为 true，普通手动回投
  /// 由全局桥调用时允许无关联的手开会话沿用既有路径。
  HostAskAuthorizationAdmission admission({
    required String sessionId,
    required HostAskOrigin? origin,
    required bool requireManaged,
  }) => HostAskAuthorizationAdmission._(
    sessionId.trim(),
    origin,
    requireManaged,
  );
}

/// 一次请求从入桥到提交前的完整授权核验。
final class HostAskAuthorizationAdmission implements HostAskResponseBinding {
  HostAskAuthorizationAdmission._(
    this._sessionId,
    this._origin,
    this._requireManaged,
  ) : _context = _captureContext(_origin) {
    _initial = _inspect(_context, _sessionId, _origin, _requireManaged, true);
  }

  final String _sessionId;
  final HostAskOrigin? _origin;
  final bool _requireManaged;
  final _AskContext? _context;
  late final Future<_AdmissionView> _initial;

  /// 同步复核连接与来源是否仍为入桥时那一代。
  bool get stillAuthorized {
    final _AskContext? context = _context;
    return context != null && _sameContext(context);
  }

  @override
  Future<bool> verify() async {
    final _AskContext? context = _context;
    final HostAskOrigin? origin = _origin;
    if (context == null || origin == null || !_sameContext(context)) {
      return false;
    }
    try {
      final _AdmissionView initial = await _initial;
      if (!initial.allowed || !_sameContext(context)) return false;
      final _AdmissionView current = await _inspect(
        context,
        _sessionId,
        origin,
        _requireManaged,
        false,
      );
      return current.allowed &&
          _sameContext(context) &&
          initial.sameProofAs(current);
    } on Object {
      return false;
    }
  }
}

final class _AskContext {
  const _AskContext({
    required this.layer,
    required this.port,
    required this.bridge,
    required this.origin,
    required this.connection,
    required this.persona,
    required this.hostId,
    required this.accountScope,
    required this.server,
    required this.portGeneration,
    required this.muxGeneration,
    required this.identityGeneration,
  });

  final PartnerDataLayer layer;
  final RemoteSessionPort port;
  final HostAskBridge bridge;
  final HostAskOrigin origin;
  final Object connection;
  final String persona;
  final String hostId;
  final String accountScope;
  final String server;
  final int portGeneration;
  final Object muxGeneration;
  final int identityGeneration;
}

final class _AdmissionView {
  const _AdmissionView.denied()
    : allowed = false,
      ordinary = false,
      rootSessionId = '',
      rows = const <_RowProof>[],
      identity = null,
      bindings = const <_BindingProof>[];

  const _AdmissionView.ordinary()
    : allowed = true,
      ordinary = true,
      rootSessionId = '',
      rows = const <_RowProof>[],
      identity = null,
      bindings = const <_BindingProof>[];

  const _AdmissionView.managed({
    required this.rootSessionId,
    required this.rows,
    required this.identity,
    required this.bindings,
  }) : allowed = true,
       ordinary = false;

  final bool allowed;
  final bool ordinary;
  final String rootSessionId;
  final List<_RowProof> rows;
  final VerifiedWorkSource? identity;
  final List<_BindingProof> bindings;

  bool sameProofAs(_AdmissionView other) {
    if (ordinary != other.ordinary) return false;
    if (ordinary) return true;
    if (rootSessionId != other.rootSessionId ||
        rows.length != other.rows.length ||
        identity != other.identity ||
        bindings.length != other.bindings.length) {
      return false;
    }
    for (int i = 0; i < rows.length; i++) {
      if (rows[i] != other.rows[i]) return false;
    }
    for (final _BindingProof proof in bindings) {
      if (!other.bindings.contains(proof)) return false;
    }
    return true;
  }
}

final class _Lineage {
  const _Lineage.denied()
    : denied = true,
      ordinary = false,
      root = '',
      rows = const <WorkerAssignmentRow>[];

  const _Lineage.ordinary()
    : denied = false,
      ordinary = true,
      root = '',
      rows = const <WorkerAssignmentRow>[];

  const _Lineage.managed(this.root, this.rows)
    : denied = false,
      ordinary = false;

  final bool denied;
  final bool ordinary;
  final String root;
  final List<WorkerAssignmentRow> rows;
}

_AskContext? _captureContext(HostAskOrigin? origin) {
  if (origin == null || origin.connection == null) return null;
  final Object bridge = origin.bridge;
  if (bridge is! HostAskBridge || !bridge.isOriginCurrent(origin)) {
    return null;
  }
  final AppRuntimeContainer runtime = AppRuntimeContainer.instance;
  final PartnerDataLayer? layer = runtime.partnerDataLayer;
  final RemoteSessionPort? port = runtime.remoteSessionPort;
  if (layer == null || port == null) return null;
  final connection = port.client;
  final String persona = CompanionProfileStore.activePersonaKey.trim();
  final String hostId = origin.hostId.trim();
  final String accountScope = origin.accountScope.trim();
  if (connection == null ||
      !identical(connection, origin.connection) ||
      !identical(port, runtime.remoteSessionPort) ||
      port.state != HostLinkState.connected ||
      !port.isHostConnected ||
      port.isStorageScopeTemporary ||
      (port.activeHostId ?? '').trim() != hostId ||
      port.storageScope.trim() != accountScope ||
      persona.isEmpty ||
      !layer.personaKeys.contains(persona) ||
      hostId.isEmpty ||
      accountScope.isEmpty) {
    return null;
  }
  final Object? muxGeneration = connection.mux.generation;
  if (muxGeneration == null) return null;
  final int identityGeneration =
      runtime.assignmentWorkIdentity.authorizationGeneration;
  return _AskContext(
    layer: layer,
    port: port,
    bridge: bridge,
    origin: origin,
    connection: connection,
    persona: persona,
    hostId: hostId,
    accountScope: accountScope,
    server: port.account.serverUrl.toString(),
    portGeneration: port.generation,
    muxGeneration: muxGeneration,
    identityGeneration: identityGeneration,
  );
}

bool _sameContext(_AskContext context) {
  final _AskContext? now = _captureContext(context.origin);
  return now != null &&
      identical(now.layer, context.layer) &&
      identical(now.port, context.port) &&
      identical(now.bridge, context.bridge) &&
      identical(now.connection, context.connection) &&
      now.persona == context.persona &&
      now.hostId == context.hostId &&
      now.accountScope == context.accountScope &&
      now.server == context.server &&
      now.portGeneration == context.portGeneration &&
      identical(now.muxGeneration, context.muxGeneration) &&
      now.identityGeneration == context.identityGeneration;
}

Future<_AdmissionView> _inspect(
  _AskContext? context,
  String sessionId,
  HostAskOrigin? origin,
  bool requireManaged,
  bool initial,
) async {
  if (context == null ||
      origin == null ||
      sessionId.isEmpty ||
      !_sameContext(context)) {
    return const _AdmissionView.denied();
  }
  try {
    final PartnerDatabase db = context.layer.partnerDatabase;
    final _Lineage lineage = await db.transaction(
      () => _traceLineage(db, context, sessionId, origin.capturedAt, initial),
    );
    if (lineage.denied) return const _AdmissionView.denied();
    if (lineage.ordinary) {
      return requireManaged
          ? const _AdmissionView.denied()
          : const _AdmissionView.ordinary();
    }
    final VerifiedWorkSource? identity = await _verifiedIdentity(context);
    if (identity == null || !_sameContext(context)) {
      return const _AdmissionView.denied();
    }
    final List<_BindingProof>? bindings = await db.transaction(
      () => _bindingProofs(
        db,
        context,
        lineage.rows,
        identity,
        origin.capturedAt,
      ),
    );
    if (bindings == null || !_sameContext(context)) {
      return const _AdmissionView.denied();
    }
    final List<_RowProof> rows = <_RowProof>[
      for (final WorkerAssignmentRow row in lineage.rows)
        (
          id: row.id.trim(),
          sessionId: row.sessionId.trim(),
          hostId: (row.hostId ?? '').trim(),
          personaKey: row.personaKey.trim(),
          kind: row.kind.trim(),
          createdAt: row.createdAt,
          reopenCount: row.reopenCount,
        ),
    ]..sort((_RowProof a, _RowProof b) => a.id.compareTo(b.id));
    bindings.sort(_compareBindings);
    return _AdmissionView.managed(
      rootSessionId: lineage.root,
      rows: rows,
      identity: identity,
      bindings: bindings,
    );
  } on Object {
    return const _AdmissionView.denied();
  }
}

Future<_Lineage> _traceLineage(
  PartnerDatabase db,
  _AskContext context,
  String start,
  DateTime capturedAt,
  bool initial,
) async {
  final HostSessionMirrorStore mirrors = HostSessionMirrorStore(db: db);
  final DateTime capturedUtc = capturedAt.toUtc();
  final Map<String, WorkerAssignmentRow> rowsById =
      <String, WorkerAssignmentRow>{};
  final Set<String> terminalWithRow = <String>{};
  final Set<String> terminalWithoutRow = <String>{};
  final Set<String> seen = <String>{start};
  List<String> frontier = <String>[start];
  bool sawManagedMarker = false;
  bool traversed = false;
  for (int depth = 0; depth < 8 && frontier.isNotEmpty; depth++) {
    final List<String> next = <String>[];
    for (final String current in frontier) {
      final HostSessionMirrorRow? mirror = await mirrors.mirrorOf(current);
      final List<WorkerAssignmentRow> rawRows =
          await (db.select(db.workerAssignments)
                ..where((t) => t.sessionId.equals(current)))
              .get();
      if (rawRows.length > 1) return const _Lineage.denied();
      final WorkerAssignmentRow? row = rawRows.isEmpty ? null : rawRows.single;
      final String parent = mirror?.dispatchedParentId?.trim() ?? '';
      final String root = mirror?.rootSessionId?.trim() ?? '';
      final String handoff = mirror?.handedOffToSessionId?.trim() ?? '';
      if (mirror != null) {
        if (mirror.hostId.trim() != context.hostId) {
          return const _Lineage.denied();
        }
        if (handoff.isNotEmpty && handoff != current) {
          return const _Lineage.denied();
        }
        if (mirror.activity.trim() == 'idle' &&
            mirror.lastStopReason?.trim() == 'human_abort') {
          return const _Lineage.denied();
        }
      }
      if (row != null) {
        if (!_isLiveRow(row, context, capturedUtc, initial, current)) {
          return const _Lineage.denied();
        }
        rowsById[current] = row;
      }
      final List<String> links = <String>[
        if (mirror != null && parent.isNotEmpty && parent != current) parent,
        if (mirror != null && root.isNotEmpty && root != current) root,
      ];
      if (mirror != null &&
          (mirror.isSubagent == 1 ||
              mirror.hierarchyDepth > 0 ||
              links.isNotEmpty)) {
        sawManagedMarker = true;
      }
      if (links.isNotEmpty) {
        if (depth == 7) return const _Lineage.denied();
        traversed = true;
        for (final String link in links) {
          if (seen.add(link)) next.add(link);
        }
      } else if (row != null) {
        terminalWithRow.add(current);
      } else if (mirror != null) {
        terminalWithoutRow.add(current);
      }
    }
    frontier = next;
  }
  if (rowsById.isEmpty) {
    final List<PartnerSessionRow> selfBuilt =
        await (db.select(db.partnerSessions)
              ..where((t) => t.id.isIn(seen.toList())))
            .get();
    if (selfBuilt.isNotEmpty) return const _Lineage.denied();
    if (!sawManagedMarker && !traversed) return const _Lineage.ordinary();
    if (terminalWithRow.isNotEmpty || terminalWithoutRow.length != 1) {
      return const _Lineage.denied();
    }
    final String terminal = terminalWithoutRow.single;
    final HostSessionMirrorRow? terminalMirror = await mirrors.mirrorOf(
      terminal,
    );
    if (terminalMirror == null ||
        terminalMirror.hostId.trim() != context.hostId ||
        terminalMirror.isSubagent == 1 ||
        terminalMirror.hierarchyDepth != 0 ||
        _edgesFromMirror(terminalMirror, terminal).isNotEmpty) {
      return const _Lineage.denied();
    }
    return const _Lineage.ordinary();
  }
  if (terminalWithRow.length != 1) return const _Lineage.denied();
  for (final String terminal in terminalWithRow) {
    if (_edgesFromMirror(
      await mirrors.mirrorOf(terminal),
      terminal,
    ).isNotEmpty) {
      return const _Lineage.denied();
    }
  }
  final List<WorkerAssignmentRow> rows = rowsById.values.toList()
    ..sort((WorkerAssignmentRow a, WorkerAssignmentRow b) => a.id.compareTo(b.id));
  return _Lineage.managed(terminalWithRow.single, rows);
}

List<String> _edgesFromMirror(HostSessionMirrorRow? mirror, String current) {
  if (mirror == null) return const <String>[];
  final String parent = mirror.dispatchedParentId?.trim() ?? '';
  final String root = mirror.rootSessionId?.trim() ?? '';
  return <String>[
    if (parent.isNotEmpty && parent != current) parent,
    if (root.isNotEmpty && root != current) root,
  ];
}

bool _isLiveRow(
  WorkerAssignmentRow row,
  _AskContext context,
  DateTime capturedUtc,
  bool initial,
  String current,
) {
  final String sessionId = row.sessionId.trim();
  final String handedOff = row.handedOffToSessionId?.trim() ?? '';
  final String report = row.latestReportState?.trim() ?? '';
  final String? failure = row.dispatchFailureCode?.trim();
  if (sessionId != current ||
      row.id.trim().isEmpty ||
      row.kind != 'remote' ||
      row.personaKey.trim() != context.persona ||
      (row.hostId ?? '').trim() != context.hostId ||
      row.stopState != 'running' ||
      row.activity != 'working' ||
      row.archivedAt != null ||
      (failure != null && failure.isNotEmpty) ||
      report == 'completed' ||
      report == 'failed' ||
      (handedOff.isNotEmpty && handedOff != sessionId)) {
    return false;
  }
  final DateTime? created = DateTime.tryParse(row.createdAt);
  if (created == null || created.toUtc().isAfter(capturedUtc)) return false;
  if (initial && row.reopenCount > 0) {
    final DateTime? updated = DateTime.tryParse(row.updatedAt);
    if (updated == null || updated.toUtc().isAfter(capturedUtc)) return false;
  }
  return true;
}

Future<VerifiedWorkSource?> _verifiedIdentity(_AskContext context) async {
  final identity = AppRuntimeContainer.instance.assignmentWorkIdentity;
  if (identity.authorizationGeneration != context.identityGeneration) {
    return null;
  }
  final resolution = await identity.resolve();
  if (resolution.status != 'ready' ||
      resolution.identity == null ||
      resolution.generation != context.identityGeneration ||
      identity.authorizationGeneration != context.identityGeneration) {
    return null;
  }
  final user = await context.port.currentUser();
  if (user == null ||
      user.account.trim().isEmpty ||
      user.serverUrl != context.port.account.serverUrl ||
      identity.authorizationGeneration != context.identityGeneration ||
      !_sameContext(context)) {
    return null;
  }
  final VerifiedWorkSource source = resolution.identity!;
  final String account = source.account.trim();
  if (account.isEmpty ||
      account != user.account.trim() ||
      source.device.trim() != context.hostId ||
      source.service.trim() != context.accountScope) {
    return null;
  }
  final VerifiedWorkSource? current = identity.current();
  if (current != source) return null;
  return source;
}

Future<List<_BindingProof>?> _bindingProofs(
  PartnerDatabase db,
  _AskContext context,
  List<WorkerAssignmentRow> rows,
  VerifiedWorkSource identity,
  DateTime capturedAt,
) async {
  final int cutoff = capturedAt.toUtc().microsecondsSinceEpoch;
  final List<_BindingProof> out = <_BindingProof>[];
  for (final WorkerAssignmentRow row in rows) {
    final String assignmentId = row.id.trim();
    final List<AssignmentWorkBindingRow> existing = await (db.select(
      db.assignmentWorkBindings,
    )..where((t) => t.assignmentId.equals(assignmentId))).get();
    final List<WorkerDeliveryRow> deliveries = await (db.select(
      db.workerDeliveries,
    )..where((t) => t.assignmentId.equals(assignmentId))).get();
    for (final WorkerDeliveryRow delivery in deliveries) {
      final String raw = delivery.sideEffectStartedAt?.trim() ?? '';
      if (raw.isEmpty) continue;
      final DateTime? marker = DateTime.tryParse(raw);
      if (marker == null || marker.toUtc().isAfter(capturedAt.toUtc())) {
        return null;
      }
    }
    if (existing.isEmpty) continue;
    final List<_BindingProof> valid = <_BindingProof>[];
    for (final AssignmentWorkBindingRow binding in existing) {
      if (!_validBinding(binding, context, identity, cutoff)) continue;
      valid.add((
        assignmentId: binding.assignmentId.trim(),
        accountKey: binding.accountKey.trim(),
        personaKey: binding.personaKey.trim(),
        workId: binding.workId.trim(),
        provider: binding.provider.trim(),
        sourceAccount: binding.sourceAccount.trim(),
        device: binding.device.trim(),
        service: binding.service.trim(),
        scope: binding.scope.trim(),
        messageId: binding.messageId.trim(),
        messageDigest: binding.messageDigest.trim(),
        requestId: binding.requestId.trim(),
        authorityDigest: binding.authorityDigest.trim(),
        createdAtMicros: binding.createdAtMicros,
      ));
    }
    if (valid.isEmpty) return null;
    out.addAll(valid);
  }
  return out;
}

bool _validBinding(
  AssignmentWorkBindingRow binding,
  _AskContext context,
  VerifiedWorkSource identity,
  int cutoff,
) {
  final String account = identity.account.trim();
  return binding.revokedAtMicros == null &&
      binding.createdAtMicros <= cutoff &&
      binding.provider.trim() == 'dsh' &&
      binding.personaKey.trim() == context.persona &&
      binding.accountKey.trim() == account &&
      binding.sourceAccount.trim() == account &&
      binding.device.trim() == context.hostId &&
      binding.service.trim() == context.accountScope &&
      binding.assignmentId.trim().isNotEmpty &&
      binding.workId.trim().isNotEmpty &&
      binding.scope.trim().isNotEmpty &&
      binding.messageId.trim().isNotEmpty &&
      binding.messageDigest.trim().isNotEmpty &&
      binding.requestId.trim().isNotEmpty &&
      binding.authorityDigest.trim().isNotEmpty;
}

int _compareBindings(_BindingProof a, _BindingProof b) {
  final int byAssignment = a.assignmentId.compareTo(b.assignmentId);
  if (byAssignment != 0) return byAssignment;
  final int byWork = a.workId.compareTo(b.workId);
  if (byWork != 0) return byWork;
  return a.messageId.compareTo(b.messageId);
}
