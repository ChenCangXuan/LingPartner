/// 超长工具输出 / 结果的按行按字裁剪（远控对话流共用）。
///
/// 从 `remote_stream_bubbles.dart` 原样搬出：裁剪只做字符串运算，不碰任何
/// 界面组件，单独一份更好读，也把气泡文件从七百行上限里让出余量。
library;

/// 长文本按字符数截断的上限。
const int kClipMaxChars = 16000;

/// 截断时保留的头部行数。
const int kClipHeadLines = 60;

/// 截断时保留的尾部行数。
const int kClipTailLines = 140;

/// 截断时保留的总行数（头 + 尾）。
const int kClipMaxLines = kClipHeadLines + kClipTailLines;

/// 长文本裁剪结果。
class RemoteClippedText {
  const RemoteClippedText({
    required this.text,
    required this.truncated,
    this.hiddenLines = 0,
    this.hiddenChars = 0,
  });

  final String text;
  final bool truncated;
  final int hiddenLines;
  final int hiddenChars;
}

/// 超长工具输出 / 结果文本的裁剪：超过 [kClipMaxChars] 字或 [kClipMaxLines] 行时
/// 只保留头 [kClipHeadLines] 行与尾 [kClipTailLines] 行，中间以省略标记代替。
RemoteClippedText clipRemoteLongText(String raw) {
  final List<String> lines = raw.split('\n');
  final bool byLines = lines.length > kClipMaxLines;
  final bool byChars = raw.length > kClipMaxChars;
  if (!byLines && !byChars) {
    return RemoteClippedText(text: raw, truncated: false);
  }
  if (byLines) {
    final List<String> head = lines.take(kClipHeadLines).toList(growable: false);
    final List<String> tail = lines.sublist(lines.length - kClipTailLines);
    final int hidden = lines.length - head.length - tail.length;
    return RemoteClippedText(
      text: '${head.join('\n')}\n…（中间省略 $hidden 行）…\n${tail.join('\n')}',
      truncated: true,
      hiddenLines: hidden,
    );
  }
  final int half = kClipMaxChars ~/ 2;
  int headEnd = raw.lastIndexOf('\n', half);
  if (headEnd <= 0) {
    headEnd = half;
  }
  int tailStart = raw.lastIndexOf('\n', raw.length - half);
  if (tailStart <= headEnd) {
    tailStart = raw.length - half;
  }
  final String head = raw.substring(0, headEnd);
  final String tail = raw.substring(tailStart);
  final int hidden = raw.length - head.length - tail.length;
  return RemoteClippedText(
    text: '$head\n…（中间省略 $hidden 字）…\n$tail',
    truncated: true,
    hiddenChars: hidden,
  );
}
