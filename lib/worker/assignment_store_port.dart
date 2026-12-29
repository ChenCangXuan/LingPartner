import 'continuity_key.dart' show KeyHolderSnapshot;

/// 派活写入所需的存储操作。实现不依赖会话调度或手机工具装配。
abstract class AssignmentStorePort {
  /// 查 `continuity_key` 的当前持有者（无则 null）。
  Future<KeyHolderSnapshot?> findKeyHolder({
    required String personaKey,
    required String continuityKey,
  });

  /// **单个本地事务**：写 Worker 行。
  ///
  /// 事务提交 = 意向成立（§2.14.3 步 1）。返回**新行的 id**（不是 sessionId：
  /// 两者是不同的身份，`assignments.id` 才是后续 stop/inspect/archive 的键）。
  Future<String> insertWorkerRow({
    required String personaKey,
    required String sessionId,
    required String title,
    required String description,
    required String? continuityKey,
    /// 派活方的伙伴会话 id（契约 `05` §5.1.5 的 `origin_session_id`）。
    String? originSessionId,
    /// **引擎工作区身份串**（契约 `02` §2.7.1）。落库写实值，不写 `'default'`。
    ///
    /// 为 null 时写 `'default'` 并把 `workspace_backfill_state` 置 `unresolved`
    /// ——「这条派活没落进任何区」是一个必须被记录的事实，不是一个可以默认为
    /// 正常的缺省值（`'default'` 在两条后端都合法却指不同目录）。
    String? workspaceId,
    /// 派活时请求的模型 id（契约 `02` §2.4.4 第一级）。null = 没请求。
    ///
    /// **只记请求，不记结果**：生效与否要等会话建好、`selectModel` 走完才
    /// 知道，那时用 [setModelOutcome] 另写一笔。两笔分开是为了让「请求了但
    /// 没生效」这个事实可被单独表达——合成一笔写就会丢掉请求本身。
    String? modelRequested,
    /// 派活时请求的推理档位 id（契约 `02` §2.4.4）。null = 没请求档位。
    ///
    /// 与 [modelRequested] 一样**只记请求**；档位生效与否由 [setModelOutcome]
    /// 的 `effortApplied` 另写一笔。
    String? effortRequested,
  });

  /// 落**模型与档位是否真生效**（契约 `02` §2.4.4）。
  ///
  /// `applied: false` 必须落成 0，与「没请求」的 NULL 严格分开：写成 NULL
  /// 等于把静默降级藏起来，而这一列存在的全部意义就是暴露它。
  ///
  /// [effortApplied] 同理但**独立**：null = 这次没请求档位；true/false 才是
  /// 「请求了，成了/没成」。一次调用可能只成一半（模型生效而档位被回退），
  /// 所以它不能跟着 `applied` 走。
  Future<void> setModelOutcome(
    String assignmentId, {
    required bool applied,
    bool? effortApplied,
  });
}
