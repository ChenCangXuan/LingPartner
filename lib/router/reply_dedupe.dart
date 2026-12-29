/// 最终结论与过程正文的去重（纯函数，可单测）。
///
/// ## 为什么需要
///
/// 一轮里模型可以边说边干活：先吐一段「我先看看日程」，要工具、拿到结果，
/// 再说结论。旧实现把两段按出现顺序拼成一条回复交出去，于是当模型把同一句
/// 话在终态又讲一遍时，用户会在对话里连着看到两遍一模一样的句子——过程一遍、
/// 结论一遍。
///
/// ## 判据
///
/// 只处理「几乎就是同一句话」的情形，宁可少去重也不误删：
///
/// 1. 去首尾空白后与某条过程正文**完全相同**——整段重复，丢掉终态那段；
/// 2. 终态正文是某条过程正文的**后缀或前缀**，且长度占比不低于
///    [kDedupeMinRatio]——模型把过程正文原样接了个尾巴或砍了个头，整段丢掉；
/// 3. 其余情况**原样返回**（包括终态正文为空：空正文原样交回，由上层按
///    「没有正文」处理，这里不替它决定文案）。
///
/// 判据刻意保守：去重是锦上添花，误删一句真结论是事故。占比用码点算而不是
/// 码元，避免表情与补充平面字符把分母算大。
library;

/// 终态正文相对过程正文的最小长度占比（含等于）。
///
/// 0.8 的口径：终态比过程短两成以上时，那多半是**另一句话**（例如过程讲了
/// 三条进展、终态只回一句「都办好了」），这种短句是有信息量的收尾，不能删。
const double kDedupeMinRatio = 0.8;

/// 终态正文 [finalReply] 与过程正文 [intermediates] 重复时返回空串，否则原样返回。
///
/// 返回空串表示「这段不用再说一遍」；调用方（`TurnOutcome.reply`）会把空段
/// 跳过，于是拼出来的正文里这句话只出现一次——由过程那段承担。
String dedupeFinalAgainstIntermediates(
  String finalReply,
  List<String> intermediates,
) {
  final String tail = finalReply.trim();
  if (tail.isEmpty) return finalReply;
  final int tailLength = tail.runes.length;
  for (final String raw in intermediates) {
    final String piece = raw.trim();
    if (piece.isEmpty) continue;
    if (piece == tail) return '';
    if (piece.runes.length * kDedupeMinRatio > tailLength) continue;
    if (piece.endsWith(tail) || piece.startsWith(tail)) return '';
  }
  return finalReply;
}
