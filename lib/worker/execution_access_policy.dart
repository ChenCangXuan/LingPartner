/// 跨目录读写授权与派发启动目录决策。
///
/// 长期职责（[mandate]）与启动目录只决定选人、起步位置与检索排序；
/// 实际读写权限来自用户在真实环境授予的权限：`full` 可跨目录读写，
/// `read` 只读。被拒绝的写入如实失败，绝不改写到默认办公目录，
/// 一次性跨目录目标也不并入常驻监听根。
library;

enum ExecutionAccessMode { full, read }

/// 一次读写判定的结论。被拒时带上如实失败码，路径保持用户指定值。
final class ExecutionAccessDecision {
  const ExecutionAccessDecision._({
    required this.allowed,
    required this.path,
    required this.usedDefaultWorkspace,
    this.failureCode,
  });

  const ExecutionAccessDecision.allowed(String path)
    : this._(allowed: true, path: path, usedDefaultWorkspace: false);

  const ExecutionAccessDecision.denied(String code, {String path = ''})
    : this._(
        allowed: false,
        path: path,
        usedDefaultWorkspace: false,
        failureCode: code,
      );

  final bool allowed;
  final String path;

  /// 是否改用了默认办公目录读写目标；跨目录授权下恒为 false。
  final bool usedDefaultWorkspace;
  final String? failureCode;
}

/// 一个派发分支的启动要求。`requiredRoot` 非空表示必须在该目录启动。
final class ExecutionDispatchBranch {
  const ExecutionDispatchBranch({
    required this.id,
    this.requiredRoot,
    this.startDirectory,
  });

  final String id;
  final String? requiredRoot;
  final String? startDirectory;
}

/// 单个分支的启动结论。必需目录不可用时如实失败，不改道。
final class ExecutionDispatchDecision {
  const ExecutionDispatchDecision._({
    required this.branchId,
    required this.launched,
    required this.launchDirectory,
    required this.usedFallbackDirectory,
    this.failureCode,
  });

  const ExecutionDispatchDecision.launched(
    String branchId,
    String directory, {
    bool fallback = false,
  }) : this._(
         branchId: branchId,
         launched: true,
         launchDirectory: directory,
         usedFallbackDirectory: fallback,
       );

  const ExecutionDispatchDecision.failed(String branchId, String code)
    : this._(
        branchId: branchId,
        launched: false,
        launchDirectory: null,
        usedFallbackDirectory: false,
        failureCode: code,
      );

  final String branchId;
  final bool launched;
  final String? launchDirectory;
  final bool usedFallbackDirectory;
  final String? failureCode;
}

/// 一次派发的全部启动结论。
final class ExecutionDispatchPlan {
  ExecutionDispatchPlan(List<ExecutionDispatchDecision> decisions)
    : decisions = List<ExecutionDispatchDecision>.unmodifiable(decisions);

  final List<ExecutionDispatchDecision> decisions;

  /// 是否有分支被悄悄改到别的目录启动。
  bool get launchedElsewhere =>
      decisions.any((d) => d.launched && d.usedFallbackDirectory);

  ExecutionDispatchDecision? decisionFor(String branchId) {
    for (final decision in decisions) {
      if (decision.branchId == branchId) return decision;
    }
    return null;
  }
}

/// 用户授予的执行权限加上本人/本机事实。判定是纯函数，不读文件系统；
/// 目录是否存在由调用方通过 [ExecutionAccessGrant.planDispatch] 的
/// `isAvailable` 传入。
final class ExecutionAccessGrant {
  const ExecutionAccessGrant({
    required this.mode,
    this.mandate = '',
    this.startupDirectory = '',
    this.defaultWorkspace = '',
    this.businessRoots = const <String>[],
    this.watchRoots = const <String>[],
  });

  final ExecutionAccessMode mode;
  final String mandate;
  final String startupDirectory;
  final String defaultWorkspace;

  /// 业务工作区列表。只影响选人与检索排序，不构成读写权限。
  final List<String> businessRoots;

  /// 已授权常驻观察根。一次跨目录读写不会扩充它。
  final List<String> watchRoots;

  bool get canWrite => mode == ExecutionAccessMode.full;

  ExecutionAccessDecision resolveRead(String target) =>
      _resolve(target, write: false);

  ExecutionAccessDecision resolveWrite(String target) =>
      _resolve(target, write: true);

  /// 本次操作之后的常驻监听根：跨目录读写不自动追加目标目录。
  List<String> watchRootsAfter(String target) =>
      List<String>.unmodifiable(watchRoots);

  ExecutionAccessDecision _resolve(String target, {required bool write}) {
    final String path = target.trim();
    if (path.isEmpty) {
      return const ExecutionAccessDecision.denied('invalid-target');
    }
    if (write && !canWrite) {
      return ExecutionAccessDecision.denied('read-only', path: path);
    }
    return ExecutionAccessDecision.allowed(path);
  }

  ExecutionDispatchPlan planDispatch(
    List<ExecutionDispatchBranch> branches, {
    required bool Function(String path) isAvailable,
  }) => ExecutionDispatchPlan(<ExecutionDispatchDecision>[
    for (final branch in branches) _decide(branch, isAvailable),
  ]);

  ExecutionDispatchDecision _decide(
    ExecutionDispatchBranch branch,
    bool Function(String path) isAvailable,
  ) {
    final String? required = branch.requiredRoot?.trim();
    if (required != null && required.isNotEmpty) {
      if (isAvailable(required)) {
        return ExecutionDispatchDecision.launched(branch.id, required);
      }
      // 指定启动目录不可用：如实失败，不改到别的目录或默认办公目录。
      return ExecutionDispatchDecision.failed(
        branch.id,
        'startup-root-unavailable',
      );
    }
    final String preferred = (branch.startDirectory ?? startupDirectory).trim();
    if (preferred.isNotEmpty && isAvailable(preferred)) {
      return ExecutionDispatchDecision.launched(branch.id, preferred);
    }
    final String office = defaultWorkspace.trim();
    if (office.isNotEmpty && isAvailable(office)) {
      return ExecutionDispatchDecision.launched(
        branch.id,
        office,
        fallback: true,
      );
    }
    return ExecutionDispatchDecision.failed(branch.id, 'no-startup-directory');
  }
}
