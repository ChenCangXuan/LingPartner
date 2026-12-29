/// 把模型回复里的行内标记编码成**轻量层能直接贴图**的形态
/// （契约 `07` §7.6.6；同时识别带前缀标记与裸标记）。
///
/// ## 为什么需要这一层
///
/// 轻量层（原生气泡）与完整对话页（Flutter）吃的是**两种完全不同的输入**：
///
/// | 表面 | 输入 | 谁解析标记 |
/// |---|---|---|
/// | 完整对话页 | 原文 + `PartnerEmotionMarker.parseTolerant` → 片段 | Flutter |
/// | 轻量层 | U+FFFC 占位符 + 有序路径表 | **Dart 先编码**，原生只贴图 |
///
/// 原生侧故意不做标记解析（见 `PartnerComposer.INLINE_PLACEHOLDER` 的 KDoc）：
/// id → 路径的真源在 Dart 的 pack 模型里，原生再写一份就是第二份解析器；
/// 而且内部标记语法一旦进原生，长按复制会把标记字面量原样抄给用户。
///
/// ## 每枚标记的去向（§7.6.6 降级链，唯一实现）
///
/// 匹配使用 [PartnerEmotionMarker.tolerantPattern]，与完整页同一套语法口径。
/// 每条命中按「带前缀 / 裸标记」分流，避免两种相反的失误：
///
/// 1. pack 解析出非空动画路径（语义池随机优先，否则动作/槽位直查）→
///    正文换成 U+FFFC，路径按出现顺序进 [InlineEmotionEncoding.emotions]；
/// 2. 路径为空但有语义标签 → 写标签，id 进 [InlineEmotionEncoding.textFallbackIds]；
/// 3. 路径和标签都为空时：**带前缀**的标记整段删除
///    （[InlineEmotionEncoding.droppedIds]，绝不把带前缀标记字面量露给用户）；
///    **裸标记**原样写回，保住 `[[双链笔记]]` 这类正文，id 记进
///    [InlineEmotionEncoding.rawKeptIds]——口径与
///    [PartnerEmotionMarker.parseTolerant] 一致：裸标记只在 pack 认它时才吸收。
///    两档必须分开记：`droppedIds` 是「真删了字」，`rawKeptIds` 是「原样留了字」，
///    混记会让诊断读不出到底是哪一类，也会让「零宽」统计虚高。
///    再外一层还有正则字符类兜底：`[[双链笔记]]` 这类中文 id 连匹配都不成立，
///    正文根本到不了本层，三本账都不记它。
///
/// 「pack 认它」在本层不等于 `emotionIds`：那个集合是 8 条小表情闭集，
/// 不是「能不能播」的判据。`waiting_confirmation` 这类槽位 id 不在闭集里，
/// 但 [ActionPath.of] 能给出真实资源路径，必须照样出图。
///
/// ## 为什么不可解的 id 不能占一个空串
///
/// 原生按「第 N 个占位符 → `emotions[N]`」取值（`InlineEmojiSpans.build`）。
/// 这里若为不可解的 id 也 append 一个空串，索引会整体错位——后续表情全部贴错图，
/// 且没有任何异常。所以**只有真要贴图才 append**。
library;

import 'dart:math';

import '../core/partner/emotion_marker.dart';
import 'action_catalog.dart';
import 'action_slots.dart';
import 'action_path.dart';
import 'pack_loader.dart';
import 'scene_catalog.dart';

/// 一次编码的结果。
class InlineEmotionEncoding {
  const InlineEmotionEncoding({
    required this.text,
    required this.emotions,
    required this.textFallbackIds,
    required this.droppedIds,
    this.rawKeptIds = const <String>[],
    this.markerIds = const <String>[],
  });

  /// 编码后的正文：标记已全部替换成 U+FFFC 或标签文本。
  final String text;

  /// U+FFFC 的顺序资源路径表（第 N 个占位符 → `emotions[N]`）。
  final List<String> emotions;

  /// 降级成语义标签文本的 id（有序，含重复）。
  final List<String> textFallbackIds;

  /// 标记整段删除的 id（带前缀、未知且无标签；有序，含重复）。
  final List<String> droppedIds;

  /// 原样保留在正文里的裸标记 id（未知且无标签；有序，含重复）。
  ///
  /// 与 [droppedIds] 互斥：这只记「正文一个字符都没少」的那种，
  /// 用于区分「内部语法被吃掉」与「正文双链被当成标记误解」。
  final List<String> rawKeptIds;

  /// 本次命中的全部标记 id，按出现顺序（有序，含重复）。
  ///
  /// 只为诊断而留：贴图档只存路径，光看 [emotions] 反推不出 id，
  /// 排障时无法判断「哪个 id 没出图」。不参与编码逻辑。
  final List<String> markerIds;

  bool get hasInlineGlyph => emotions.isNotEmpty;

  @override
  String toString() =>
      'InlineEmotionEncoding(glyphs=${emotions.length}, '
      'labels=${textFallbackIds.length}, dropped=${droppedIds.length}, '
      'rawKept=${rawKeptIds.length})';
}

/// 标记编码器。
abstract final class InlineEmotionEncoder {
  InlineEmotionEncoder._();

  /// 行内小表情在正文里的位置占位符。
  ///
  /// **必须与原生 `PartnerComposer.INLINE_PLACEHOLDER` 同值**：
  /// 两端各有一个常量是刻意的（原生不能 import Dart），值由
  /// `test/present/inline_emotion_encoder_test.dart` 与 Kotlin 单测双向钉住。
  static const String inlinePlaceholder = '\uFFFC';

  /// 语义标签表（id → 中文标签），唯一来源是生成物 `kActionCatalogAppendix`
  /// 的 24 条槽位表。
  static final Map<String, String> _labels =
      Map<String, String>.unmodifiable(_parseLabels(kActionCatalogAppendix));

  /// 取语义标签；旧 id 先归到槽上取标签，避免迁移期把整段标记删掉。
  /// 归不上才返回空串（调用方据此整段删除，不对未知 id 猜标签）。
  static String labelOf(String actionId) =>
      _labels[actionId] ?? _labels[normalizeSlotId(actionId) ?? ''] ?? '';

  /// 把 [source] 里的标记编码成「占位符 + 路径表」或「语义标签文本」。
  static InlineEmotionEncoding encode(
    String source, {
    required LoadedPack? pack,
    Random? random,
  }) {
    if (source.isEmpty) {
      return const InlineEmotionEncoding(
        text: '',
        emotions: <String>[],
        textFallbackIds: <String>[],
        droppedIds: <String>[],
      );
    }
    if (!source.contains('[[')) {
      return InlineEmotionEncoding(
        text: source,
        emotions: const <String>[],
        textFallbackIds: const <String>[],
        droppedIds: const <String>[],
      );
    }

    final StringBuffer out = StringBuffer();
    final List<String> emotions = <String>[];
    final List<String> textFallbackIds = <String>[];
    final List<String> droppedIds = <String>[];
    final List<String> rawKeptIds = <String>[];
    final List<String> markerIds = <String>[];
    // 语义池走目录缓存（`SceneCatalog.forPack`），与动作调度器同一份：
    // 若这里直读 `manifest.semanticPools`，池子的生效时机就会和调度器分叉。
    final Map<String, List<String>> semPools =
        SceneCatalog.forPack(pack)?.semanticPools ??
        const <String, List<String>>{};

    int cursor = 0;
    for (final RegExpMatch match
        in PartnerEmotionMarker.tolerantPattern.allMatches(source)) {
      if (match.start > cursor) {
        out.write(source.substring(cursor, match.start));
      }
      final String raw = match.group(0)!;
      final String id = match.group(1)!;
      final bool prefixed = raw.startsWith(PartnerEmotionMarker.open);
      markerIds.add(id);

      // 只问「pack 能不能给出路径」，不再拿 emotionIds 当可播闸：槽位 id
      // 也在这条路上解析。
      //
      // **顺序必须是「本体先、池子后」**，与 [ActionPath.resolveSemanticPath]
      // 内部「本体键在前」同一口径：
      // 1. `ActionPath.of`：这个 id 本身就是槽位或动作，路径唯一且稳定；
      // 2. 语义池：id 不是真动作（`shy` / `festival` 这类语义标签）时才随机抽；
      // 3. `emotionAssets`：声明式的八表情兜底。
      //
      // 池子放前面会踩两个坑：`[[emo:sad]]` 会随池子里的 `error` 抽成
      // 另一张图（同一句话两次渲染给了两张脸）；流式增量每帧重编码整段前缀，
      // 抽取还会逐帧跳变。
      String? resolvedPath;
      if (pack != null) {
        resolvedPath = ActionPath.of(pack, id);
        resolvedPath ??= semPools.containsKey(id)
            ? ActionPath.resolveSemanticPath(pack, id, random: random)
            : null;
        resolvedPath ??= pack.manifest.emotionAssets.containsKey(id)
            ? pack.emotionPathFor(id)
            : null;
      }
      if (resolvedPath != null && resolvedPath.isNotEmpty) {
        out.write(inlinePlaceholder);
        emotions.add(resolvedPath);
        cursor = match.end;
        continue;
      }

      // 路径为空：有标签就落文本；未知 id 按标记是否带前缀分流——
      // 带前缀的是内部语法必须删除，裸标记可能是正文双链必须保留。
      final String label = labelOf(id);
      if (label.isNotEmpty) {
        out.write(label);
        textFallbackIds.add(id);
      } else if (prefixed) {
        droppedIds.add(id);
      } else {
        out.write(raw);
        rawKeptIds.add(id);
      }
      cursor = match.end;
    }

    if (cursor < source.length) {
      out.write(source.substring(cursor));
    }

    return InlineEmotionEncoding(
      text: out.toString(),
      emotions: List<String>.unmodifiable(emotions),
      textFallbackIds: List<String>.unmodifiable(textFallbackIds),
      droppedIds: List<String>.unmodifiable(droppedIds),
      rawKeptIds: List<String>.unmodifiable(rawKeptIds),
      markerIds: List<String>.unmodifiable(markerIds),
    );
  }

  /// 从 Markdown 表格行「| `id`：标签 |」里抽出全部标签。
  ///
  /// 表头行与分隔行匹配不上这个模式（表头的 id 是字面量「id」，分隔行没有反引号），
  /// 天然被跳过。标签里不含竖线。
  static Map<String, String> _parseLabels(String catalog) {
    final RegExp row = RegExp(
      r'\|\s*`([A-Za-z0-9_-]+)`：([^|]+?)\s*\|',
    );
    final Map<String, String> out = <String, String>{};
    for (final RegExpMatch m in row.allMatches(catalog)) {
      out[m.group(1)!] = m.group(2)!.trim();
    }
    return Map<String, String>.unmodifiable(out);
  }
}
