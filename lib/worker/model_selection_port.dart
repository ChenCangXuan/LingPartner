/// 三级选模策略**第一级（显式指定）**的解析与施加（契约 `02` §2.4.4）。
///
/// ## 为什么单独一个文件
///
/// 远程 Worker 的模型接线此前是**纯装饰**：`create_assignment` 收了 `model`
/// 参数，返回体固定给 `modelApplied: false` + `modelApplyBlocked:
/// 'session-selectModel-not-wired'`，宿主侧一次 `session/selectModel` 都没调过。
///
/// 现在要真接，但有两个约束逼着把这段逻辑从装配层搬出来：
/// 1. **不能改 `WorkerSessionPort` / `DshSessionTransport` 抽象**——那会连坐
///    五个测试替身，改动面远超本波；
/// 2. 「模型 id → provider」的反查与「施加后核对返回值」这两步有**五种失败
///    情形**，每一种都必须能单独测到。
///
/// 所以：两个依赖（读目录 / 选模型）由构造注入，本文件不 import `lib/router/`、
/// 不碰数据库、不碰 wire 具体实现——纯逻辑，可用假实现覆盖全部五条分支。
library;

import 'package:dsh_client/dsh_client.dart'
    show ModelCatalog, ModelSelection, ModelSelectionResult;

import 'model_default_guard.dart';

/// 反查结果：一个模型 id 唯一命中的 `(provider, model)`。
///
/// **只有唯一命中才会被构造出来**：同名模型出现在两个 provider 下时，本类
/// 不猜哪个是对的（猜错的代价是「活按用户没要求的模型跑」，且事后查不出来），
/// 解析器直接返回 null。
class ModelSelectionChoice {
  const ModelSelectionChoice({
    required this.provider,
    required this.model,
    this.effortIds = const <String>[],
    this.defaultEffort,
  });

  final String provider;
  final String model;

  /// 目录里这个模型枚举出的推理档位 id（`reasoning.efforts[].id`）。
  ///
  /// **空列表 = 目录没给这份清单**（旧宿主或该 provider 不枚举），不是
  /// 「这个模型一个档位都不支持」。两种含义必须分开：前者照常发请求、以
  /// 宿主回执为准；后者才是不该发（契约 `02` §2.4.4）。
  final List<String> effortIds;

  /// 目录里这个模型的默认档位 id（没给就是 null）。
  ///
  /// 本类**不用它做任何判定**——默认档是宿主的事，这里只如实带出，
  /// 免得读侧以为「没给默认档」等于「不支持档位」。
  final String? defaultEffort;

  @override
  String toString() => '$provider/$model';
}

/// 一次施加的**两个独立结果**（契约 `02` §2.4.4）。
///
/// **为什么不合成一个布尔**：一次调用可能只成一半——宿主接受了模型却把档位
/// 回退成别的。合成一个布尔就等于允许「档位没生效」被模型生效掩盖。
class ModelApplyOutcome {
  const ModelApplyOutcome({required this.modelApplied, this.effortApplied});

  /// 模型是否真生效（宿主回执 `selected.model` 与请求一致）。
  final bool modelApplied;

  /// 档位是否真生效（宿主回执 `selected.reasoningEffort` 与请求一致）。
  ///
  /// **null = 这次根本没请求档位**，与 `false`（请求了但没生效）严格分开。
  final bool? effortApplied;

  @override
  String toString() =>
      'ModelApplyOutcome(modelApplied: $modelApplied, effortApplied: $effortApplied)';
}

/// 一次模型反查的结构化状态。
enum ModelResolveStatus {
  /// 唯一命中某个 `(provider, model)`。
  resolved,

  /// 目录里找不到匹配模型。
  notFound,

  /// 命中多个不同渠道或后缀同名模型，需调用方显式指定。
  ambiguous,

  /// 宿主模型目录暂时不可读（未连接或 RPC 异常）。
  catalogUnavailable,
}

/// 一次模型反查的完整结果（含候选模型列表，供派活前置拦截与提示词自愈）。
class ModelResolveResult {
  const ModelResolveResult({
    required this.status,
    this.choice,
    this.candidates = const <String>[],
    this.catalogEmpty = false,
  });

  final ModelResolveStatus status;
  final ModelSelectionChoice? choice;
  final List<String> candidates;

  /// 目录读成功了，但里面一个模型都没有。
  ///
  /// 与 [ModelResolveStatus.catalogUnavailable] 同属「拿不到模型存在性的证据」
  /// （契约 `02` §2.4.4）：前置核验只拒「读到了目录、确实查不到」，空目录不是
  /// 那种证据。因此调用方**必须看这一位**，不能只看 [status] 是不是 `notFound`
  /// ——空目录走到的正是 `notFound`。
  final bool catalogEmpty;

  bool get isResolved => status == ModelResolveStatus.resolved && choice != null;
}

/// 读模型目录（`session/modelCatalog`）的形状。
typedef ModelCatalogReader = Future<ModelCatalog> Function();

/// 施加模型选择（`session/selectModel`）的形状。
///
/// 用位置参数而不是命名参数，是为了让假实现写起来只有一行、测试读起来
/// 没有 `provider: ... model: ...` 的噪音。
typedef ModelSelector =
    Future<ModelSelectionResult> Function(
      String sessionId,
      String provider,
      String model,
      String? reasoningEffort,
    );

/// 模型 id 反查 + 施加（契约 `02` §2.4.4 第一级）。
///
/// 解析或施加失败返回 null / false。首派由调用方据此停止对指定模型的投递。
class ModelSelectionResolver {
  ModelSelectionResolver({
    required this.listCatalog,
    required this.selectModel,
    this.defaultGuard,
  });

  /// 读模型目录（生产实现是 `DshClient.listModels`，测试注入假目录）。
  final ModelCatalogReader listCatalog;

  /// 施加选择（生产实现是 `DshClient.setModelResult`，测试注入假应答）。
  final ModelSelector selectModel;

  /// 宿主默认模型的快照-还原守卫（可空 = 不守卫）。
  ///
  /// **为什么选模这一层还要管默认模型**：宿主 `session/selectModel` 成功后
  /// 会**无条件**把这次选择存成「下一个会话的默认」（写 profile 的
  /// `agent-default-model` patch entry），入参 schema 里没有关掉它的开关。
  /// 派活带模型是「这一次这个会话用哪个模型」，不是「用户以后都用哪个」——
  /// 不做守卫，我们每派一次活就在改用户电脑上的默认模型。
  ///
  /// 生产装配传 `DshModelDefaultGuard`；测试与不需要守卫的场景留 null，
  /// 此时本类的行为与加入守卫之前**逐字节相同**。
  final ModelDefaultGuard? defaultGuard;

  /// 反查 provider。
  ///
  /// 返回 null 的三种情形（都不猜、不抛）：
  /// - 目录里找不到这个模型 id；
  /// - 同名模型出现在多个 provider 下；
  /// - 目录读不到（异常 / 未连上宿主）。
  ///
  /// **为什么要遍历 `groups[].models[]` 而不是只看 `routableProviders`**：
  /// 目录的 `groups` 才是「哪个 provider 下有哪些模型」的真源；
  /// `routableProviders` 只是 provider 白名单，不含模型归属。
  /// 结构化反查模型（供派活前置校验与后台施加共用）：
  /// 1. 先按精确 `model.id == wanted` 匹配；
  /// 2. 未命中且含 `/` 时，尝试按 `provider/model` 显式拆分匹配；
  /// 3. 仍未命中时，按 `:wanted` / `/wanted` 唯一后缀匹配（多条命中返 `ambiguous` + 候选）；
  /// 4. 找不到返 `notFound` 并附相关/可用候选清单（最多 12 条）。
  Future<ModelResolveResult> resolveDetailed(String modelId) async {
    final String wanted = modelId.trim();
    if (wanted.isEmpty) {
      return const ModelResolveResult(status: ModelResolveStatus.notFound);
    }

    final ModelCatalog catalog;
    try {
      catalog = await listCatalog();
    } catch (_) {
      return const ModelResolveResult(
        status: ModelResolveStatus.catalogUnavailable,
      );
    }

    // 读到了目录、但里面一个模型都没有：这不是「模型不存在」的证据（§2.4.4）。
    final bool catalogEmpty = catalog.models.isEmpty;

    final List<ModelSelectionChoice> exact = <ModelSelectionChoice>[];
    final Set<String> exactProviders = <String>{};
    for (final group in catalog.groups) {
      for (final model in group.models) {
        if (model.id != wanted) continue;
        if (exactProviders.add(model.provider)) {
          exact.add(
            ModelSelectionChoice(
              provider: model.provider,
              model: model.id,
              effortIds: <String>[
                for (final effort in model.efforts) effort.id,
              ],
              defaultEffort: model.defaultEffort,
            ),
          );
        }
      }
    }
    if (exact.length == 1) {
      return ModelResolveResult(
        status: ModelResolveStatus.resolved,
        choice: exact.first,
      );
    }
    if (exact.length > 1) {
      return ModelResolveResult(
        status: ModelResolveStatus.ambiguous,
        candidates: List<String>.unmodifiable(<String>[
          for (final ModelSelectionChoice c in exact) '${c.provider}/${c.model}',
        ]),
      );
    }

    // 2. 支持 `provider/model` 显式消歧写法。
    final int slashIdx = wanted.indexOf('/');
    if (slashIdx > 0 && slashIdx < wanted.length - 1) {
      final String wantedProvider = wanted.substring(0, slashIdx).trim();
      final String wantedSubModel = wanted.substring(slashIdx + 1).trim();
      for (final group in catalog.groups) {
        for (final model in group.models) {
          if (model.provider == wantedProvider && model.id == wantedSubModel) {
            return ModelResolveResult(
              status: ModelResolveStatus.resolved,
              choice: ModelSelectionChoice(
                provider: model.provider,
                model: model.id,
                effortIds: <String>[
                  for (final effort in model.efforts) effort.id,
                ],
                defaultEffort: model.defaultEffort,
              ),
            );
          }
        }
      }
    }

    // 3. 唯一后缀匹配（兼容 `cn:minimax-m4` / `qwenwork/minimax-m4` 这类带前缀 id）。
    final String lowerWanted = wanted.toLowerCase();
    final List<ModelSelectionChoice> suffixHits = <ModelSelectionChoice>[];
    final Set<String> suffixSeen = <String>{};
    for (final group in catalog.groups) {
      for (final model in group.models) {
        final String lowerId = model.id.toLowerCase();
        final bool isSuffix =
            lowerId.endsWith(':$lowerWanted') ||
            lowerId.endsWith('/$lowerWanted');
        if (!isSuffix) continue;
        final String key = '${model.provider}\u0000${model.id}';
        if (suffixSeen.add(key)) {
          suffixHits.add(
            ModelSelectionChoice(
              provider: model.provider,
              model: model.id,
              effortIds: <String>[
                for (final effort in model.efforts) effort.id,
              ],
              defaultEffort: model.defaultEffort,
            ),
          );
        }
      }
    }
    if (suffixHits.length == 1) {
      return ModelResolveResult(
        status: ModelResolveStatus.resolved,
        choice: suffixHits.first,
      );
    }
    if (suffixHits.length > 1) {
      return ModelResolveResult(
        status: ModelResolveStatus.ambiguous,
        candidates: List<String>.unmodifiable(<String>[
          for (final ModelSelectionChoice c in suffixHits) c.model,
        ]),
      );
    }

    // 4. 未命中：按相关性挑出最多 12 个可用模型候选，方便伙伴立刻改用正确 ID。
    final Set<String> routable = catalog.routableProviders.toSet();
    final List<String> similar = <String>[];
    final List<String> fallback = <String>[];
    final Set<String> seenIds = <String>{};
    for (final group in catalog.groups) {
      for (final model in group.models) {
        final bool isRoutable =
            routable.isEmpty || routable.contains(model.provider);
        if (!isRoutable || !seenIds.add(model.id)) continue;
        if (model.id.toLowerCase().contains(lowerWanted)) {
          similar.add(model.id);
        } else {
          fallback.add(model.id);
        }
      }
    }
    final List<String> suggestions = <String>[
      ...similar,
      ...fallback,
    ].take(12).toList(growable: false);
    return ModelResolveResult(
      status: ModelResolveStatus.notFound,
      candidates: suggestions,
      catalogEmpty: catalogEmpty,
    );
  }

  Future<ModelSelectionChoice?> resolve(String modelId) async {
    final ModelResolveResult result = await resolveDetailed(modelId);
    return result.choice;
  }

  /// 反查 + 施加一步做完（契约 `02` §2.4.4 第一级）。
  ///
  /// [effort] 是**可选的推理档位**，与模型在同一个 `session/selectModel`
  /// 请求里送达（请求体 `reasoningEffort`）。档位是模型选择的附属项：
  /// 只给档位不给模型没有意义，那一层由工具入参校验挡住（`bad_argument`）。
  ///
  /// ## 两个结果分开判
  ///
  /// `modelApplied` 要求模型和渠道均与请求一致。`effortApplied` 同理看 `selected.reasoningEffort`，并且
  /// **只在请求了档位时才非 null**。
  ///
  /// | 情形 | modelApplied | effortApplied |
  /// |---|---|---|
  /// | 目录里找不到这个模型 id / 同名多个 / 目录读不到 | false | 请求了则 false，否则 null |
  /// | 请求的档位不在该模型的档位清单里（**不发请求**） | false | false |
  /// | `selectModel` 抛错 | false | 请求了则 false，否则 null |
  /// | 成功但模型或渠道与请求不一致 | false | 照回执判 |
  /// | 成功且模型一致，宿主把档位回退成别的 | true | false |
  ///
  /// **为什么档位不在清单里就不发**：清单是一份闭集，发一个闭集外的档位
  /// 只能得到宿主回退（或报错），那不是「请求没成」而是「本来就不可能成」，
  /// 发了反而把一次注定失败的网络往返记成「试过」。**唯一例外是清单为空**：
  /// 那是「宿主没告诉我有哪些档」，不等于「宿主不接受这个档」，照常发送、
  /// 以回执为准（契约 `02` §2.4.4）。
  ///
  /// **为什么必须核对返回值**：宿主可以「接受请求但落到别的模型 / 档位」。
  /// 只信「没抛异常」等于把这种静默降级记成成功，而这两列存在的全部意义
  /// 就是暴露它。
  Future<ModelApplyOutcome> apply({
    required String sessionId,
    required String modelId,
    String? effort,
    ModelSelectionChoice? expected,
  }) async {
    final bool requestedEffort = effort != null;
    final ModelSelectionChoice? choice = await resolve(modelId);
    if (choice == null ||
        expected != null &&
            (expected.provider != choice.provider ||
                expected.model != choice.model)) {
      return ModelApplyOutcome(
        modelApplied: false,
        effortApplied: requestedEffort ? false : null,
      );
    }

    if (requestedEffort &&
        choice.effortIds.isNotEmpty &&
        !choice.effortIds.contains(effort)) {
      // 档位不在闭集里：不发请求，直接记未生效（模型同样记未生效——这次
      // 选模整体没有发出去，不能把模型记成「生效」）。
      return const ModelApplyOutcome(modelApplied: false, effortApplied: false);
    }

    // 快照必须在**发请求之前**取：宿主那次存默认是在 selectModel 内部
    // 完成的，请求发出去之后再读就已经是我们写的值了，拿它当「原始默认」
    // 会把用户的默认永久改成这次派活的模型。
    final ModelDefaultSnapshot? defaultSnapshot = await _snapshotDefault();

    final ModelSelectionResult result;
    try {
      result = await selectModel(
        sessionId,
        choice.provider,
        choice.model,
        effort,
      );
    } catch (_) {
      // 请求抛错 = 宿主那次 `saveSelection` 根本没启动（它挂在成功返回之后），
      // 默认没被改，因此**这条路径不做还原**。
      return ModelApplyOutcome(
        modelApplied: false,
        effortApplied: requestedEffort ? false : null,
      );
    }

    // 还原必须 await：不 await 的话 `apply` 已经返回、调用方可能紧接着就
    // 建下一个会话，那一次会读到我们还没写回的默认。还原**只看有没有写回**，
    // 不影响下面两个布尔（选模生效与否与默认被没被写回是两件事）。
    if (defaultSnapshot != null) {
      await _restoreDefault(defaultSnapshot, result.selected);
    }

    return ModelApplyOutcome(
      modelApplied:
          result.selected.model == choice.model &&
          result.selected.provider == choice.provider,
      effortApplied: requestedEffort
          ? result.selected.reasoningEffort == effort
          : null,
    );
  }

  /// 取默认模型快照。没有守卫或读不到都返回 null（= 本次不还原）。
  ///
  /// 守卫自己的失败收口在 `ModelDefaultGuard` 里（只记日志、返回 null），
  /// 这里不再叠一层 try——叠了也测不出来，反而让「守卫内部不抛」这条
  /// 约定失去验证。
  Future<ModelDefaultSnapshot?> _snapshotDefault() async {
    final ModelDefaultGuard? guard = defaultGuard;
    if (guard == null) return null;
    return guard.snapshot();
  }

  /// 按需写回默认模型。**任何失败都不向外抛、不改本次判定**。
  Future<void> _restoreDefault(
    ModelDefaultSnapshot snapshot,
    ModelSelection applied,
  ) async {
    final ModelDefaultGuard? guard = defaultGuard;
    if (guard == null) return;
    await guard.restoreIfRewritten(applied: applied, snapshot: snapshot);
  }
}
