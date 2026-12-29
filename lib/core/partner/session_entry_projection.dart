/// 会话条目 → 轻量层消息的**中立投影**（契约 `04` §4.7.9 判据①）。
///
/// ## 为什么这个文件存在
///
/// 判据①要求「新建一段对话、重启进程、重新进入会话，之前的气泡仍在」。
/// 气泡真源在 Dart 侧的 `session_history`，而原生轻量层只认
/// `U+FFFC` 占位符 + 有序表情路径表。中间这一步（条目 → 可下发消息）
/// 原先只有一份实现，写在完整对话页里——那是 Flutter 界面层，
/// 轻量层的回填通道 import 它会形成「表现层依赖界面层」的反向边。
///
/// 所以把它搬到 `lib/core/partner/`：两侧都能引，且**只有一份实现**。
///
/// ## 行为一字未改
///
/// 本文件的 [projectSessionEntries] 与 [mergeRestoredMessages] 逐行搬自
/// 完整对话页的同名顶层函数，规则不变：
///
/// - `user` → `fromPartner = false`；
/// - `assistant` → `fromPartner = true`，`text` **原样保留**（含 `[[emo:...]]`）；
/// - `intermediate` → 同上，但 `isProcess = true`（工具调用之前说出口的过程正文，
///   回放时要与终态结论分开呈现，W4 问题 C）；
/// - `toolCall` / `toolResult` / `digest` → **直接跳过不上屏**。
///
/// 下一波会把完整对话页改成 import 本文件、删掉自己那份（见报告的迁移映射）。
library;

import 'emotion_marker.dart';
import 'pack_manifest.dart';
import '../../present/action_catalog.dart';
import '../../present/action_path.dart';
import '../../present/bridge_protocol.dart';
import '../../present/inline_emotion_encoder.dart';
import '../../present/pack_loader.dart';
import '../../router/session_window.dart';

/// 从提示词附录解析 id 的唯一形状：`` `id`：标签 `` 表格行。
///
/// 附录由 `check_action_catalog.py` 生成，是 24 条槽位 id 的真源；
/// 这里只读取，不维护第二份手写清单。
final RegExp _appendixIdPattern = RegExp(r'`([A-Za-z0-9_-]+)`');

Set<String> _idsInAppendix(String appendix) => <String>{
  for (final Match match in _appendixIdPattern.allMatches(appendix))
    match.group(1)!,
};

/// 一张槽位表里的全部合法 id（含 `thinking`/`happy`/`shy`）。
final Set<String> appendixEmotionIds = Set<String>.unmodifiable(<String>{
  ..._idsInAppendix(kActionCatalogAppendix),
});

/// 行内表情闭集：三路并集，缺一路都会让合法标记裸露成文本。
///
/// - `ActionPath.playableIds`：全部可播动作 id（六槽 + 动作池）；
/// - `pack?.emotions.keys`：有行内美术的八态表情；
/// - 槽位表 id 与 pack 自带的语义池键：覆盖
///   `thinking` / `happy` / `shy` 等模型实际会省略 `emo:` 前缀写出的键。
Set<String> partnerEmotionIds({
  required LoadedPack? loadedPack,
  PartnerPackManifest? pack,
}) {
  return Set<String>.unmodifiable(<String>{
    ...ActionPath.playableIds(loadedPack),
    if (loadedPack != null) ...loadedPack.manifest.semanticPools.keys,
    if (loadedPack != null) ...loadedPack.manifest.emotionAssets.keys,
    if (pack != null) ...pack.emotions.keys,
    ...appendixEmotionIds,
    if (pack != null) ...pack.semanticPools.keys,
  });
}

/// 一条已投影的消息（中立载体）。
///
/// 与完整对话页的 `PartnerMessage` 的字段对应关系：
///
/// | 本类 | `PartnerMessage` | 说明 |
/// |---|---|---|
/// | [text] | `text` | 同义：源文本原样保留（含 `[[emo:...]]`） |
/// | [fromPartner] | `fromPartner` | 同义 |
/// | [emotionId] | `emotionId` | 同义：最后一个表情段的 id |
/// | [segments] | `segments` | 同义 |
/// | [packVersion] | `packVersion` | 同义 |
/// | 无 | `card` | 投影从不产生确认卡（恒 null），故不设字段 |
///
/// **为什么不直接复用 `PartnerMessage`**：它带 `card`（`ConfirmCardState`），
/// 那是写链的界面状态机类型，核心层引它会拉进整条写链依赖。
class SessionProjectedMessage {
  const SessionProjectedMessage({
    required this.text,
    required this.fromPartner,
    this.seq,
    this.emotionId,
    this.segments = const <PartnerEmotionSegment>[],
    this.packVersion,
    this.isProcess = false,
  });

  /// **源文本，原样保留（含 `[[emo:...]]` 标记）**。
  ///
  /// 剥掉标记会让「回填的历史」与「刚收到的回复」在同一个字段里出现两种形状，
  /// 按 text 去重随即失效（契约 `07` §7.6.3「源文本保留标记作为位置唯一真源」）。
  final String text;

  /// true = 伙伴，false = 用户。
  final bool fromPartner;

  /// 对应会话历史条目序号（`SessionEntry.seq`，实时回复定位用）。
  final int? seq;

  /// 最后一个表情段的 id（派生值，真实承载是 [segments]）。
  final String? emotionId;

  /// 解析后的有序片段（文本段与表情段交替）。
  final List<PartnerEmotionSegment> segments;

  /// 解析时的 pack 版本快照（回放要说明「按哪一版解析」）。
  final String? packVersion;

  /// 这条是**过程正文**（工具调用之前说出口的那一段）而不是终态结论。
  ///
  /// 界面据此把过程气泡画轻一些；轻量层不看这一位（它只有一条消息流）。
  final bool isProcess;

  /// 最后一个表情段（[emotionId] 派生自它）。
  String? get lastEmotionId {
    for (int i = segments.length - 1; i >= 0; i--) {
      if (segments[i].isEmotion) return segments[i].emotionId;
    }
    return null;
  }

  @override
  String toString() =>
      'SessionProjectedMessage(fromPartner: $fromPartner, text: $text)';
}

/// 把会话窗口条目投影成消息（契约 `04` §4.7.9 的界面侧）。
///
/// **只投影 user / assistant / intermediate**：toolCall、toolResult、digest 是给模型看的历史
/// （工具往返与折叠摘要），用户既看不懂也不需要看。把它们画成气泡，历史里的
/// 技术噪音会立刻淹没真正的对话。
///
/// **`text` 原样保留，含 `[[emo:...]]` 标记**：渲染只走 `segments`。
List<SessionProjectedMessage> projectSessionEntries(
  List<SessionEntry> entries, {
  required Set<String> emotionIds,
  Map<String, String> labels = const <String, String>{},
}) {
  final List<SessionProjectedMessage> messages = <SessionProjectedMessage>[];
  for (final SessionEntry entry in entries) {
    if (entry.kind == SessionEntryKind.user) {
      messages.add(
        SessionProjectedMessage(
          text: entry.text,
          fromPartner: false,
          seq: entry.seq,
        ),
      );
      continue;
    }
    final bool isProcess = entry.kind == SessionEntryKind.intermediate;
    if (entry.kind != SessionEntryKind.assistant && !isProcess) continue;
    // 容错解析：闭集内的裸 `[[thinking]]` 也算表情；标签在 manifest 没有时
    // 从唯一语义附录取，不手写中文。
    final List<PartnerEmotionSegment> segments =
        PartnerEmotionMarker.parseTolerant(
      entry.text,
      emotionIds: emotionIds,
      labels: <String, String>{
        for (final String id in appendixEmotionIds)
          if (labels[id] == null) id: InlineEmotionEncoder.labelOf(id),
        ...labels,
      },
    );
    // 与 `_deliver` 一致：emotionId 取**最后一个**表情段。一条回复可以有
    // 多个表情，界面主表情跟随最后那个才是用户看到的那个。
    String? emotionId;
    for (int i = segments.length - 1; i >= 0; i--) {
      if (segments[i].isEmotion) {
        emotionId = segments[i].emotionId;
        break;
      }
    }
    messages.add(
      SessionProjectedMessage(
        text: entry.text,
        fromPartner: true,
        seq: entry.seq,
        emotionId: emotionId,
        segments: segments,
        isProcess: isProcess,
      ),
    );
  }
  return messages;
}

/// 合并结果：合并后的列表 + 「哪些 restored 真的进了 fresh」。
///
/// [freshIndexes] 是**相对传入的 restored 的下标**（升序，取值恒在
/// [0, restored.length) 区间内）：页面层拿它回原列表取只存在于页面侧的
/// 字段（`worklineIds`），不必再按 (fromPartner, text) 建池——池是按内容
/// 聚合的，同文本重复时本来就分不清谁是谁（契约 `08` §8.4.4）。
///
/// 调用方只读，不得修改两个列表。
class MergeRestoredResult {
  const MergeRestoredResult({
    required this.messages,
    required this.freshIndexes,
  });

  final List<SessionProjectedMessage> messages;
  final List<int> freshIndexes;
}

/// 把回填出来的历史气泡合并进当前列表。
///
/// **历史在前、已有的在后**：restored 来自落库的历史（更老），existing 是
/// 用户在等 IO 期间刚发的。把历史插到后面，时间线就倒着走了。
///
/// **按 (text, fromPartner) 多重集去重**：回填是异步的，同一条可能既已落库、
/// 界面也画过；重复画一条比丢一条更容易被当成「她说两遍」。宁可去重，
/// 也不清空重灌——那会抹掉还没落库的当前对话。
///
/// **幂等**：同一份 restored 再合一次不产生任何变化，回填可以重复触发。
MergeRestoredResult mergeRestoredMessages({
  required List<SessionProjectedMessage> existing,
  required List<SessionProjectedMessage> restored,
}) {
  final Map<String, int> remaining = <String, int>{};
  for (final SessionProjectedMessage message in existing) {
    final String key = messageIdentity(message);
    remaining[key] = (remaining[key] ?? 0) + 1;
  }
  final List<SessionProjectedMessage> merged = <SessionProjectedMessage>[];
  final List<int> freshIndexes = <int>[];
  for (int i = 0; i < restored.length; i++) {
    final SessionProjectedMessage message = restored[i];
    final String key = messageIdentity(message);
    final int count = remaining[key] ?? 0;
    if (count > 0) {
      remaining[key] = count - 1;
      continue;
    }
    merged.add(message);
    freshIndexes.add(i);
  }
  merged.addAll(existing);
  return MergeRestoredResult(messages: merged, freshIndexes: freshIndexes);
}

/// 去重键：角色 + 过程/结论 + 正文。用前缀区分角色与段类，正文再长也不会撞键。
///
/// 段类必须进键：同一句话既可能出现在过程段、也可能出现在终态结论里，
/// 两者在界面上是两条不同的气泡，按正文去重会把其中一条吞掉。
String messageIdentity(SessionProjectedMessage message) =>
    '${message.fromPartner ? 'p' : 'u'}${message.isProcess ? 'm' : 'r'}|${message.text}';

/// 把投影结果转成**原生轻量层能直接贴图**的回填载荷（契约 `07` §7.6.6）。
///
/// ## 为什么编码这一步在这里、而不是在通道实现里
///
/// 编码的唯一实现是 [InlineEmotionEncoder.encode]（`lib/present/inline_emotion_encoder.dart`），
/// 生产链路的追加路径（`lib/main.dart` 里 `appendPartnerBubble(inline.text, emotions: inline.emotions)`）
/// 用的就是它。回填若另写一份，同一个 id 在「刚收到的回复」与「回填的历史」
/// 里会解成不同形态——一条有图、一条有中文标签，而且**没有任何判据能发现**。
///
/// [pack] 为 null（pack 还没加载完）时，小表情按 §7.6.6 的降级链落成标签文本：
/// 那时路径无从谈起，贴图必然失败，落标签是正确降级而不是缺陷。
///
/// **空输入返回空列表**，不是 null：空列表在 Kotlin 侧的语义是「清空消息区」，
/// 那正是「这段会话没有可上屏条目」时要的结果。
List<ComposerRestoreMessage> toComposerRestoreMessages(
  List<SessionProjectedMessage> messages, {
  required LoadedPack? pack,
}) {
  final List<ComposerRestoreMessage> out = <ComposerRestoreMessage>[];
  for (final SessionProjectedMessage message in messages) {
    final InlineEmotionEncoding encoded = InlineEmotionEncoder.encode(
      message.text,
      pack: pack,
    );
    out.add(
      ComposerRestoreMessage(
        text: encoded.text,
        fromPartner: message.fromPartner,
        emotions: encoded.emotions,
      ),
    );
  }
  return out;
}
