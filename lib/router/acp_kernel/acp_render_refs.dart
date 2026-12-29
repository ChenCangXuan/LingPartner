/// 引用标签渲染与 token 快照稳定性（纯 Dart 零 IO）。
library;

import 'acp_types.dart';
import 'acp_refs.dart';
import 'acp_prune.dart';
import 'acp_prompts.dart';

/// 渲染策略闭集。
enum AcpRenderStrategy { all, live, missing }

/// 把毫秒时间戳渲染成固定宽度时间标签。无输入时返回空串。
///
/// **按设备本地钟点渲染**（[offsetMinutes] 缺省取设备时区）。这个标签会跟着
/// 引用号进入模型看到的正文，若按 UTC 渲染，模型会把标签上的钟点当成「现在
/// 几点」——用户实测里「晚上 5:30 提醒我」被答成「已经过去两个多小时」就是
/// 这一类错位。偏移可注入，测试才不用跟着跑测试的机器换时区。
String formatTagTime(int? timestampMs, {int? offsetMinutes}) {
  if (timestampMs == null) return '';
  final int offset = offsetMinutes ?? DateTime.now().timeZoneOffset.inMinutes;
  final DateTime at = DateTime.fromMillisecondsSinceEpoch(
    timestampMs,
    isUtc: true,
  ).add(Duration(minutes: offset));
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
}

/// 摘要块防公文/速记传染免责句（追加在免责头末尾）。
const String kAcpAntiShorthandReminder =
    '仅供回忆事实，回复时请保持日常微信口语，勿模仿速记排版。';

/// 将已压缩 [AcpBlock] 渲染为统一用户态信封正文（契约 `04` §4.7.2）。
///
/// 禁止在中途以 `role: "system"` 注入摘要块；统一采用 `ModelMessage.user` 包装，
/// 附 `[历史对话摘要块 #bN | seq a..b]` 头与免责声明 [kAcpDisclaimerLines]。
String renderCompressedBlockEnvelope(
  AcpBlock block, {
  int? seqStart,
  int? seqEnd,
}) {
  final String seqSpan =
      (seqStart != null && seqEnd != null) ? ' | seq $seqStart..$seqEnd' : '';
  final String header = '[历史对话摘要块 #${block.blockId}$seqSpan]';
  final String disclaimer = <String>[
    ...kAcpDisclaimerLines,
    kAcpAntiShorthandReminder,
  ].join('\n');
  final String topicLine =
      (block.topic != null && block.topic!.trim().isNotEmpty)
          ? '主题：${block.topic!.trim()}\n'
          : '';
  return '$header\n$disclaimer\n\n$topicLine${block.summary}';
}

/// 渲染结果。tokenSnapshot 仅在可解析消息上生成。
class AcpRenderResult {
  const AcpRenderResult(this.messages, this.state);
  final List<AcpMessage> messages;
  final AcpState state;
}

/// 给可见消息渲染引用标签，并锁定稳定 token 快照。
AcpRenderResult renderVisibleRefs({
  required List<AcpMessage> messages,
  required AcpState state,
  required TokenCounter countTokens,
  AcpRenderStrategy strategy = AcpRenderStrategy.all,
}) {
  final assignment = assignRefs(
    messages: messages,
    existing: state.refs,
    nextIndex: state.nextRefIndex,
  );
  final rendered = <AcpMessage>[];
  final snapshot = <String, int>{};
  for (final message in messages) {
    final ref = assignment.map.refForRaw(message.id);
    var text = message.text;
    if (ref != null && ref != kBlockedRef && !isSummaryMessageId(message.id)) {
      final time = formatTagTime(message.timestampMs);
      final prefix = time.isEmpty ? ref : '$ref $time';
      if (!text.startsWith(prefix)) text = '$prefix $text';
      if (!state.tokenSnapshot.containsKey(ref)) snapshot[ref] = countTokens(text);
    }
    rendered.add(message.copyWith(text: text));
  }
  final nextState = state.copy()
    ..refs = assignment.map
    ..nextRefIndex = assignment.nextIndex;
  nextState.tokenSnapshot.addAll(snapshot);
  return AcpRenderResult(rendered, nextState);
}
