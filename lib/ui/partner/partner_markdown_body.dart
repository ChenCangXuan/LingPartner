/// 对话页正文：本仓富文本底座（`PartnerRichMarkdown`）+ 行内表情。
///
/// ## 这一层只做三件事
///
/// 1. **截尾**：流式时尾部未闭合的 `[[` / `[[emo:` 先截掉，不裸露半个标记；
/// 2. **表情**：`[[id]]` / `[[emo:id]]` 走 `InlinePattern` 换成字形占位；
/// 3. **主题**：按 `ThemeData` 建一次 `GptMarkdownThemeData` 并包上
///    `GptMarkdownTheme`。
///
/// Markdown 的修复、归一化、分块、光标与节流都在
/// `lib/widgets/common/rich_markdown/partner_rich_markdown.dart`。
///
/// ## 为什么必须包 `GptMarkdownTheme`
///
/// `gpt_markdown` 整包 `import 'package:material_ui/material_ui.dart'`（0 处
/// `flutter/material`）。`material_ui` 自带另一套同名不同类型的 `Theme`，
/// 包内 `Theme.of(context)` 拿不到本仓 `MaterialApp` 的主题，会落到
/// `_fallbackTheme` + `ScriptCategory.englishLike`。`GptMarkdownTheme.of`
/// 第一优先级是 `dependOnInheritedWidgetOfExactType<GptMarkdownTheme>`，
/// 包上即绕开断链。**不要**引入 `material_ui` 的 `MaterialApp` 或主题桥。
///
/// ## 表情为什么不能撑开行距
///
/// 正文 `chatBody` 是 15.5sp × height 1.52 = **23.56dp 行盒**（实测单行
/// `TextPainter.height` 24.0、ascent 17.67）。行内表情要求 22dp 直径，
/// 但占位盒**参与行高计算的高度**不能超过正文行盒，否则整段文字被推成
/// 30dp 行距（实测：22dp 占位直接入段 → 两行段高 52~54dp）。
///
/// 做法是把占位拆成两件事：
/// 1. **布局盒**只有正文行盒那么高，段落量到的是它，行距保持原样；
/// 2. **视觉盒**仍是 22dp，用 `OverflowBox` 撑到布局盒外，`RenderParagraph`
///    只在 `size < textSize` 时才裁（`paragraph.dart` 的 `_needsClipping`），
///    行内占位不触发，多出来的 1~4dp 不会被切。
///
/// 裁定见 `docs/decisions/2026-11-22-对话页正文改gpt_markdown与行内表情走InlinePattern.md`：
/// 行内表情走 `InlinePattern` 而**不走 `imageBuilder`**——包内 `imageSpan`
/// 固定 `PlaceholderAlignment.bottom` + `baseline: null`，永远坐底；作者给
/// 「坐基线」留的口子就是 `InlinePattern`。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/emotion_marker.dart';
import '../../core/partner/pack_manifest.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../present/pack_loader.dart';
import '../../widgets/common/rich_markdown/partner_rich_markdown.dart';
import 'inline_action_glyph.dart';

/// 一条消息的正文：Markdown 子集 + 行内表情，可选中。
///
/// 调用方给**原始正文**与**当前包可解析的集合**（由调用方给全，本处不再收窄），剩下的解析在这一层做。
class PartnerMarkdownBody extends StatelessWidget {
  const PartnerMarkdownBody({
    super.key,
    required this.text,
    required this.emotionIds,
    this.loaded,
    this.labels,
    this.messageKey,
    this.isStreaming = false,
    this.selectable = true,
    this.contextMenuBuilder,
    this.onSelectionChanged,
    this.onLinkTap,
  });

  /// 源文本（含 `[[id]]` / `[[emo:id]]` 标记，原样传入）。
  final String text;

  /// 当前包可解析的集合；裸标记只有命中它才算表情，否则原样保留为文本。
  ///
  /// 集合由调用方用 `partnerEmotionIds(...)` 给全，本处不再收窄，
  /// **不要在页面里自写清单**。
  final Set<String> emotionIds;

  /// 当前 pack 的加载结果（表情字形拿路径）。
  final LoadedPack? loaded;

  /// 语义标签来源（表情字形的无障碍标签）。
  final PartnerPackManifest? labels;

  /// 稳定消息键（与行内槽位下标共同构成语义池确定性种子，防止流式每帧闪烁）。
  final String? messageKey;

  /// 该条消息是否还在流式写入：为真时尾部未闭合标记先暂缓（不闪半个）。
  final bool isStreaming;

  /// 是否自带 `SelectionArea`（由外层 [PartnerMessageSelection] 统一接管时传 `false`）。
  final bool selectable;

  /// 长按选中文字后弹什么菜单；为空时走框架默认（系统那套）。
  final SelectableRegionContextMenuBuilder? contextMenuBuilder;

  /// 选区变化回调（菜单据此判断「有没有选中一段」）。
  final ValueChanged<SelectedContent?>? onSelectionChanged;

  /// 点击 Markdown 链接回调（透传至 [PartnerRichMarkdown]）。
  final void Function(String url, String title)? onLinkTap;

  /// 每个 `ThemeData` 只建一次主题（工厂内部会构造整套 `ThemeData`，不便宜）。
  static final Expando<GptMarkdownThemeData> _themes =
      Expando<GptMarkdownThemeData>('partnerMarkdownTheme');

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final TextStyle body = PartnerTypography.chatBody(tokens);

    // 源文本里混进来的不可见占位符（U+FFFC 等）先剥掉：它们在完整对话页
    // 没有任何对应资源，渲染出来只是一个空豆腐块。
    final String cleaned = PartnerEmotionMarker.stripInvisiblePlaceholders(text);
    // 尾部未闭合的 `[[` / `[[emo:` 再截掉：流式中不裸露半个标记。
    final int safe = PartnerEmotionMarker.safePrefixLength(cleaned);
    final String source =
        safe >= cleaned.length ? cleaned : cleaned.substring(0, safe);
    if (source.isEmpty) return const SizedBox.shrink();

    final GptMarkdownThemeData themeData = _themeFor(context, body);
    final List<InlinePattern> patterns = <InlinePattern>[
      _emojiPattern(context, tokens),
    ];

    // 主题必须包在这一层：`PartnerRichMarkdown` 内部按块建 `GptMarkdown`，
    // 每块都要能 `GptMarkdownTheme.of` 到同一份主题。
    return GptMarkdownTheme(
      gptThemeData: themeData,
      child: PartnerRichMarkdown(
        data: source,
        streaming: isStreaming,
        selectable: selectable,
        style: body,
        inlinePatterns: patterns,
        contextMenuBuilder: contextMenuBuilder,
        onSelectionChanged: onSelectionChanged,
        onLinkTap: onLinkTap,
      ),
    );
  }

  /// 行内表情：集合由调用方给全（当前包可解析的集合），本处不再收窄；
  /// 未命中的裸标记原样留文字。
  ///
  /// 正则用无前缀容错式（等价 `PartnerEmotionMarker.tolerantPattern`）：
  /// 模型经常会省略 `emo:` 直接写 `[[thinking]]`。
  InlinePattern _emojiPattern(BuildContext context, PartnerTokenColors tokens) {
    int slotIndex = 0;
    return InlinePattern(
      pattern: PartnerEmotionMarker.tolerantPattern,
      builder: (BuildContext context, RegExpMatch match, TextStyle style) {
        final String raw = match.group(0) ?? '';
        final String? id = match.group(1);
        if (id == null || id.isEmpty) {
          return TextSpan(text: raw, style: style);
        }
        // 带 `emo:` 前缀的一律吸收（未知 id 也不裸露）；裸标记不命中
        // 调用方给的「当前包可解析的集合」就原样保留，
        // 绝不误伤用户写的 [[双链笔记]]。
        final bool prefixed = raw.startsWith('[[emo:');
        if (!prefixed && !emotionIds.contains(id)) {
          return TextSpan(text: raw, style: style);
        }
        final int currentSlot = slotIndex;
        slotIndex += 1;
        // 布局盒只取正文字号那么高（行距量的是它），视觉盒仍是 22dp，
        // 靠 OverflowBox 撑到布局盒外——表情不撑行距，直径不缩水。
        final double layoutHeight = math.min(
          style.fontSize ?? PartnerChatMetrics.inlineEmojiSize,
          PartnerChatMetrics.inlineEmojiSize,
        );
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: SizedBox(
            width: PartnerChatMetrics.inlineEmojiSize,
            height: layoutHeight,
            child: OverflowBox(
              maxWidth: PartnerChatMetrics.inlineEmojiSize,
              maxHeight: PartnerChatMetrics.inlineEmojiSize,
              alignment: Alignment.center,
              child: InlineActionGlyph(
                actionId: id,
                loaded: loaded,
                labels: labels,
                deterministicSeed: InlineActionGlyph.seedFor(
                  messageKey: messageKey,
                  slotIndex: currentSlot,
                  actionId: id,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// 按 `ThemeData` 缓存：主题口径统一在
  /// `partnerRichMarkdownText` 那一份（[partnerMarkdownThemeData]），这里
  /// 只负责「每个 ThemeData 只建一次」。
  static GptMarkdownThemeData _themeFor(BuildContext context, TextStyle body) {
    final ThemeData theme = Theme.of(context);
    final GptMarkdownThemeData? cached = _themes[theme];
    if (cached != null) return cached;
    final GptMarkdownThemeData built = partnerMarkdownThemeData(context, body);
    _themes[theme] = built;
    return built;
  }
}
