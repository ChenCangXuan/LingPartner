/// pack 呈现投影（契约 `07` §7.5.5、`03` §3.10.3；S10、S13）。
///
/// 把「呈现状态 + streaming」翻译成「该显示哪张图」，并把结果整理成
/// Kotlin 侧能直接消费的 `slotAssetKeys`。
///
/// **本文件是槽位映射的唯一实现者**（§7.5.5 末段：「映射表在 Dart 侧唯一实现，
/// Kotlin 只消费槽位资源 key」）。Kotlin 侧的 `PresentSnapshot.slotFor()` 是它的
/// 镜像，由 `scripts/check_state_enum.py` 比对两端常量。
library;

import 'pack_loader.dart';
import 'pack_validator.dart';
import 'presentation_state.dart';

/// 一个表面的呈现决策。
class SurfaceProjection {
  const SurfaceProjection({
    required this.tier,
    this.assetPath,
    this.textFallback,
    required this.because,
  });

  /// 档位：`animated` / `static` / `text`。
  final String tier;

  /// 要显示的图片路径（`tier == text` 时为 null）。
  final String? assetPath;

  /// 降级成文字时显示的短文案。
  final String? textFallback;

  /// 为什么是这个结果（**只进日志，不上屏**）。
  final String because;
}

/// 把快照 + pack 投影成「该显示什么」。
abstract final class PackProjection {
  /// 计算某个表面的呈现。
  ///
  /// 按槽降级（§7.5.5）：
  /// 1. 该槽动画资源可用 → `animated`
  /// 2. 该槽静态关键帧可用 → `static`
  /// 3. 两者都缺 → `text`
  ///
  /// **一个槽降级不影响其他槽，也不影响其他表面**——这是「按槽降级」的定义。
  static SurfaceProjection project({
    required PresentationState state,
    required bool streaming,
    required LoadedPack? pack,
    required String? nameLine,
  }) {
    // `unavailable` 不占动画槽，直接走降级卡（§7.5.5 表）。
    if (state == PresentationState.unavailable) {
      return const SurfaceProjection(
        tier: 'text',
        textFallback: '暂时不可用',
        because: 'state=unavailable（不占动画槽）',
      );
    }

    final ArtSlot? slot = SlotMapping.slotFor(state: state, streaming: streaming);
    if (slot == null) {
      // 理论上不可达（只有 unavailable 返回 null，已在上面处理）。
      return const SurfaceProjection(
        tier: 'text',
        textFallback: '暂不可用',
        because: 'slot=null',
      );
    }

    if (pack == null) {
      return SurfaceProjection(
        tier: 'text',
        textFallback: _textFor(state, nameLine),
        because: 'pack 未加载（slot=${slot.wire}）',
      );
    }

    // 1. 动画。
    //
    // **必须同时查 `degradedSlots`**：`animatedPathFor` 只要能拼出路径就返回
    // 非 null，即使那个文件在 `validation` 里已被判为 `asset_missing`。
    // 首版只看前者，结果是「缺动画的槽仍被投影成 animated」——按槽降级
    // 整个失效，用户看到空白 ImageView 而不是降级后的静态帧。
    final String? animated = _usableAnimPath(pack, slot.wire);
    if (animated != null) {
      return SurfaceProjection(
        tier: 'animated',
        assetPath: animated,
        because: 'animated 命中（slot=${slot.wire}）',
      );
    }

    // 2. 静态关键帧。
    final String? frame = pack.staticPathFor(slot.wire);
    if (frame != null) {
      return SurfaceProjection(
        tier: 'static',
        assetPath: frame,
        because: 'animated 缺，降 static（slot=${slot.wire}）',
      );
    }

    // 3. 整面降文字。
    return SurfaceProjection(
      tier: 'text',
      textFallback: _textFor(state, nameLine),
      because: 'animated 与 static 都缺（slot=${slot.wire}）',
    );
  }

  /// 六槽的 `slotAssetKeys`（给 Kotlin 消费）。
  ///
  /// **Kotlin 只消费不推导**（§7.5.5）：它拿到这张表，按当前槽取一张图。
  /// 表里没有的槽即该槽不可用。
  static Map<String, String> slotAssetKeys(LoadedPack? pack) {
    if (pack == null) return const <String, String>{};
    final Map<String, String> out = <String, String>{};
    for (final String slot in ArtSlot.allWires) {
      // **必须走同一个判断函数**。首版这里直接调 `animatedPathFor`，
      // 漏掉了降级检查——于是 Kotlin 收到一张「文件其实不存在」的图，
      // 去找它比让它降 static 更糟。同一根因在同一文件出现两次，
      // 所以抽 `_usableAnimPath` 供两处共用。
      final String? path = _usableAnimPath(pack, slot);
      if (path != null) out[slot] = path;
    }
    return out;
  }

  /// 动作池的 `extraAnimations`（给 Kotlin 消费；契约 `03` §3.10.3a）。
  ///
  /// 形状：`{action: {'path': ..., 'loop': ...}}`。
  ///
  /// **不含时长**（2026-11-07 修订）：一圈时长由 `WebpRound` 从该 WebP 的
  /// ANMF 块现场解析，manifest 与这张表都不再携带时长 —— 那是
  /// 契约 §3.10.3a 纪律 3 明令删除的第二个真源（实测：8 条循环类声明 3000，
  /// 真实 3984–9960ms）。
  ///
  /// **与 [slotAssetKeys] 正交**：动作池不进 `stateSlots`、不参与槽位优先级，
  /// 播完回到**当时**的槽（§3.10.3a 第 1 条）。所以它是同一张快照里的
  /// **另一张表**，不是槽位表的扩展。
  ///
  /// **可用性判断必须先过同一道门**：`extraAnimationPathFor` 与
  /// `animatedPathFor` 一样，只要能拼出路径就返回非 null——即使那份资源在
  /// `validation` 里已被判为 `asset_missing`。首版槽位表就在这儿栽过
  /// （见 [slotAssetKeys] 的注释），动作池若另算一套，同一个坑会重新踩一遍。
  /// 故这里复用 [_usablePath]，**不在这里另写判据**。
  static Map<String, Map<String, Object?>> extraAnimationSpecs(LoadedPack? pack) {
    if (pack == null) return const <String, Map<String, Object?>>{};
    final Map<String, Map<String, Object?>> out =
        <String, Map<String, Object?>>{};
    for (final MapEntry<String, ExtraAnimation> e
        in pack.manifest.extraAnimations.entries) {
      final String action = e.key;
      final String? path = _usablePath(
        pack,
        action,
        () => pack.extraAnimationPathFor(action),
      );
      if (path == null) continue;
      out[action] = <String, Object?>{
        'path': path,
        'loop': e.value.loop,
      };
    }
    return out;
  }

  /// 交接演出的资源路径（给 Kotlin 消费；契约 `03` §3.10.3b）。
  ///
  /// 形状：`{exit: path, enter: path}`，键是 [PackContract.handoffKinds] 的两条。
  /// 缺哪条就不放哪条——**交接必须能跳过动画直接切换**（§3.10.3b
  /// 「缺素材时」一行），所以调用方拿到空表 / 缺键就按无动画处理。
  ///
  /// **与 `extraAnimations` 严格分开**（H7）：交接不进可播集合，也不走
  /// `playExtra` 那条通道。两张表同形状只是巧合——它们的消费点不同
  /// （动作池是「叠加在某个槽上的动作」，交接是「源消失 / 目标出现」）。
  ///
  /// **可用性判断复用 [_usablePath]**，与槽位表、动作池同一道门。
  static Map<String, String> handoffAssetKeys(LoadedPack? pack) {
    if (pack == null) return const <String, String>{};
    final Map<String, String> out = <String, String>{};
    for (final String kind in PackContract.handoffKinds) {
      final String? path = _usablePath(
        pack,
        kind,
        () => pack.handoffPathFor(kind),
      );
      if (path != null) out[kind] = path;
    }
    return out;
  }

  /// 该槽的动画路径——**只在未被判为降级时**返回非 null。
  static String? _usableAnimPath(LoadedPack pack, String slot) =>
      _usablePath(pack, slot, () => pack.animatedPathFor(slot));

  /// 动画路径的**唯一可用性判据**（槽位与动作池共用）。
  ///
  /// [key] 是降级表里的键（槽位名或动作名）。判据三条，顺序固定：
  /// 1. 该键被判为降级 → 不可用（必须降 static/text）；
  /// 2. 拼不出路径 → 该键没有此资源；
  /// 3. **该路径本身被判缺文件 / 哈希不符 → 不可用**。
  ///
  /// 第 3 条为什么必须在这里：`PackDegradation.degradedSlots` 只按**槽位**登记
  /// （`PackViolation.slot` 只有槽位维度有一个值），动作池的违规只带 `path`。
  /// 少了这条，一条「声明了但文件不在」的动作会被投影成可播——Kotlin 那边
  /// 解码失败、当场回槽，用户看到的是「点了没反应」。判据仍然只此一处，
  /// 不是第二处另算。
  ///
  /// **不许在调用点各自补判据**：两处各判一次必然分叉，而分叉的形态是
  /// 「投影说 animated、文件却不存在」——屏上是空白，日志里什么都看不出来。
  static String? _usablePath(
    LoadedPack pack,
    String key,
    String? Function() resolve,
  ) {
    if (pack.degradation.degradedSlots.contains(key)) return null;
    final String? path = resolve();
    if (path == null) return null;
    final bool brokenByPath = pack.validation.violations.any(
      (PackViolation v) =>
          v.path != null &&
          (v.code == PackErrorCode.assetMissing ||
              v.code == PackErrorCode.hashMismatch) &&
          '${pack.assetRoot}${v.path}' == path,
    );
    return brokenByPath ? null : path;
  }

  /// 降级成文字时的短文案（**不带推理内容**，§7.4.1）。
  static String _textFor(PresentationState state, String? nameLine) =>
      switch (state) {
        PresentationState.idle => '在',
        PresentationState.thinking => '正在想',
        PresentationState.working => nameLine ?? '在做一件事',
        PresentationState.waiting => '等你确认',
        PresentationState.blocked => '卡住了',
        PresentationState.listening => '在听',
        PresentationState.waking => '唤醒中',
        PresentationState.unavailable => '暂时不可用',
      };

  /// 情绪标签 → 表情资源路径（§7.6.3 段尾小表情）。
  ///
  /// **未知 emotionId 回退语义标签**（S14 后半）：
  /// 返回 null 时调用方应显示文字标签而不是猜一张图。
  static String? emotionAsset(LoadedPack? pack, String? emotionId) {
    if (pack == null || emotionId == null) return null;
    return pack.emotionPathFor(emotionId);
  }

  /// 该 emotionId 是否是 pack 声明过的（未知 id 不猜图）。
  static bool isKnownEmotion(LoadedPack? pack, String? emotionId) {
    if (pack == null || emotionId == null) return false;
    return pack.manifest.emotionIds.contains(emotionId);
  }
}
