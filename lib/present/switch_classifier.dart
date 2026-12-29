/// 情景切换的分级判定（SPEC §2.3）。
///
/// ## 两个闭集不要混
///
/// `SceneId` 11 个值（10 情景 + `unknown`）进 [SwitchClassifier.classify]；
/// `PresentationState` 8 个值只用于 MAJ-5，**不进本表**。塞进同一签名就得接受
/// 联合类型，任一处新增都要改所有分支（§2.3.1）。
///
/// ## 为什么要表驱动，而不是 `switch`
///
/// ① Dart 的 `switch` 穷举性**无法在测试里断言「121 格都有值」**——漏一个
/// 组合，编译器只会说「没覆盖」，而 `Map.length == 121` 是一行可跑的断言；
/// ② 由 13 条谓词生成整张表，**不手填 121 行**：手填打错一格没有任何检查能
/// 发现，而「生成 + 长度/可达性断言」把错的类型收窄到「谓词写错」一种；
/// ③ [table] 是 `unmodifiable`——单测若改了静态表会污染同进程其他用例。
///
/// ## `unknown` 的 21 格（§2.3.5）：**不是 special case，是自然落空**
///
/// SPEC §2.3.5 原文：`from == unknown` 或 `to == unknown` 时除
/// `to == error` / `to == completed` 外**一律 `normal`**。理由：此时还没有任何
/// 动作在播，没有可打断的东西；而 `任意 → unknown` 不会发生（`unknown` 不参与
/// 重算），写 `normal` 只是让表完整。
///
/// 所以本文件**没有"unknown 规则"**：`unknown → error` / `unknown → completed`
/// 由 MAJ-2 / MAJ-3 接住（那两条本来就是「任意 → x」），其余 19 格自然落到
/// [SwitchRule.none] 或 NRM-6（`unknown` 自反），级别都是 `normal`。
/// 这同时满足 SPEC §2.3.4 自带用例 `(unknown, unknown) == normal`。
///
/// **「启动瞬间必须能立即出动作」不是靠本表实现的**：调度器的
/// `onActivityAggregated` 首句是 `if (_current == null) → 立即 pick`，
/// 启动时 `_current` 必为 null，**根本不经过 `classify`**。把 21 格改成
/// `major` 不会让启动更快一帧，只会在运行期意外收到 `unknown` 时把本该
/// 播完一圈的切换变成硬切。
///
/// ## 「判定顺序不可换」怎么变成可执行判据
///
/// 12 条进表的规则里，**没有任何两条对同一格给出不同级别**——它们两两之间
/// 要么 `from`/`to` 集合互斥，要么同时命中时同级（`(working, working)`
/// 同属 NRM-1 与 NRM-6，都是 `normal`；`(listening, listening)` 同属
/// NRM-5 与 NRM-6，都是 `normal`）。
///
/// 因此**把顺序写反，121 格的级别一个都不变**：只比对级别是验不出顺序的。
/// 这是本节最容易自欺的地方，所以这里额外产出 [ruleTable]（格 → 命中的
/// 规则名）与 [ruleOrder]（求值顺序的声明式真源）。顺序错了，规则名立刻变
/// （例如 `(working, working)` 从 `NRM-1` 变成 `NRM-6`），单测就红。
///
/// ## 求值顺序
///
/// **MAJ-1 → MAJ-6 → MAJ-2 → MAJ-3 → MAJ-4 → NRM-\\***，先命中先返回
/// （SPEC §5.1 / §2.3.2）。
library;

import 'activity_signal.dart';

/// 切换级别：重大（立即打断）与常规（播完一圈再切）。
enum SwitchLevel {
  /// 只更新 `_latest`，画面不动；下一个 boundary 才切（SPEC §5.2 第二行）。
  normal,

  /// 立即打断：取消 timer → 立即 pick（SPEC §5.2 第一行）。
  major,
}

/// 分类函数签名。**单独的名字**，让调度器能注入替身单测打断分支。
typedef SwitchClassifierFn = SwitchLevel Function(SceneId from, SceneId to);

/// 规则名（SPEC §2.3.2 的十三条；`NONE` = 未列出，按 normal 处理）。
///
/// 用作**稳定码**（日志、单测），不含中文。
abstract final class SwitchRule {
  // ── 重大（5 条进表；MAJ-5 由 `onPresentationState` 单独入口处理） ──
  static const String maj1 = 'MAJ-1';
  static const String maj2 = 'MAJ-2';
  static const String maj3 = 'MAJ-3';
  static const String maj4 = 'MAJ-4';
  static const String maj6 = 'MAJ-6';

  // ── 常规（6 条进表；NRM-7 由 `onEmotion` 处理） ──
  static const String nrm1 = 'NRM-1';
  static const String nrm2 = 'NRM-2';
  static const String nrm3 = 'NRM-3';
  static const String nrm4 = 'NRM-4';
  static const String nrm5 = 'NRM-5';
  static const String nrm6 = 'NRM-6';

  /// 没有规则命中（未列出的组合，含 `unknown` 那 21 格里的大部分）。
  static const String none = 'NONE';

  /// 规则 → 级别。
  ///
  /// **MAJ-5 与 NRM-7 不在这里**：MAJ-5 由 `onPresentationState` 单独入口
  /// 处理（呈现态不进 `classify`），NRM-7（情绪到达）由 `onEmotion` 处理。
  /// 两条都不产生 `(from, to)` 格，写进这张表反而会让「121 格」失去意义。
  static const Map<String, SwitchLevel> levels = <String, SwitchLevel>{
    maj1: SwitchLevel.major,
    maj2: SwitchLevel.major,
    maj3: SwitchLevel.major,
    maj4: SwitchLevel.major,
    maj6: SwitchLevel.major,
    nrm1: SwitchLevel.normal,
    nrm2: SwitchLevel.normal,
    nrm3: SwitchLevel.normal,
    nrm4: SwitchLevel.normal,
    nrm5: SwitchLevel.normal,
    nrm6: SwitchLevel.normal,
    none: SwitchLevel.normal,
  };
}

/// 13 条规则的表实现。
abstract final class SwitchClassifier {
  /// 表长必须恰为 11 × 11。
  static const int expectedCells = 121;

  /// **求值顺序的声明式真源**（[firstMatch] 按它逐条求值）。
  ///
  /// 单测断言它等于 SPEC §5.1 的字面顺序——顺序被改时用例会红，
  /// 而只比对 121 格的级别是发现不了的（见文件头）。
  static const List<String> ruleOrder = <String>[
    SwitchRule.maj1,
    SwitchRule.maj6,
    SwitchRule.maj2,
    SwitchRule.maj3,
    SwitchRule.maj4,
    SwitchRule.nrm1,
    SwitchRule.nrm2,
    SwitchRule.nrm3,
    SwitchRule.nrm4,
    SwitchRule.nrm5,
    SwitchRule.nrm6,
    SwitchRule.none,
  ];

  /// 全表：`(from, to) → level`。构造期生成，之后只读。
  static final Map<(SceneId, SceneId), SwitchLevel> table = _buildLevels();

  /// 全表：`(from, to) → 命中的规则名`。构造期生成，之后只读。
  ///
  /// 存在的唯一理由是让「判定顺序」可判（见文件头）。
  static final Map<(SceneId, SceneId), String> ruleTable = _buildRules();

  /// 查一格。表外（理论上不可达）按 `normal` 处理——
  /// 「不确定就不打断」比「不确定就硬切」可接受。
  static SwitchLevel classify(SceneId from, SceneId to) =>
      table[(from, to)] ?? SwitchLevel.normal;

  /// 该格命中的规则名（诊断与单测）。
  static String ruleOf(SceneId from, SceneId to) =>
      ruleTable[(from, to)] ?? SwitchRule.none;

  static Map<(SceneId, SceneId), SwitchLevel> _buildLevels() {
    final Map<(SceneId, SceneId), SwitchLevel> out =
        <(SceneId, SceneId), SwitchLevel>{};
    for (final SceneId from in SceneId.values) {
      for (final SceneId to in SceneId.values) {
        out[(from, to)] = SwitchRule.levels[firstMatch(from, to)]!;
      }
    }
    _assertTable(out);
    return Map<(SceneId, SceneId), SwitchLevel>.unmodifiable(out);
  }

  static Map<(SceneId, SceneId), String> _buildRules() {
    final Map<(SceneId, SceneId), String> out = <(SceneId, SceneId), String>{};
    for (final SceneId from in SceneId.values) {
      for (final SceneId to in SceneId.values) {
        out[(from, to)] = firstMatch(from, to);
      }
    }
    return Map<(SceneId, SceneId), String>.unmodifiable(out);
  }

  /// 构造期断言：表长、无空值、major 可达。
  ///
  /// **major 可达性断言不可省**：13 条谓词若全写错（例如把 `to` 写成 `from`），
  /// 表仍然是 121 格、仍然全是 normal——长度断言会静默通过，而运行时表现是
  /// 「所有切换都不打断」。这一条把它变成启动期崩溃。
  static void _assertTable(Map<(SceneId, SceneId), SwitchLevel> out) {
    if (out.length != expectedCells) {
      throw StateError('切换表必须是 $expectedCells 格，实际 ${out.length}');
    }
    if (!out.containsValue(SwitchLevel.major)) {
      throw StateError('切换表没有任何 major 格：谓词写错了');
    }
  }

  /// 顺序即优先级；返回 [SwitchRule.none] 表示没有规则命中（= normal）。
  ///
  /// 实现形状固定为「按 [ruleOrder] 逐条求值、先真先返回」——
  /// 顺序只在 [ruleOrder] 一处可写，不会与 `yield` 的书写顺序分叉。
  static String firstMatch(SceneId from, SceneId to) =>
      firstMatchInOrder(from, to, ruleOrder);

  /// 按**任意给定顺序**求值（顺序敏感性的可测形式）。
  ///
  /// ## 为什么需要这个入口
  ///
  /// 「判定顺序不可换」是 SPEC 的硬要求，但它**不能靠比对级别来验**：
  /// 6 条 major 规则的 `from`/`to` 集合两两互斥，且没有任何 major 与
  /// normal 规则对同一格同时命中——**把顺序写反，121 格的级别一个都不变**。
  ///
  /// 真正可观测的是**命中的是哪一条规则**。本方法让单测能喂一个打乱的
  /// 顺序进来，断言规则名变了——这才证明 [ruleOrder] 真的在起作用，
  /// 而不是一句没人执行的注释。
  static String firstMatchInOrder(
    SceneId from,
    SceneId to,
    List<String> order,
  ) {
    final Set<String> hits = <String>{
      for (final (String rule, bool hit) in predicates(from, to))
        if (hit) rule,
    };
    for (final String rule in order) {
      if (hits.contains(rule)) return rule;
    }
    return SwitchRule.none;
  }

  /// 12 条规则的**命中谓词**（求值顺序由 [ruleOrder] 决定，不由这里的书写顺序）。
  ///
  /// `sync*` 生成器是刻意的：谓词与顺序**分离**——改顺序只动 [ruleOrder]，
  /// 改谓词只动这里，两者不会互相踩。
  static Iterable<(String, bool)> predicates(SceneId from, SceneId to) sync* {
    bool has(SceneId v, Set<SceneId> s) => s.contains(v);

    const Set<SceneId> workingish = <SceneId>{SceneId.working, SceneId.thinking};
    const Set<SceneId> userWait = <SceneId>{
      SceneId.waitingApproval,
      SceneId.waitingQuestion,
    };
    const Set<SceneId> rest = <SceneId>{SceneId.idle, SceneId.drowsy};
    const Set<SceneId> busy = <SceneId>{
      SceneId.working,
      SceneId.thinking,
      SceneId.replying,
    };

    // MAJ-1：工作/思考 → 等审批|等回答（工作/思考转等人类）。
    // `from != to` 天然成立（`working`/`thinking` 不在 `userWait` 里），
    // 所以「工具之间」的 `working → working` 不会落到这条，走 NRM-1。
    yield (SwitchRule.maj1, has(from, workingish) && has(to, userWait));

    // MAJ-6：等审批/等回答 → working（用户处置完，任务真的继续跑）。
    // **单向**：反方向是 MAJ-1；而「忙态 → idle」是 NRM-4（normal）。
    // 写反会让「干完活回到待机」变成硬切。
    yield (
      SwitchRule.maj6,
      from != to && has(from, userWait) && to == SceneId.working,
    );

    // MAJ-2：任意（含 `unknown`）→ error。失败优先，必须立刻演到。
    yield (SwitchRule.maj2, from != to && to == SceneId.error);

    // MAJ-3：任意（含 `unknown`）→ completed。完成瞬间要立刻演到。
    yield (SwitchRule.maj3, from != to && to == SceneId.completed);

    // MAJ-4：idle/drowsy → 任意忙态（或等待态）。**单向**：
    // 反方向的「忙态 → idle」是 NRM-4（normal）。
    // `error` / `completed` 不在此集合——已被 MAJ-2 / MAJ-3 接住。
    yield (
      SwitchRule.maj4,
      from != to && has(from, rest) && (has(to, busy) || has(to, userWait)),
    );

    // NRM-1：working → working（工具之间）。
    yield (SwitchRule.nrm1, from == SceneId.working && to == SceneId.working);

    // NRM-2：thinking ↔ working（思考与执行互转，互为）。
    yield (
      SwitchRule.nrm2,
      (from == SceneId.thinking && to == SceneId.working) ||
          (from == SceneId.working && to == SceneId.thinking),
    );

    // NRM-3：thinking ↔ replying（开始吐字 / 吐完继续想，互为）。
    yield (
      SwitchRule.nrm3,
      (from == SceneId.thinking && to == SceneId.replying) ||
          (from == SceneId.replying && to == SceneId.thinking),
    );

    // NRM-4：忙态收工 → idle。
    yield (SwitchRule.nrm4, has(from, busy) && to == SceneId.idle);

    // NRM-5：listening 进入/退出（任意 ↔ listening，互为）。
    yield (SwitchRule.nrm5, from == SceneId.listening || to == SceneId.listening);

    // NRM-6：同 sceneId（焦点变化由聚合器的「同级不换」挡在外面，表里兜一层）。
    yield (SwitchRule.nrm6, from == to);
  }

  /// `unknown` 相关的格子：`from == unknown` 或 `to == unknown`，
  /// 共 `11 + 11 - 1 == 21` 格（SPEC §2.3.5）。
  static List<(SceneId, SceneId)> get unknownCells => <(SceneId, SceneId)>[
    for (final SceneId from in SceneId.values)
      for (final SceneId to in SceneId.values)
        if (from == SceneId.unknown || to == SceneId.unknown) (from, to),
  ];

  /// `unknown` 那 21 格里应当为 `major` 的那 2 格（`→ error` / `→ completed`
  /// 由 MAJ-2 / MAJ-3 命中）。其余 19 格按 §2.3.5 是 `normal`。
  static const List<(SceneId, SceneId)> unknownMajorCells =
      <(SceneId, SceneId)>[
        (SceneId.unknown, SceneId.error),
        (SceneId.unknown, SceneId.completed),
      ];

  /// 判定顺序自检：`ruleOrder` 与 [SwitchRule.levels] 的键集合必须一致
  /// （少一条规则 = 表里出现未知名，运行期会崩在 `levels[...]!`）。
  static bool get orderComplete =>
      ruleOrder.length == SwitchRule.levels.length &&
      ruleOrder.toSet().length == ruleOrder.length &&
      ruleOrder.every(SwitchRule.levels.containsKey);
}
