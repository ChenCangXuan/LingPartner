/// 派活目标宿主解析、宿主配套包三态核对与本地模型/档位钉住探针（契约 `02` §2.4.1、§2.4.4；`06` §6.2.9）。
library;

import '../../../core/config/keystore_secret_store.dart';
import '../../../core/config/router_settings.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/worker_assignment_store.dart';
import '../../../remote/host_link.dart';
import '../../../worker/partner_workspace_store.dart';
import '../../../worker/workspace_resolver.dart';
import '../../process_model_client.dart';
import '../host_kit_probe.dart';

/// 投递失败的异常标识：类型名 + 宿主侧错误码（有就带上）。
///
/// 只进本地投递记录与日志，**不进工具结果、不进用户可见文本**
/// （`09` 证据纪律；投递记录这一列没有任何界面读它）。
String assignmentErrorKindOf(Object error) {
  final String type = error.runtimeType.toString();
  final String? hostCode = hostErrorCodeOf(error);
  return hostCode == null ? type : '$type($hostCode)';
}

/// 宿主解析结果（契约 `02` §2.4.1）。
enum AssignmentHostOutcome {
  /// 目标宿主已确定。
  resolved,

  /// 目标宿主不可达（无从判定 / 没有登记行）。
  unreachable,

  /// 入参与登记行不是同一台宿主。
  mismatch,

  /// 工作区说法匹配不上登记行（带候选清单，**不建工作线行**）。
  workspaceUnresolved,

  /// 工作区说法匹配到多条登记行（带候选清单，**不猜**）。
  workspaceAmbiguous,
}

/// 宿主解析的结论。
class AssignmentHostResolution {
  const AssignmentHostResolution({
    required this.outcome,
    this.targetHost,
    this.requestedHost,
    this.expectedHost,
    this.message = '',
    this.input = '',
    this.candidates = const <WorkspaceCandidate>[],
    this.resolvedWorkspaceId,
    this.matchedBy = '',
  });

  final AssignmentHostOutcome outcome;

  /// 已确定的目标宿主（落库用）。
  final String? targetHost;

  /// 工具入参里的宿主。
  final String? requestedHost;

  /// 登记行上的宿主。
  final String? expectedHost;

  /// 人读的原因（不含任何正文）。
  final String message;

  /// 入参里的原始工作区说法（没给区时是空串）。
  final String input;

  /// 匹配不上 / 有歧义时交回去的候选清单（给人挑）。
  final List<WorkspaceCandidate> candidates;

  /// 解析出来的引擎工作区 id（命中唯一时才有；空 = 没给区，交给服务层的默认区解析）。
  final String? resolvedWorkspaceId;

  /// 命中方式：engine-id | path | key | basename | default | sole。
  final String matchedBy;
}

/// 候选清单的人话串（最多列 6 条，超出补「等 N 个」）。
String _workspaceCandidatesText(List<WorkspaceCandidate> candidates) {
  if (candidates.isEmpty) return '';
  final List<WorkspaceCandidate> shown =
      candidates.take(6).toList(growable: false);
  final StringBuffer buffer = StringBuffer();
  for (int i = 0; i < shown.length; i++) {
    if (i > 0) buffer.write('、');
    final WorkspaceCandidate candidate = shown[i];
    final String name = candidate.key.trim().isEmpty
        ? candidate.engineWorkspaceId
        : candidate.key.trim();
    final String path = candidate.path.trim();
    buffer.write(path.isEmpty ? name : '$name（$path）');
  }
  if (candidates.length > shown.length) {
    buffer.write(' 等 ${candidates.length} 个');
  }
  return buffer.toString();
}

/// 没匹配上工作区时的人话（含候选清单）。
String _unresolvedWorkspaceMessage(
  String input,
  List<WorkspaceCandidate> candidates,
) {
  if (candidates.isEmpty) {
    return '还没有登记任何工作区。请先在设置里添加一个工作区。';
  }
  return '没找到工作区「$input」。当前可用的有：'
      '${_workspaceCandidatesText(candidates)}。'
      '请改用其中之一的名字、磁盘路径或工作区 id。';
}

/// 匹配到多条工作区时的人话（含候选清单）。
String _ambiguousWorkspaceMessage(
  String input,
  List<WorkspaceCandidate> candidates,
) {
  if (candidates.isEmpty) {
    return '还没有登记任何工作区。请先在设置里添加一个工作区。';
  }
  final String who = input.trim().isEmpty ? '现在这个说法' : '「$input」';
  return '$who 同时匹配到 ${candidates.length} 个工作区：'
      '${_workspaceCandidatesText(candidates)}。'
      '请写完整路径或工作区 id。';
}

/// 派活宿主与环境前置核对协作者。
class AssignmentHostResolver {
  AssignmentHostResolver({
    required this.store,
    required this.workspaceStoreOf,
    required this.isRemoteAvailableOf,
    this.activeHostIdProvider,
    this.hostKitProbe,
    this.modelPinProbe,
  });

  final WorkerAssignmentStore store;
  final PartnerWorkspaceStore Function() workspaceStoreOf;
  final bool Function() isRemoteAvailableOf;
  final String? Function()? activeHostIdProvider;
  final HostKitProbePort? hostKitProbe;
  final Future<bool> Function(String modelId)? modelPinProbe;

  /// 解析派活目标宿主（契约 `02` §2.4.1）。
  ///
  /// ## 三处必须同一台宿主
  ///
  /// 工具入参 `host`、落库的 `worker_assignments.host_id`、工作区登记行
  /// `partner_workspaces.host_id`——任何一处对不上就是派到了别的机器上，
  /// 此时**返回 `host_workspace_mismatch`，不静默改选**。
  ///
  /// ## 缺省 host 怎么取
  ///
  /// 取**目标工作区登记行的 `host_id`**；未指定区且登记表为空或命中默认区时，
  /// 保持历史行为（无 host 时记活跃宿主或 NULL，有 host 但无从核对登记行时落不可达）。
  Future<AssignmentHostResolution> resolveHost({
    required String personaKey,
    String? workspace,
    String? host,
  }) async {
    final String requested = (host ?? '').trim();
    if (!isRemoteAvailableOf()) {
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.unreachable,
        requestedHost: requested.isEmpty ? null : requested,
        message: '远程宿主未连接',
      );
    }
    // 显式无项目不读取工作区默认值。指定了电脑仍需核实它是当前连接。
    if (workspace == '') {
      final active = activeHostIdProvider?.call()?.trim();
      if (requested.isNotEmpty && requested != active) {
        return AssignmentHostResolution(
          outcome: active == null || active.isEmpty
              ? AssignmentHostOutcome.unreachable
              : AssignmentHostOutcome.mismatch,
          requestedHost: requested,
          expectedHost: active,
          message: '当前连接未能确认指定电脑',
        );
      }
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.resolved,
        targetHost: active,
        resolvedWorkspaceId: '',
        matchedBy: 'no-project',
      );
    }
    if (workspace != null && workspace.trim().isEmpty) {
      return const AssignmentHostResolution(
        outcome: AssignmentHostOutcome.workspaceUnresolved,
        message: '工作区不能只有空白字符',
      );
    }
    final String rawWorkspace = (workspace ?? '').trim();

    // 登记表全量行：解析「区 id / 区名 / 磁盘路径」三种说法都要用它。
    final List<WorkspaceEntry> entries = await workspaceStoreOf().listFor(
      personaKey,
    );

    // 登记表一条都没有 → 无从核对登记行：保持历史行为（照常建账、如实记不可达）。
    if (entries.isEmpty) {
      if (rawWorkspace.isEmpty) {
        if (requested.isEmpty) {
          final String? activeHost = activeHostIdProvider?.call()?.trim();
          return AssignmentHostResolution(
            outcome: AssignmentHostOutcome.resolved,
            targetHost: (activeHost != null && activeHost.isNotEmpty)
                ? activeHost
                : null,
          );
        }
        // 给了宿主却无从核对登记行 → 三处一致无法判定 → 不猜，落不可达。
        return AssignmentHostResolution(
          outcome: AssignmentHostOutcome.unreachable,
          requestedHost: requested,
          message: '未指定工作区，无从核对宿主登记行',
        );
      }
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.unreachable,
        requestedHost: requested.isEmpty ? null : requested,
        message: '还没有登记任何工作区。请先在设置里添加一个工作区。',
      );
    }

    // 有登记行 → 交给纯函数解析器归一（先精确后模糊，命中即停，命中多条不猜）。
    final WorkspaceResolution resolution = resolveWorkspaceInput(
      input: rawWorkspace.isEmpty ? null : rawWorkspace,
      entries: entries,
    );

    if (resolution is WorkspaceAmbiguous) {
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.workspaceAmbiguous,
        input: resolution.input,
        candidates: resolution.candidates,
        message: _ambiguousWorkspaceMessage(
          resolution.input,
          resolution.candidates,
        ),
      );
    }
    if (resolution is WorkspaceUnresolved) {
      // 空输入且多区无默认 → 同样说不清是哪个，按歧义交回候选。
      if (resolution.emptyInput) {
        return AssignmentHostResolution(
          outcome: AssignmentHostOutcome.workspaceAmbiguous,
          input: resolution.input,
          candidates: resolution.candidates,
          message: _ambiguousWorkspaceMessage(
            resolution.input,
            resolution.candidates,
          ),
        );
      }
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.workspaceUnresolved,
        input: resolution.input,
        candidates: resolution.candidates,
        message: _unresolvedWorkspaceMessage(
          resolution.input,
          resolution.candidates,
        ),
      );
    }

    final WorkspaceResolved hit = resolution as WorkspaceResolved;

    // 已命中真实默认区也要核对宿主，并传递当前身份，不能回退到旧缓存。
    // 命中唯一 → 按解析出来的引擎 id 核登记行（一个字的校验都不弱化）。
    final String engineId = hit.entry.engineWorkspaceId;
    final List<PartnerWorkspaceRow> rows = await store
        .findWorkspaceRowsByEngineId(personaKey, engineId);
    if (rows.isEmpty) {
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.unreachable,
        requestedHost: requested.isEmpty ? null : requested,
        message: '工作区 $engineId 没有登记行',
        resolvedWorkspaceId: engineId,
        matchedBy: hit.matchedBy,
      );
    }
    final Set<String> hosts = <String>{
      for (final PartnerWorkspaceRow r in rows) r.hostId,
    };
    final active = activeHostIdProvider?.call()?.trim();
    if (active != null &&
        active.isNotEmpty &&
        (!hosts.contains(active) ||
            requested.isNotEmpty && requested != active)) {
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.mismatch,
        expectedHost: hosts.join(', '),
        requestedHost: requested.isEmpty ? active : requested,
        message: '当前连接与指定工作区或电脑不一致',
        resolvedWorkspaceId: engineId,
        matchedBy: hit.matchedBy,
      );
    }
    if (requested.isNotEmpty) {
      if (!hosts.contains(requested)) {
        return AssignmentHostResolution(
          outcome: AssignmentHostOutcome.mismatch,
          requestedHost: requested,
          expectedHost: hosts.join(', '),
          message: '入参宿主与工作区登记行的宿主不是同一台',
          resolvedWorkspaceId: engineId,
          matchedBy: hit.matchedBy,
        );
      }
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.resolved,
        targetHost: requested,
        requestedHost: requested,
        resolvedWorkspaceId: engineId,
        matchedBy: hit.matchedBy,
      );
    }
    if (hosts.length > 1) {
      // 多个登记行分属不同宿主 → 不静默改选（契约 `02` §2.4.1）。
      return AssignmentHostResolution(
        outcome: AssignmentHostOutcome.mismatch,
        expectedHost: hosts.join(', '),
        message: '工作区登记行分属多台宿主，不静默改选',
        resolvedWorkspaceId: engineId,
        matchedBy: hit.matchedBy,
      );
    }
    return AssignmentHostResolution(
      outcome: AssignmentHostOutcome.resolved,
      targetHost: hosts.single,
      resolvedWorkspaceId: engineId,
      matchedBy: hit.matchedBy,
    );
  }

  /// 宿主配套包三态核对：不通就同步拒绝（契约 `06` §6.2.9 归口段）。
  ///
  /// 探针为空、返回 null 或抛异常时一律放行，交回既有 unreachable 路径。
  Future<Map<String, Object?>?> rejectIfHostKitNotReady() async {
    final HostKitProbePort? probe = hostKitProbe;
    // 装配层没注入探针时放行（生产路径一定注入，见 assignment_assembly.dart）。
    if (probe == null) return null;

    HostKitSnapshot? snap;
    try {
      snap = await probe.read();
    } catch (_) {
      // 探针自身抛错 = 链路类失败：不阻断，交回既有的 unreachable 路径。
      return null;
    }
    // 链路类失败：不阻断。
    if (snap == null) return null;
    // 没发现问题（配套包已装且生效）→ 放行。
    if (snap.failureCode == null) return null;

    return <String, Object?>{
      'outcome': 'dispatch_failed',
      'dispatchFailureCode': snap.failureCode,
      'hostKitState': snap.state.wire,
      'kind': 'remote',
      'message': snap.message,
      if (snap.requiredRange != null) 'requiredRange': snap.requiredRange,
      if (snap.foundVersion != null) 'foundVersion': snap.foundVersion,
    };
  }

  /// 模型是否真的钉住了：真路由配置不可读时诚实返回 false。
  ///
  /// `ProcessModelClient.cached` 已经是可用客户端时直接为真；否则要求路由配置
  /// 与 apiKey 都齐全。任何异常都按没钉住处理（fail-closed，不影响派活本身）。
  Future<bool> probeModelPin(String modelId) async {
    final Future<bool> Function(String modelId)? probe = modelPinProbe;
    if (probe != null) return probe(modelId);
    try {
      if (ProcessModelClient.cached != null) return true;
      final RouterSettings settings = RouterSettings(
        secrets: KeystoreSecretStore(),
      );
      final (config: config,apiKey: apiKey) = await settings.readModelAccess();
      if (config == null || config.defaultModelId.trim().isEmpty) return false;

      return apiKey != null && apiKey.trim().isNotEmpty;
    } on Object {
      return false;
    }
  }

  /// 思考强度档位是否真的钉住了。
  Future<bool> probeEffortPin(String? modelId, String effort) async {
    final String trimmed = effort.trim();
    if (trimmed.isEmpty) return false;
    try {
      final RouterSettings settings = RouterSettings(
        secrets: KeystoreSecretStore(),
      );
      final (config: config,apiKey: apiKey) = await settings.readModelAccess();
      if (config == null || config.defaultModelId.trim().isEmpty) {
        return false;
      }
      if (ProcessModelClient.cached == null) {

        if (apiKey == null || apiKey.trim().isEmpty) return false;
      }
      if (config.supportedEfforts.isNotEmpty) {
        return config.supportedEfforts.contains(trimmed);
      }
      return true;
    } on Object {
      return false;
    }
  }
}
