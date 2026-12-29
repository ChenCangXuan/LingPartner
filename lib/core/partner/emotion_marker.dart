/// 段尾 inline 表情标记的解析（契约 §7.5）。
///
/// 「唯一轻量标记为 `[[emo:<emotionId>]]`，emotionId 必须来自当前 pack
/// manifest 的闭集，由系统提示词注入。标记先于 Markdown 解析且不被其改写，
/// plain 同样解析……未知/损坏 ID 回退语义标签文本或静态兜底，原标记不裸露
/// 在正文，上下文不丢失。」
///
/// 解析结果是**有序片段**：文本片段与表情片段交替。源文本保留标记作为位置
/// 唯一真源；会话另存 emotionId、语义标签和解析时 packVersion 的解析快照，
/// 不存渲染后的 HTML/span 树。
class PartnerEmotionMarker {
  PartnerEmotionMarker._();

  static const open = '[[emo:';
  static const close = ']]';

  /// 完整标记的正则：ID 只允许字母/数字/下划线/连字符，避免把任意 HTML 或
  /// 路径当作表情。
  static final pattern = RegExp(r'\[\[emo:([A-Za-z0-9_-]+)\]\]');

  /// 容错标记：`[[<id>]]` 与既有 `[[emo:<id>]]` 都识别。
  ///
  /// 裸标记的 id 必须落在当前 pack 闭集内才当表情；否则整段原样保留为文本，
  /// 避免把 `[[双链笔记]]` 之类内容误伤。带 `emo:` 前缀的标记一律吸收。
  static final RegExp tolerantPattern =
      RegExp(r'\[\[(?:emo:)?([A-Za-z0-9_-]+)\]\]');

  /// 尾部未闭合标记的暂存形状：`[[` 后只允许 ASCII id 字符。
  static final RegExp _pendingTolerant =
      RegExp(r'^\[\[(?:emo:)?[A-Za-z0-9_-]*$');

  /// 流式暂缓的最长裸标记长度；超过此长度按普通文本处理。
  static const int _maxPendingTolerantLength = 32;

  /// 解析文本为片段序列。
  ///
  /// [emotionIds] 是当前 pack 的闭集；[labels] 提供语义标签（唯一来源是 manifest）。
  ///
  /// ## 2026-11-07 修订：删掉硬编中文兜底
  ///
  /// 修前签名有一个带中文默认值的 `String` 参数，未知 id 的兜底链是
  /// 「本 id 的标签 → neutral 的标签 → 那个默认值」。那是**同一套语义的第二份
  /// 手写清单**——manifest 里 `assets['neutral'].label` 改一个字，界面不会跟着变，
  /// 而且没有任何门禁能发现两边已经分叉（契约 `03` §3.10.2 明令禁止）。
  ///
  /// 现在：未知 id 的标签**就是空**，**不借 neutral 的词**。借别人的词会让
  /// 「模型写了一个不存在的动作」在界面上看起来像「平静」，那是假信息。
  /// 渲染层见 `label.isEmpty` 即零宽——但**绝不裸露 `[[emo:`**。
  static List<PartnerEmotionSegment> parse(
    String source, {
    required Set<String> emotionIds,
    Map<String, String> labels = const {},
  }) {
    final segments = <PartnerEmotionSegment>[];
    var cursor = 0;

    for (final match in pattern.allMatches(source)) {
      if (match.start > cursor) {
        segments.add(
          PartnerEmotionSegment.text(source.substring(cursor, match.start)),
        );
      }
      final emotionId = match.group(1)!;
      if (emotionIds.contains(emotionId)) {
        segments.add(
          PartnerEmotionSegment.emotion(
            emotionId: emotionId,
            label: labels[emotionId] ?? '',
            known: true,
          ),
        );
      } else {
        // 未知 ID：标签就是空（不借 neutral 的词，不编造）。
        // 渲染层见 `label.isEmpty` 即零宽；**绝不裸露 `[[emo:`**。
        segments.add(
          PartnerEmotionSegment.emotion(
            emotionId: emotionId,
            label: labels[emotionId] ?? '',
            known: false,
          ),
        );
      }
      cursor = match.end;
    }

    if (cursor < source.length) {
      segments.add(PartnerEmotionSegment.text(source.substring(cursor)));
    }
    return segments;
  }

  /// 容错解析：[parse] 的超集，额外识别闭集内的裸 `[[<id>]]`。
  ///
  /// 带前缀标记沿用既有口径（未知 id 也吸收、标签空、known=false）；裸标记
  /// 仅在 id ∈ [emotionIds] 时作为表情，其余连标记一起原样保留为文本。
  static List<PartnerEmotionSegment> parseTolerant(
    String source, {
    required Set<String> emotionIds,
    Map<String, String> labels = const {},
  }) {
    final segments = <PartnerEmotionSegment>[];
    final pending = StringBuffer();

    void flush() {
      if (pending.isNotEmpty) {
        segments.add(PartnerEmotionSegment.text(pending.toString()));
        pending.clear();
      }
    }

    var cursor = 0;
    for (final match in tolerantPattern.allMatches(source)) {
      pending.write(source.substring(cursor, match.start));
      final raw = match.group(0)!;
      final emotionId = match.group(1)!;
      final known = emotionIds.contains(emotionId);
      if (raw.startsWith(open) || known) {
        flush();
        // 标签只取 manifest 提供的值；未知 id 就是空，绝不借别人的词。
        segments.add(
          PartnerEmotionSegment.emotion(
            emotionId: emotionId,
            label: labels[emotionId] ?? '',
            known: known,
          ),
        );
      } else {
        // 裸标记但 id 不在闭集：连 `[[ ]]` 一起原样保留（双链笔记等）。
        pending.write(raw);
      }
      cursor = match.end;
    }
    pending.write(source.substring(cursor));
    flush();
    return segments;
  }

  /// 流式安全切分：返回可安全展示的前缀长度。
  ///
  /// 「流式对未闭合标记先缓冲」：如果尾部出现 `[[emo:` 开头但未闭合，前缀
  /// 只到该标记之前——避免把半截标记渲染成可见字符后又"跳变"。
  static int safePrefixLength(String source) {
    final lastOpen = source.lastIndexOf(open);
    if (lastOpen >= 0) {
      final tail = source.substring(lastOpen);
      if (!tail.contains(close)) return lastOpen;
    }

    // 容错裸标记：尾部 `[[id` / `[[emo:id` 未闭合时同样暂缓，避免流式过程中
    // 裸露半个标记；中文双链笔记不匹配 ASCII id 形状，不受影响。
    for (var i = source.length - 2; i >= 0; i--) {
      if (!source.startsWith('[[', i)) continue;
      final tail = source.substring(i);
      if (tail.length < _maxPendingTolerantLength &&
          _pendingTolerant.hasMatch(tail)) {
        return i;
      }
      break;
    }
    return source.length;
  }

  /// 不可见占位符：U+FFFC（对象替换符）与零宽/字节序标记。
  ///
  /// U+FFFC 是**轻量层**的行内表情占位（`lib/present/inline_emotion_encoder.dart`
  /// 的 `inlinePlaceholder`，值必须与原生 `PartnerComposer.INLINE_PLACEHOLDER` 同）。
  /// 完整对话页吃的是 `[[emo:<id>]]` 标记，不走这条通道；源文本里混进来的
  /// U+FFFC 渲染出来就是一个空豆腐块，零宽类同样只占位不出字。
  static final RegExp invisiblePlaceholderPattern =
      RegExp('[\uFFFC\uFEFF\u200B\u2060]');

  /// 剥掉源文本里的不可见占位符（渲染与引用进输入框前各过一遍）。
  static String stripInvisiblePlaceholders(String source) =>
      invisiblePlaceholderPattern.hasMatch(source)
          ? source.replaceAll(invisiblePlaceholderPattern, '')
          : source;

  /// 该位置是否落在完整标记边界上（`stream_checkpoint` 只落在这里）。
  static bool isCheckpointSafe(String source) =>
      safePrefixLength(source) == source.length;

  /// 从源文本中取出全部 emotionId（有序，含重复）。
  ///
  /// 供持久化解析快照与审计用；不做闭集过滤（未知 ID 也保留，避免"原文
  /// 有、快照无"的信息丢失）。
  static List<String> emotionIdsIn(String source) =>
      [for (final match in pattern.allMatches(source)) match.group(1)!];
}

/// 解析后的一段。
class PartnerEmotionSegment {
  /// 是否为表情段（false = 文本段）。
  final bool isEmotion;
  final String text;

  /// 表情 id（仅表情段）。
  final String emotionId;

  /// 语义标签（仅表情段；未知 id 时为回退标签）。
  final String label;

  /// id 是否在当前 pack 闭集内。
  final bool known;

  const PartnerEmotionSegment._({
    required this.isEmotion,
    required this.text,
    this.emotionId = '',
    this.label = '',
    this.known = false,
  });

  factory PartnerEmotionSegment.text(String text) =>
      PartnerEmotionSegment._(isEmotion: false, text: text);

  factory PartnerEmotionSegment.emotion({
    required String emotionId,
    required String label,
    required bool known,
  }) => PartnerEmotionSegment._(
    isEmotion: true,
    text: '',
    emotionId: emotionId,
    label: label,
    known: known,
  );

  /// 历史回放用的稳定载荷（不含渲染结果）。
  Map<String, dynamic> toJson() => isEmotion
      ? {
          'kind': 'emotion',
          'emotion_id': emotionId,
          'label': label,
          'known': known,
        }
      : {'kind': 'text', 'text': text};
}
