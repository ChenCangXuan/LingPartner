typedef CheckPageValues = Map<String, Object?>;

const checkPagesPending = '部分答复尚未取回，请刷新后再追问。';
const _maxLength = 524288;
const _pageSize = 8000;
const _maxTurns = 5;

// 分页可以只含空白，但不能带控制符或把代理对拆开。
bool _validPart(String text) => !text.runes.any(
  (rune) =>
      rune >= 0xd800 && rune <= 0xdfff ||
      rune < 32 && rune != 9 && rune != 10 && rune != 13 ||
      rune == 127,
);

/// 两端只在核对完原回执后调用。每轮按 UTF-16 偏移续读，分页失败不重发原操作。
Future<({CheckPageValues data, bool pending})> readPartnerCheckPages(
  CheckPageValues data,
  Future<CheckPageValues> Function(int turn, int offset) read, {
  CheckPageValues? previous,
}) async {
  final lines = (data['lines'] as List).cast<CheckPageValues>();
  if (!lines.any(
    (line) => line.containsKey('length') || line.containsKey('turn'),
  )) {
    return (data: data, pending: false);
  }

  final work = data['workId'];
  final latest = data['turn'] as int;
  final result = lines.toList();
  final clock = Stopwatch()..start();
  var expected = latest;
  var seenAnswer = false;
  var pending = false;
  // 近期记录按提问成组，尾部可能有提示，不能拿提示行来推算轮次。
  for (var i = lines.length - 1; i >= 0; i--) {
    final line = lines[i];
    final assistant = line['role'] == 'assistant';
    final duplicate = seenAnswer;
    if (line['role'] == 'user') {
      expected--;
      seenAnswer = false;
    } else if (assistant) {
      seenAnswer = true;
    }
    if (!line.containsKey('length') && !line.containsKey('turn')) continue;
    final turn = line['turn'];
    final length = line['length'];
    final prefix = line['text'] as String;
    if (!assistant ||
        duplicate ||
        turn is! int ||
        turn < 1 ||
        turn != expected ||
        latest - turn >= _maxTurns ||
        length is! int ||
        length < prefix.length ||
        length > _maxLength ||
        !_validPart(prefix)) {
      pending = true;
      break;
    }
    if (prefix.length == length) continue;

    // 桌面每三秒刷新。只复用同一线程内已完整读回且前缀一致的答复。
    if (previous != null && previous['workId'] == work) {
      final cached = (previous['lines'] as List)
          .cast<CheckPageValues>()
          .where(
            (old) =>
                old['role'] == 'assistant' &&
                old['turn'] == turn &&
                old['length'] == length,
          )
          .firstOrNull?['text'];
      if (cached is String &&
          cached.length == length &&
          cached.startsWith(prefix)) {
        result[i] = {...line, 'text': cached};
        continue;
      }
    }

    final body = StringBuffer(prefix);
    // 允许服务端在代理对前提早结束一页，同时限制极短分片的请求次数。
    var pages = 0;
    while (body.length < length) {
      final remaining = const Duration(seconds: 30) - clock.elapsed;
      if (++pages > 72 || remaining <= Duration.zero) {
        pending = true;
        break;
      }
      try {
        final page = await read(turn, body.length).timeout(remaining);
        final part = page['text'];
        if (page.length != 5 ||
            page['workId'] != work ||
            page['turn'] is! int ||
            page['turn'] != turn ||
            page['offset'] is! int ||
            page['offset'] != body.length ||
            page['length'] is! int ||
            page['length'] != length ||
            part is! String ||
            part.isEmpty ||
            part.length > _pageSize ||
            part.length > length - body.length ||
            !_validPart(part)) {
          pending = true;
          break;
        }
        body.write(part);
      } on Object {
        pending = true;
        break;
      }
    }
    if (body.length > prefix.length) {
      result[i] = {...line, 'text': body.toString()};
    }
    if (pending) break;
  }
  return (data: {...data, 'lines': result}, pending: pending);
}
