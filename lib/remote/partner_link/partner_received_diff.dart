/// 仅比较已核对的本机文稿。限制行数和运算规模，不读取文件或访问网络。
enum ReceivedDiffStatus { ready, unsupported, error, stale }

enum ReceivedDiffKind { same, added, removed }

class ReceivedDiffLine {
  const ReceivedDiffLine(this.kind, this.text);

  final ReceivedDiffKind kind;
  final String text;
}

class ReceivedDiffResult {
  const ReceivedDiffResult._(
    this.status,
    this.message, {
    this.label = '',
    this.lines = const [],
    this.added = 0,
    this.removed = 0,
  });

  const ReceivedDiffResult.unsupported(String message)
    : this._(ReceivedDiffStatus.unsupported, message);

  const ReceivedDiffResult.error(String message)
    : this._(ReceivedDiffStatus.error, message);

  const ReceivedDiffResult.stale() : this._(ReceivedDiffStatus.stale, '账号已变化');

  const ReceivedDiffResult.ready(
    String label,
    List<ReceivedDiffLine> lines, {
    required int added,
    required int removed,
  }) : this._(
         ReceivedDiffStatus.ready,
         '',
         label: label,
         lines: lines,
         added: added,
         removed: removed,
       );

  final ReceivedDiffStatus status;
  final String message;
  final String label;
  final List<ReceivedDiffLine> lines;
  final int added, removed;
}

const _maxDiffChars = 60000;
const _maxDiffLines = 240;

ReceivedDiffResult compareReceivedText(
  String oldText,
  String newText,
  String label,
) {
  if (oldText.length > _maxDiffChars || newText.length > _maxDiffChars) {
    return const ReceivedDiffResult.unsupported('文稿较长，本机暂不逐行展开，请分别打开核对。');
  }
  final oldLines = oldText
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n');
  final newLines = newText
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n');
  if (oldLines.length > _maxDiffLines || newLines.length > _maxDiffLines) {
    return const ReceivedDiffResult.unsupported('文稿行数较多，本机暂不逐行展开，请分别打开核对。');
  }
  final oldCount = oldLines.length;
  final newCount = newLines.length;
  final table = List.generate(
    oldCount + 1,
    (_) => List<int>.filled(newCount + 1, 0),
  );
  for (var i = oldCount - 1; i >= 0; i--) {
    for (var j = newCount - 1; j >= 0; j--) {
      table[i][j] = oldLines[i] == newLines[j]
          ? table[i + 1][j + 1] + 1
          : (table[i + 1][j] >= table[i][j + 1]
                ? table[i + 1][j]
                : table[i][j + 1]);
    }
  }
  final lines = <ReceivedDiffLine>[];
  var added = 0;
  var removed = 0;
  var i = 0;
  var j = 0;
  while (i < oldCount || j < newCount) {
    if (i < oldCount && j < newCount && oldLines[i] == newLines[j]) {
      lines.add(ReceivedDiffLine(ReceivedDiffKind.same, oldLines[i]));
      i++;
      j++;
    } else if (j < newCount &&
        (i == oldCount || table[i][j + 1] > table[i + 1][j])) {
      lines.add(ReceivedDiffLine(ReceivedDiffKind.added, newLines[j]));
      added++;
      j++;
    } else {
      lines.add(ReceivedDiffLine(ReceivedDiffKind.removed, oldLines[i]));
      removed++;
      i++;
    }
  }
  return ReceivedDiffResult.ready(
    label,
    List<ReceivedDiffLine>.unmodifiable(lines),
    added: added,
    removed: removed,
  );
}
