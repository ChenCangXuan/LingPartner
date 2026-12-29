/// 动作 id → 动画资源路径的**唯一入口**（SPEC §4.2.4）。
///
/// ## 为什么需要一个「唯一入口」
///
/// 取路径的逻辑原本分散在两处，各管一半：
///
/// | 入口 | 管哪一半 | 位置 |
/// |---|---|---|
/// | `LoadedPack.animatedPathFor(slot)` | 六槽 | `pack_loader.dart` |
/// | `LoadedPack.extraAnimationPathFor(action)` | 动作池 | `pack_loader.dart` |
///
/// 行内要的是「**29 条里任意一条**」——六槽也在内。调用方各自判
/// 「这个 id 是槽还是动作」就等于两份逻辑，而两份必然分叉
/// （一处修了、另一处没修，且不会报错）。
///
/// 本文件把「动作 id → 路径」收成一处，并**复用 `PackProjection` 的可用性判据**
/// （降级表 + 路径存在性）——理由和那里写的一样：`extraAnimationPathFor`
/// 只要能拼出路径就返回非 null，即使文件已被判 `asset_missing`。
/// 行内拿到一张不存在的图，表现是**空白字形**，日志里什么都看不出来。
///
/// ## 为什么入参是 `LoadedPack` 而不是 `PartnerPackManifest`
///
/// 本工程有两个 manifest 类型，分工不同：
///
/// | 类型 | 层 | 装什么 |
/// |---|---|---|
/// | `PartnerPackManifest` | `core/partner/` | **显示模型**：头像、六槽、8 个表情、4 个事件。**没有动作池** |
/// | `PackManifest` | `present/` | **完整模型**：上面那些 + 动作池 + handoff + 降级结论 |
///
/// 「动作池」这个概念只存在于 `present/` 那一层。所以行内要解析「任意一条动作」
/// 就必须拿 `LoadedPack`（它含 `PackManifest` + `assetRoot` + 校验结论）。
/// 拿 `PartnerPackManifest` 只能判断「是不是 8 个表情之一」，那正好是
/// 「行内只支持 8 条」这个旧缺陷的来源。
///
/// ## 为什么交接动画返回 null
///
/// `appear` / `vanish` 不是动作池成员（契约 `03` §3.10.3b）：它们只由表面
/// 交接触发。`[[emo:appear]]` 不该把「换表面的演出」塞进句尾。
/// SPEC H7 的判据是「可播集合不含交接」，本文件是它的实现处之一。
library;

import 'dart:math';

import 'action_slots.dart';
import 'pack_loader.dart';
import 'pack_projection.dart';

/// 动作 id 到动画路径的解析。
abstract final class ActionPath {
  /// 六槽的 wire 值。
  ///
  /// **与 `ArtSlot.allWires` 同源**，但这里不 import UI 层——
  /// `present/` 反向依赖 `ui/` 会让依赖方向倒过来。
  /// 一致性由 `test/present/action_path_test.dart` 双向断言。
  ///
  /// 取值直接引用 `action_slots.dart::kCoreSlotIds`：槽位表的前六条就是这六槽，
  /// 两处各写一份会让「槽位表改了、槽位路径没改」这种偏差悄无声息地发生。
  static const List<String> slotIds = kCoreSlotIds;

  /// 交接演出的 id（源动作名）。**不进可播集合**（H7）。
  static const Set<String> handoffIds = <String>{'appear', 'vanish'};

  /// 取动作的动画完整路径。
  ///
  /// 返回 `null` 的四种情形（调用方应回退文本或零宽，**不是报错**）：
  /// 1. pack 未加载；
  /// 2. [actionId] 是交接演出（H7）；
  /// 3. [actionId] 不在 manifest 的可播集合里；
  /// 4. 该路径被判降级 / 文件缺失。
  static String? of(LoadedPack? pack, String actionId) {
    if (pack == null || actionId.isEmpty) return null;
    if (handoffIds.contains(actionId)) return null;

    // 槽位：`slotAssetKeys` 已经过 `_usablePath`（降级 + 路径存在性）。
    if (slotIds.contains(actionId)) {
      return PackProjection.slotAssetKeys(pack)[actionId];
    }

    // 动作池：`extraAnimationSpecs` 同样经过 `_usablePath`。
    final Object? path = PackProjection.extraAnimationSpecs(
      pack,
    )[actionId]?['path'];
    return path is String && path.isNotEmpty ? path : null;
  }

  /// 按语义标签或直接动作 ID 解析完整资源路径；多候选池时随机抽选。
  ///
  /// 候选来自本体键与归一别名键，顺序固定（本体键在前，其余按
  /// `semanticPools` 声明顺序接上），以保证同一天同一包结果稳定。
  static String? resolveSemanticPath(
    LoadedPack? pack,
    String id, {
    Random? random,
    String? avoid,
  }) {
    if (pack == null || id.isEmpty) return null;
    final String key = normalizeSlotId(id) ?? id;
    final List<String> raw = <String>[];
    final List<String>? body = pack.manifest.semanticPools[key];
    if (body != null) raw.addAll(body);
    for (final MapEntry<String, List<String>> e
        in pack.manifest.semanticPools.entries) {
      if (e.key != key && normalizeSlotId(e.key) == key) {
        raw.addAll(e.value);
      }
    }
    if (raw.isNotEmpty) {
      final List<String> candidates = <String>[];
      for (final String candidate in raw) {
        final String? p = of(pack, candidate);
        if (p != null && p.isNotEmpty) candidates.add(p);
      }
      if (candidates.isNotEmpty) {
        final List<String> filtered = avoid == null
            ? candidates
            : candidates
                  .where((String c) => c != avoid)
                  .toList(growable: false);
        final List<String> finalPool = filtered.isEmpty ? candidates : filtered;
        final Random rng = random ?? Random();
        return finalPool[rng.nextInt(finalPool.length)];
      }
    }
    return of(pack, id);
  }

  /// 全部 29 条可播动作 id（六槽 + 动作池；**不含交接**）。
  ///
  /// 判据：`playableIds(...).length == 29`（六槽 6 + 动作池 23）。
  static List<String> playableIds(LoadedPack? pack) {
    if (pack == null) return const <String>[];
    return <String>[
      ...slotIds,
      ...pack.manifest.extraAnimations.keys.where(
        (String a) => !handoffIds.contains(a),
      ),
    ];
  }

  /// [actionId] 是否在可播集合里。
  static bool isPlayable(LoadedPack? pack, String actionId) =>
      playableIds(pack).contains(actionId);
}
