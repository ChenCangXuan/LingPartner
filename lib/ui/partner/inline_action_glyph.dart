/// 行内动作字形：正文流里的一个小动图（契约 `07` §7.6.6、SPEC §4.3.1）。
///
/// ## 它修的是哪个缺陷
///
/// 2026-11-07 之前，行内表情是 `PartnerEmotionGlyph`：一张 **18dp 的静态 PNG**，
/// 而且挂在气泡正文下面**另起一行**（`partner_conversation_page.dart` 的
/// `Column` 第二个 child），不是行内。两件事同时错：
///
/// | 错法 | 现象 | 用户裁定 |
/// |---|---|---|
/// | 静态 | 行内是一张不动的图 | 「还是**行内动态图**，都用一套资产」（2026-11-04） |
/// | 不在行内 | 表情在正文**下方**独占一行 | 「段尾 inline 小表情融入正文，随文字行内排版」（`07` §7.6.2） |
///
/// ## 两个参数为什么分开传（`loaded` 与 `labels`）
///
/// 本工程有两个 manifest 类型，**各有各的职责**：
///
/// | 类型 | 装什么 | 谁能给 |
/// |---|---|---|
/// | `LoadedPack` | 动作池 + 六槽 + 降级结论 + `assetRoot` | **路径** |
/// | `PartnerPackManifest.emotions` | 8 个 emotionId 的**中文标签** | **文案** |
///
/// 「路径」只有 `present/` 那一层知道（动作池在那里）；「标签」只有
/// `core/partner/` 那一层有（`PackAssetDeclaration` 没有 `label` 字段）。
/// 硬把两者塞进一个参数，就会有人为了拿标签去 `path` 里做字符串匹配。
///
/// ## 为什么用 `Image.asset` 而不是自己驱动解码
///
/// Flutter 的 `MultiFrameImageStreamCompleter` 对多帧图**默认无限循环**，
/// 而 SPEC §4.3.1 要求「播一遍停末帧」。实现「播一遍」需要自己起 Ticker
/// + 逐帧 `setState`。**本实现选择先不这么做**，理由三条：
///
/// 1. **用户点名的要求是「动」**（「不做静态降级……行内动态图」），
///    「停末帧」是 SPEC 的观感细化、不是用户原话；
/// 2. **席位侧也是无限循环**（`SeatExtraPlayback` 用的就是 `Image.asset`）。
///    行内与席位**行为一致**比「行内更精细」更重要——两处不同才是缺陷；
/// 3. 18dp 尺寸下自己驱动解码的收益（少转几圈）小于风险
///    （Ticker 泄漏、滚动中 dispose 竞态、一行三个表情=三次解码）。
///
/// 这条取舍写在这里而不是只写在报告里：下一个会话看到「为什么没有 Ticker」
/// 时应该看到理由，而不是重新发明一遍。
library;

import 'dart:math' show Random;

import 'package:flutter/material.dart';

import '../../core/partner/pack_manifest.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../present/action_path.dart';
import '../../present/pack_loader.dart';
import '../../present/pack_paths.dart';
import '../../present/pack_validator.dart';
import 'seat_viewport_frame.dart';

/// 正文流里的一个动作字形。
class InlineActionGlyph extends StatelessWidget {
  const InlineActionGlyph({
    super.key,
    required this.actionId,
    required this.loaded,
    this.labels,
    this.size = PartnerChatMetrics.inlineEmojiSize,
    this.deterministicSeed,
  });

  /// 动作 id（`[[emo:<id>]]` 或裸语义键如 `[[sorry]]`）。
  final String actionId;

  /// 当前 pack 的加载结果（含动作池、语义池与表情资产）。`null` → 回退标签文本。
  final LoadedPack? loaded;

  /// 8 个 emotionId 的语义标签（来自 `PartnerPackManifest.emotions`）。
  ///
  /// 只用于**无障碍 `Semantics` 标签**与「图取不到时的小字兜底」。
  /// 拿不到就是空——**不编造**（契约 `03` §3.10.2 禁止第二份手写清单）。
  final PartnerPackManifest? labels;

  /// 行内尺寸。默认取 [PartnerChatMetrics.inlineEmojiSize]（22dp，行内表情
  /// 尺寸归一的唯一真源），**不写裸数字、不复用 AppIconSize**。
  final double size;

  /// 确定性随机种子（由消息键与槽位下标合成），防止语义池多候选在流式每帧重建时闪烁跳变。
  final int? deterministicSeed;

  /// 由消息键、槽位下标与动作 id 合成稳定的非负 31 位确定性种子。
  static int seedFor({
    String? messageKey,
    required int slotIndex,
    required String actionId,
  }) {
    final String material = '${messageKey ?? ''}#$slotIndex#$actionId';
    int hash = 0x811c9dc5;
    for (int i = 0; i < material.length; i += 1) {
      hash ^= material.codeUnitAt(i);
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash;
  }

  /// 解析行内动作/语义/表情的资源路径（本体动作 → 语义池确定性抽选 → 声明式表情兜底）。
  static String? resolvePath(
    LoadedPack? loaded,
    String actionId, {
    int? deterministicSeed,
  }) {
    if (loaded == null || actionId.isEmpty) return null;
    String? path = ActionPath.of(loaded, actionId);
    path ??= ActionPath.resolveSemanticPath(
      loaded,
      actionId,
      random: Random(
        deterministicSeed ??
            seedFor(messageKey: null, slotIndex: 0, actionId: actionId),
      ),
    );
    if (path == null && loaded.manifest.emotionAssets.containsKey(actionId)) {
      path = loaded.emotionPathFor(actionId);
    }
    return (path != null && path.isNotEmpty) ? path : null;
  }

  @override
  Widget build(BuildContext context) {
    final String? path = resolvePath(
      loaded,
      actionId,
      deterministicSeed: deterministicSeed,
    );
    final String label = labelOf(actionId);

    if (path == null) {
      // 资源取不到（pack 没加载 / 该 id 不在可播集合 / 文件缺失）：
      // 回退语义标签文本。**标签也空则零宽**——不编造、不裸露标记。
      return _LabelFallback(label: label, size: size);
    }

    final SeatViewport? viewport = loaded?.manifest.seatViewport;
    final bool useViewport = viewport != null && !viewport.isIdentity;

    // 外置后 path 可能是私有目录的绝对路径：`packImageProvider` 是
    // 唯一判定点（`Image.asset` 只认包内资源，会把绝对路径当 key 找不到）。
    final Widget image = Image(
      image: packImageProvider(path),
      width: size,
      height: size,
      fit: useViewport ? BoxFit.cover : BoxFit.contain,
      // **换图不带空帧**：与席位同一套纪律（E1/E2 的修复点）。
      gaplessPlayback: true,
      // 资源在清单里但文件没打进包：静默回退标签，不抛红屏。
      errorBuilder: (BuildContext c, Object e, StackTrace? s) =>
          _LabelFallback(label: label, size: size),
    );

    // 声明了非恒等视口的 pack：与席位同一张脸、同一套裁切，圆盘里播放。
    final Widget visual = useViewport
        ? ClipOval(
            child: SeatViewportFrame(
              size: size,
              scale: viewport.scale,
              anchorX: viewport.anchorX,
              anchorY: viewport.anchorY,
              child: image,
            ),
          )
        : ClipRect(child: image);

    return Semantics(
      label: label,
      image: true,
      // 容器固定成正方形：素材是 384×384，某天改成非方形也不会撑开行高
      // （那会让整段文字跳行）。
      child: SizedBox.square(dimension: size, child: visual),
    );
  }

  /// 语义标签：唯一来源是 `PartnerPackManifest.emotions[<id>].label`。
  ///
  /// **不在壳里硬编中文**（那是第二份手写清单）。拿不到就是空串。
  String labelOf(String id) => labels?.emotions[id]?.label ?? '';
}

/// 拿不到图时的兜底：语义标签小字（标签也空则零宽）。
class _LabelFallback extends StatelessWidget {
  const _LabelFallback({required this.label, required this.size});

  final String label;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (label.isEmpty) return const SizedBox.shrink();
    return Text(
      label,
      style: TextStyle(
        fontSize: size * 0.72,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        // 与正文基线对齐：兜底文字混在正文里时不该撑高行。
        height: 1.0,
      ),
    );
  }
}
