/// 写链执行器的认领代次与回收规则（契约 `06` §6.1.3；W1）。
///
/// ## 这个文件解决什么问题
///
/// 契约 `06:107` 的原文要点：
/// > 执行器原子认领步骤，按稳定顺序路由目标域。`claimedBy` 保存本次认领的
/// > executorGeneration：每次启动/恢复产生新的 `engineBootId`，每次认领产生
/// > 单调递增代次，它不是可复用的进程名。新 `engineBootId` 可回收上一代认领，
/// > 同代内只能按租约超时条件回收，回收后新认领必须换代次。
/// > 旧执行器在回收后不得覆盖新代次：受影响 0 行即返回稳定的 `claim_lost`。
///
/// 也就是说「谁在跑这一轮」不能只看进程名——进程会被杀、会被重启、
/// 会同时存在两个实例。唯一的判据是 **(engineBootId, generation)** 这个二元组。
///
/// **为什么代次不能复用进程名**：DSH 引擎的 `engineBootId` 每次启动都变，
/// 而壳进程可能被系统杀掉后由 WorkManager 拉起——同一个进程名出现两次
/// 是完全正常的。用进程名当代次会让「上一代还活着」的判断永远为真。
library;

/// 一次认领的身份（契约 `06:107` 的 `claimedBy`）。
class ExecutorGeneration {
  const ExecutorGeneration({
    required this.engineBootId,
    required this.generation,
  });

  /// 本次引擎启动的唯一标识（壳侧铸，进库）。
  ///
  /// **每次启动/恢复都必须换新值**——复用它等于「以为还在上一代里跑」。
  final String engineBootId;

  /// 认领代次（同一 `engineBootId` 内单调递增，从 1 开始）。
  final int generation;

  /// 库里的 `claimedBy` 序列化形态。
  ///
  /// 用 `boot#gen` 而不是 JSON：它要进 SQLite 的 TEXT 列并被条件 UPDATE
  /// 精确匹配，JSON 的键序与空白会让「同一次认领」出现两种字符串。
  String get wire => '$engineBootId#$generation';

  /// 解析；格式不符返回 null（**不猜**：解析不了就当不存在）。
  static ExecutorGeneration? tryParse(String raw) {
    final int hash = raw.lastIndexOf('#');
    if (hash <= 0 || hash == raw.length - 1) return null;
    final String boot = raw.substring(0, hash);
    final int? gen = int.tryParse(raw.substring(hash + 1));
    if (gen == null || gen < 1) return null;
    return ExecutorGeneration(engineBootId: boot, generation: gen);
  }

  @override
  String toString() => wire;

  @override
  bool operator ==(Object other) =>
      other is ExecutorGeneration &&
      other.engineBootId == engineBootId &&
      other.generation == generation;

  @override
  int get hashCode => Object.hash(engineBootId, generation);
}

/// 回收判定的结论。
enum ReclaimVerdict {
  /// 不能回收：同代内且租约未超时——**在飞的那一次还在合法持有**。
  held,

  /// 可以回收：新 `engineBootId` 出现（上一代进程已不可能还活着）。
  reclaimableByNewBoot,

  /// 可以回收：同代但租约已超时（进程可能卡死，不是死了）。
  reclaimableByLeaseExpiry,

  /// 库里没有认领（步骤本来就没被认领过）。
  unclaimed,
}

/// 认领与回收的判据本体（契约 `06:107`）。
///
/// **本类只做判定，不做库操作**：条件 UPDATE 由 `proposal_store.dart`
/// 的认领方法执行（那里才有 `PartnerDatabase`）。
/// 分开的理由是这条判据有 4 个分支，把它埋在事务里就无法逐条单测。
abstract final class ClaimRules {
  /// 认领丢失的稳定码（契约 `06:107` 明文点名）。
  static const String claimLost = 'claim_lost';

  /// 计划不可执行的稳定码。
  static const String planNotExecutable = 'plan_not_executable';

  /// 没有可认领的步骤。
  static const String noPendingStep = 'no_pending_step';

  /// 判一次「现有认领能否被 [current] 回收」。
  ///
  /// [existing] 为 null 表示库里没有认领。
  ///
  /// 判据顺序**不可换**（与 `recovery.dart` 的六条规则同理）：
  /// 1. 无认领 → `unclaimed`
  /// 2. bootId 不同 → `reclaimableByNewBoot`（新代可无条件回收旧代）
  /// 3. 同 bootId 且租约超时 → `reclaimableByLeaseExpiry`
  /// 4. 否则 → `held`
  ///
  /// **为什么第 2 条优先于第 3 条**：bootId 不同意味着「上一代进程已经不存在」，
  /// 那是确定事实；租约超时只是「可能卡死」的推断。确定的优先。
  static ReclaimVerdict verdict({
    required ExecutorGeneration? existing,
    required ExecutorGeneration current,
    required bool leaseExpired,
  }) {
    if (existing == null) return ReclaimVerdict.unclaimed;
    if (existing.engineBootId != current.engineBootId) {
      return ReclaimVerdict.reclaimableByNewBoot;
    }
    if (leaseExpired) return ReclaimVerdict.reclaimableByLeaseExpiry;
    return ReclaimVerdict.held;
  }

  /// 回收后是否必须换代次。
  ///
  /// 契约 `06:107`：「回收后新认领必须换代次」——不论哪种回收路径。
  static bool mustAdvanceGeneration(ReclaimVerdict verdict) =>
      verdict == ReclaimVerdict.reclaimableByNewBoot ||
      verdict == ReclaimVerdict.reclaimableByLeaseExpiry;

  /// 该结论下能否认领。
  static bool mayClaim(ReclaimVerdict verdict) =>
      verdict != ReclaimVerdict.held;

  /// 回收后应当写入的新代次。
  ///
  /// - 新 bootId → 从 1 重新开始（新的一代，代次与旧代无因果关系）
  /// - 同 bootId 且租约超时 → 旧代次 +1（**必须递增**，否则旧执行器的
  ///   条件 UPDATE 会命中新行——那正是「覆盖新代次」的事故）
  static ExecutorGeneration nextGeneration({
    required ExecutorGeneration? existing,
    required ExecutorGeneration current,
  }) {
    if (existing == null || existing.engineBootId != current.engineBootId) {
      return ExecutorGeneration(engineBootId: current.engineBootId, generation: 1);
    }
    return ExecutorGeneration(
      engineBootId: current.engineBootId,
      generation: existing.generation + 1,
    );
  }

  /// 旧执行器写回时是否应判 `claim_lost`。
  ///
  /// 契约 `06:107`：「旧执行器在回收后不得覆盖新代次：受影响 0 行即返回
  /// 稳定的 `claim_lost`」。
  ///
  /// **判据是「受影响 0 行」**，不是「代次不匹配」——两者不等价：
  /// 代次不匹配但行已被删（受影响也是 0 行），结论同样是 `claim_lost`。
  /// 所以调用方必须传库层真实的 `affectedRows`。
  static bool isClaimLost({required int affectedRows}) => affectedRows == 0;
}
