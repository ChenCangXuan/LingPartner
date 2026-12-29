/// 从 `SceneCatalog.candidatesOf(scene)` 里抽一条（SPEC §2.4、§3.1.3）。
///
/// ## 核心约束：随机一次，然后**保持**
///
/// 这是本章唯一的随机点，也是「动作乱跳」的唯一来源。若每次 `boundary()`
/// 都重抽，`completed` 这类一次性动作在 8s 窗口里会每 3984ms 换一条——
/// 一条回复触发三四种不同庆祝动作。那不是保持，是抽奖。
///
/// 所以 `pick` 的语义是：**同一情景在持有期内返回同一动作**。
/// SPEC §5.2 的三条分支（变了 → pick / 没变且 loop → 重开 / 没变且一次性 →
/// pick）在「pick 有记忆」的前提下全部原样成立。
///
/// ## 四步，顺序即判据
///
/// ① `candidates = catalog.candidatesOf(scene)`，空 → 返回 `null`
///    （调用方保持现状，不报错）；
/// ② `avoided = candidates.where((a) => a != avoid)`，若空则退回 `candidates`
///    （宁可重复，也不让画面停在旧动作上）；
/// ③ `preferred = _lastByScene[scene]`，非空且 `avoided.contains(preferred)`
///    → 直接返回它（沿用上次）；
/// ④ 否则 `avoided[random.nextInt(avoided.length)]`，写回 `_lastByScene[scene]`。
///
/// ## 为什么 `Random` 必须注入
///
/// 单测要断言「候选 ≥2 时不会连续两次同一条」「同情景沿用上次」——
/// 固定种子才可复现。无法复现的随机只能靠人眼验收，而人眼只看得到
/// 「这次挑到什么」，看不到「是不是每次都挑同一条」。
///
/// ## 手势类永不随机
///
/// `poke-left` / `poke-right` / `tickle` 根本不在任何候选池里
/// （`SceneCatalog` 已过滤，§3.1.4 规则 3），所以本类**不需要也不应该**
/// 为它们写任何分支：写一个 `if (gesture) return` 等于承认它们可能出现在
/// 候选里，那是把过滤规则复制成两份。
library;

import 'dart:math';

import 'activity_signal.dart';
import 'scene_catalog.dart';

/// 情景 → 动作的抽取器（**唯一随机点**）。
class ActionPicker {
  ActionPicker({
    required this.catalog,
    required Random random,
    this.stickyWithinScene = true,
  }) : _random = random;

  final SceneCatalog catalog;
  final Random _random;

  /// 为真时同情景优先沿用上次（兼容旧包/固定印象单测）；
  /// 为假时每次抽样避开刚播过的动作并在多动作池中随机换花样。
  final bool stickyWithinScene;

  /// 每个情景上次播过的动作（回到同情景时优先沿用）。
  final Map<SceneId, String> _lastByScene = <SceneId, String>{};

  /// 抽一条。返回 null 表示该情景当前没有可播动作。
  ///
  /// [avoid] 是刚被打断 / 刚播完那条；候选 > 1 时排除它。
  String? pick({required SceneId scene, String? avoid}) {
    // 入口防御（设计 §4.5 路径 E）：候选池的过滤在 `SceneCatalog` 内已经做过
    // 一次，这里再挡一次是为了「本类永远不返回不可播动作」这条局部性质——
    // 将来若有人绕过 catalog 直接塞候选，坏动作仍然进不了画面。
    final List<String> candidates = catalog
        .candidatesOf(scene)
        .where(catalog.isPlayable)
        .toList(growable: false);
    if (candidates.isEmpty) return null; // ① 无候选：调用方保持现状

    final String? effectiveAvoid =
        avoid ?? (stickyWithinScene ? null : _lastByScene[scene]);
    final List<String> avoided = effectiveAvoid == null
        ? candidates
        : candidates
            .where((String a) => a != effectiveAvoid)
            .toList(growable: false);
    // ② 只剩「被 avoid 的那条」时退回全体：宁可重复，也不返回 null。
    final List<String> pool = avoided.isEmpty ? candidates : avoided;

    // ③ 沿用上次（仅在 stickyWithinScene 模式下）。
    if (stickyWithinScene) {
      final String? preferred = _lastByScene[scene];
      if (preferred != null && pool.contains(preferred)) return preferred;
    }

    // ④ 抽一次，写回。
    final String picked = pool[_random.nextInt(pool.length)];
    _lastByScene[scene] = picked;
    return picked;
  }

  /// 该情景上次抽到的动作（诊断与单测）。
  String? lastOf(SceneId scene) => _lastByScene[scene];

  /// 某情景当前有没有可播动作。
  ///
  /// 调度器在「重大打断」前用它先确认「新情景确实有候选」——
  /// 否则会出现「清完了才发现没得播」的无动作静默（审批挂着的整段时间都不演）。
  bool hasCandidates(SceneId scene) =>
      catalog.candidatesOf(scene).any(catalog.isPlayable);

  /// 清空全部记忆（代际轮换 / pack 更换）。
  ///
  /// 只由显式调用触发：**不在 `pick` 里按时间清**——那会让「保持」
  /// 悄悄失效，而失效的表现与「随机」完全一样，无法从现象反推原因。
  void clearHeld() => _lastByScene.clear();
}
