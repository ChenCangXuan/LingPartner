/// 识别用户对上一轮召回记忆的显式事实型追问。
library;

import 'model_client.dart';

final RegExp _factualQuestion = RegExp(
  r'[?？]|什么|哪里|在哪|哪儿|哪个|怎么|为什么|谁|多少|几[号点个条次天时]|'
  r'何时|什么时候|记得|刚才|刚刚|之前|前面|再说|再讲|是不是|有没有|吗|呢',
);
final RegExp _explicitBackReference = RegExp(
  r'刚才|刚刚|之前|前面|你记得|还记得|再说|再讲|那个|这件事|上面',
);
final RegExp _tokenPattern = RegExp(r'[a-z0-9]+|[\u4e00-\u9fff]+');
final RegExp _asciiWord = RegExp(r'^[a-z0-9]+$');
const Set<String> _stopBigrams = <String>{
  '什么',
  '哪里',
  '在哪',
  '哪儿',
  '哪个',
  '怎么',
  '为什',
  '么样',
  '刚才',
  '刚刚',
  '之前',
  '前面',
  '那个',
  '这个',
  '一下',
  '来着',
  '说的',
  '记得',
  '还说',
  '再说',
  '可以',
  '是不是',
  '有没有',
};

/// 是否属于「同一件事的显式追问」。
///
/// 只比较上一轮请求与上一轮召回摘要，不做泛化问答分类；普通无关轮返回 false。
bool isExplicitFactualFollowUp({
  required String currentRequest,
  required String? previousRequest,
  required Iterable<String> previousSummaries,
  required List<ModelMessage> historyMessages,
}) {
  final String current = currentRequest.trim();
  final String previous = previousRequest?.trim() ?? '';
  if (current.isEmpty || previous.isEmpty) return false;
  if (_normalize(current) == _normalize(previous)) return true;
  if (!_factualQuestion.hasMatch(current)) return false;

  final Set<String> currentKeywords = _keywords(current);
  final Set<String> previousKeywords = <String>{
    ..._keywords(previous),
    for (final String summary in previousSummaries) ..._keywords(summary),
  };
  final bool sameTarget =
      currentKeywords.isNotEmpty &&
      previousKeywords.isNotEmpty &&
      currentKeywords.intersection(previousKeywords).isNotEmpty;
  if (sameTarget) return true;

  final bool explicitBackReference = _explicitBackReference.hasMatch(current);
  if (!explicitBackReference) return false;
  final String historyText = historyMessages
      .map((ModelMessage message) => message.content)
      .join('\n');
  final bool previousVisible = previousSummaries.any((String summary) {
    final String trimmed = summary.trim();
    return trimmed.length >= 2 && historyText.contains(trimmed);
  });
  return !previousVisible;
}

String _normalize(String text) =>
    text.toLowerCase().replaceAll(RegExp(r'[\s，。！？、,.!?：:；;]+'), '');

Set<String> _keywords(String text) {
  final Set<String> out = <String>{};
  for (final RegExpMatch match in _tokenPattern.allMatches(
    text.toLowerCase(),
  )) {
    final String token = match.group(0)!;
    if (_asciiWord.hasMatch(token)) {
      if (token.length >= 3) out.add(token);
      continue;
    }
    if (token.length == 2) {
      if (!_stopBigrams.contains(token)) out.add(token);
      continue;
    }
    for (int i = 0; i < token.length - 1; i++) {
      final String bigram = token.substring(i, i + 2);
      if (!_stopBigrams.contains(bigram)) out.add(bigram);
    }
  }
  return out;
}
