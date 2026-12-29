/// 七形态宽容压缩参数解析、反向区间与截断抢救（纯 Dart 零 IO）。
library;

import 'acp_types.dart';
import 'acp_refs.dart';
import 'acp_boundaries.dart';

/// 解析形态。
enum AcpParseKind { canonical, legacy, escaped, arrayString, markdown, wrapped, truncated }

/// 解析诊断。
class AcpParseDiagnostics {
  const AcpParseDiagnostics({
    required this.kind,
    required this.repairs,
  });
  final AcpParseKind kind;
  final List<String> repairs;
}

/// 解析结果。
class AcpParsedCompressInput {
  const AcpParsedCompressInput({
    required this.startRef,
    required this.endRef,
    required this.topic,
    required this.content,
    required this.diagnostics,
  });
  final String startRef;
  final String endRef;
  final String topic;
  final String content;
  final AcpParseDiagnostics diagnostics;
}

String _unescape(String value) => value
    .replaceAll(r'\"', '"')
    .replaceAll(r'\n', '\n')
    .replaceAll(r'\\', r'\');

String _stringValue(Map<String, dynamic> map, String key) {
  final value = map[key];
  return value == null ? '' : value.toString();
}

/// 七形态入口：对象、JSON 字符串、转义字符串、数组首项、Markdown 代码块、外层包裹与截断尾。
AcpParsedCompressInput parseCompressArgs(Object? raw) {
  final repairs = <String>[];
  var kind = AcpParseKind.canonical;
  Map<String, dynamic>? map;
  if (raw is Map) {
    map = Map<String, dynamic>.from(raw);
  } else if (raw is List && raw.isNotEmpty) {
    kind = AcpParseKind.arrayString;
    repairs.add('array-first-item');
    return parseCompressArgs(raw.first);
  } else if (raw is String) {
    var text = raw.trim();
    if (text.startsWith('```')) {
      kind = AcpParseKind.markdown;
      repairs.add('strip-markdown-fence');
      text = text.replaceAll(RegExp(r'^```[a-zA-Z]*'), '').replaceAll(RegExp(r'```$'), '').trim();
    }
    if (text.contains(r'\"') || text.contains(r'\n')) {
      kind = AcpParseKind.escaped;
      repairs.add('unescaped-json-string');
      text = _unescape(text);
    }
    if (!text.startsWith('{') && text.contains('{')) {
      kind = AcpParseKind.wrapped;
      repairs.add('extract-json-object');
      final start = text.indexOf('{');
      final end = text.lastIndexOf('}');
      text = end > start ? text.substring(start, end + 1) : text.substring(start);
    }
    if (!text.endsWith('}') && text.contains('{')) {
      kind = AcpParseKind.truncated;
      repairs.add('truncated-tail');
      final close = text.lastIndexOf('}');
      if (close >= 0) text = text.substring(0, close + 1);
    }
    try {
      map = Map<String, dynamic>.from(Uri.parse('data:application/json,$text').queryParameters);
    } catch (_) {
      map = <String, dynamic>{};
    }
    if (map.isEmpty) {
      final startMatch = RegExp(r'"startId"\s*:\s*"([^"]+)"').firstMatch(text);
      final endMatch = RegExp(r'"endId"\s*:\s*"([^"]+)"').firstMatch(text);
      if (startMatch != null && endMatch != null) {
        map = <String, dynamic>{
          'startId': startMatch.group(1),
          'endId': endMatch.group(1),
        };
      }
    }
  }
  if (map == null) {
    throw AcpRefusal('COMPRESS_ARGS_INVALID', 'compress arguments must be object or string');
  }
  var startRef = _stringValue(map, 'startId');
  var endRef = _stringValue(map, 'endId');
  if (startRef.isEmpty) startRef = _stringValue(map, 'start');
  if (endRef.isEmpty) endRef = _stringValue(map, 'end');
  if (parseBoundary(startRef) == null || parseBoundary(endRef) == null) {
    throw AcpRefusal('COMPRESS_BOUNDARY_INVALID', 'startId and endId must be mNNNNN or bN');
  }
  final pair = orderedRefPair(startRef, endRef);
  if (pair[0] != startRef || pair[1] != endRef) {
    repairs.add('reversed-range-normalized');
    startRef = pair[0];
    endRef = pair[1];
  }
  final content = _stringValue(map, 'content');
  var topic = _stringValue(map, 'topic');
  if (topic.isEmpty) {
    final firstLine = content.split('\n').first.trim();
    if (firstLine.contains(' ') && firstLine.length <= 80) {
      topic = firstLine.substring(0, firstLine.indexOf(' '));
    }
  }
  return AcpParsedCompressInput(
    startRef: startRef,
    endRef: endRef,
    topic: topic,
    content: content,
    diagnostics: AcpParseDiagnostics(kind: kind, repairs: repairs),
  );
}
