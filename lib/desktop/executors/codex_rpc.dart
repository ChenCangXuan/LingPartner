part of 'codex_protocol.dart';

enum CodexRpcKind {
  response('response'),
  serverRequest('server-request'),
  notification('notification'),
  unknownResponse('response-unknown'),
  unknown('unknown');

  const CodexRpcKind(this.wire);
  final String wire;
}

/// 截断行只提供诊断线索。只有完整帧能参与后续匹配，并且还须验证来源与请求。
final class CodexRpcEnvelope {
  const CodexRpcEnvelope._(
    this.kind, {
    this.id,
    this.method,
    this.complete = false,
  });

  final CodexRpcKind kind;
  final Object? id;
  final String? method;
  final bool complete;

  static bool _validId(Object? id) =>
      id is String && id.trim().isNotEmpty ||
      id is int && id >= -9007199254740991 && id <= 9007199254740991;

  static const _requests = {
    'item/commandExecution/requestApproval',
    'item/fileChange/requestApproval',
    'item/tool/requestUserInput',
    'item/permissions/requestApproval',
    'mcpServer/elicitation/request',
    'item/tool/call',
  };

  factory CodexRpcEnvelope.read(Object? value) {
    const unknown = CodexRpcEnvelope._(CodexRpcKind.unknown);
    final row = CodexProtocol.object(value);
    if (row == null ||
        (row.containsKey('jsonrpc') && row['jsonrpc'] != '2.0')) {
      return unknown;
    }
    final id = row['id'];
    final hasId = row.containsKey('id');
    final result = row.containsKey('result');
    final error = row.containsKey('error');
    final method = _nonEmpty(row['method']);
    if (row.containsKey('method')) {
      if (method == null ||
          result ||
          error ||
          CodexProtocol.object(row['params']) == null) {
        return unknown;
      }
      if (hasId) {
        if (!_validId(id) || !_requests.contains(method)) return unknown;
        return CodexRpcEnvelope._(
          CodexRpcKind.serverRequest,
          id: id,
          method: method,
          complete: true,
        );
      }
      return CodexRpcEnvelope._(
        CodexRpcKind.notification,
        method: method,
        complete: true,
      );
    }
    if (!_validId(id) || result == error || row.containsKey('params')) {
      return unknown;
    }
    if (error) {
      final detail = CodexProtocol.object(row['error']);
      if (detail?['code'] is! int || detail?['message'] is! String) {
        return unknown;
      }
    }
    return CodexRpcEnvelope._(CodexRpcKind.response, id: id, complete: true);
  }

  /// 只查顶层前八个属性。未经分隔的数字可能还没读完，不能用它认领回执。
  factory CodexRpcEnvelope.prefix(String text) {
    final prefix = text.length > 65536 ? text.substring(0, 65536) : text;
    final properties = _leadingJsonProperties(prefix);
    _LeadingProperty? methodProperty;
    _LeadingProperty? idProperty;
    for (final property in properties) {
      if (property.key == 'method' && methodProperty == null) {
        methodProperty = property;
      }
      if (property.key == 'id' && idProperty == null) idProperty = property;
    }
    final method = methodProperty?.value;
    final id = idProperty?.value;
    final numericId = id is num || (idProperty?.unreadableNumber ?? false);
    final validId = CodexRpcEnvelope._validId(id);
    if (method is String && validId) {
      return CodexRpcEnvelope._(
        CodexRpcKind.serverRequest,
        id: id,
        method: method,
      );
    }
    if (id is int &&
        validId &&
        properties.any(
          (property) => property.key == 'result' || property.key == 'error',
        )) {
      return CodexRpcEnvelope._(CodexRpcKind.response, id: id);
    }
    if (numericId) {
      return const CodexRpcEnvelope._(CodexRpcKind.unknownResponse);
    }
    if (method is String &&
        properties.any((property) => property.key == 'params')) {
      return CodexRpcEnvelope._(CodexRpcKind.notification, method: method);
    }
    return const CodexRpcEnvelope._(CodexRpcKind.unknown);
  }
}

int _endOfString(String text, int first) {
  if (first < 0 || first >= text.length || text.codeUnitAt(first) != 34) {
    return -1;
  }
  var escaped = false;
  for (var index = first + 1; index < text.length; index++) {
    final code = text.codeUnitAt(index);
    if (escaped) {
      escaped = false;
    } else if (code == 92) {
      escaped = true;
    } else if (code == 34) {
      return index + 1;
    }
  }
  return -1;
}

bool _space(int c) => c == 32 || c == 9 || c == 13 || c == 10;

/// jsonDecode 会无声覆盖同名键。先检查对象结构，嵌套字符串中的键不参与外层判定。
void _checkObjectKeys(String text) {
  final keys = <Set<String>?>[];
  var count = 0;
  for (var i = 0; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    if (code == 123 || code == 91) {
      if (keys.length >= 96) throw const FormatException('nesting-limit');
      keys.add(code == 123 ? <String>{} : null);
    } else if (code == 125 || code == 93) {
      if (keys.isEmpty || (keys.removeLast() == null) != (code == 93)) {
        throw const FormatException('invalid-json');
      }
    } else if (code == 34) {
      final end = _endOfString(text, i);
      if (end < 0) throw const FormatException('invalid-json');
      var next = end;
      while (next < text.length && _space(text.codeUnitAt(next))) {
        next++;
      }
      if (next < text.length && text.codeUnitAt(next) == 58) {
        if (++count > 65536) throw const FormatException('key-limit');
        final key = jsonDecode(text.substring(i, end)) as String;
        if (keys.isEmpty || keys.last?.add(key) != true) {
          throw const FormatException('duplicate-key');
        }
      }
      i = end - 1;
    }
  }
  if (keys.isNotEmpty) throw const FormatException('invalid-json');
}

final class _LeadingProperty {
  const _LeadingProperty(this.key, {this.value, this.unreadableNumber = false});

  final String key;
  final Object? value;
  final bool unreadableNumber;
}

bool _isJsonSpace(int code) =>
    (code >= 0x09 && code <= 0x0d) ||
    code == 0x20 ||
    code == 0xa0 ||
    code == 0x1680 ||
    (code >= 0x2000 && code <= 0x200a) ||
    code == 0x2028 ||
    code == 0x2029 ||
    code == 0x202f ||
    code == 0x205f ||
    code == 0x3000 ||
    code == 0xfeff;

int? _skipJsonContainer(String text, int start) {
  if (start >= text.length) return null;
  final opening = text.codeUnitAt(start);
  final closing = opening == 123 ? 125 : (opening == 91 ? 93 : -1);
  if (closing < 0) return null;
  final stack = <int>[closing];
  var escaped = false;
  var inString = false;
  for (var index = start + 1; index < text.length; index++) {
    final code = text.codeUnitAt(index);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (code == 92) {
        escaped = true;
      } else if (code == 34) {
        inString = false;
      }
      continue;
    }
    if (code == 34) {
      inString = true;
      continue;
    }
    if (code == 123) {
      stack.add(125);
    } else if (code == 91) {
      stack.add(93);
    } else if (code == stack.last) {
      stack.removeLast();
      if (stack.isEmpty) return index + 1;
    }
  }
  return null;
}

int? _skipJsonLiteral(String text, int start) {
  for (final literal in const ['true', 'false', 'null']) {
    if (text.startsWith(literal, start)) return start + literal.length;
  }
  return null;
}

bool _isDigit(int code) => code >= 48 && code <= 57;

/// 与上游数字正则一致：整段数字必须由分隔符收尾，不能把 `1e` 或截断的 `12` 当完整编号。
int _matchJsonNumber(String text, int start) {
  var index = start;
  if (index < text.length && text.codeUnitAt(index) == 45) index++;
  if (index >= text.length) return -1;
  final first = text.codeUnitAt(index);
  if (first == 48) {
    index++;
  } else if (first >= 49 && first <= 57) {
    index++;
    while (index < text.length && _isDigit(text.codeUnitAt(index))) {
      index++;
    }
  } else {
    return -1;
  }
  if (index < text.length && text.codeUnitAt(index) == 46) {
    final dot = index;
    index++;
    if (index < text.length && _isDigit(text.codeUnitAt(index))) {
      while (index < text.length && _isDigit(text.codeUnitAt(index))) {
        index++;
      }
    } else {
      index = dot;
    }
  }
  if (index < text.length &&
      (text.codeUnitAt(index) == 101 || text.codeUnitAt(index) == 69)) {
    final exponent = index;
    index++;
    if (index < text.length &&
        (text.codeUnitAt(index) == 43 || text.codeUnitAt(index) == 45)) {
      index++;
    }
    if (index < text.length && _isDigit(text.codeUnitAt(index))) {
      while (index < text.length && _isDigit(text.codeUnitAt(index))) {
        index++;
      }
    } else {
      index = exponent;
    }
  }
  return index;
}

Object? _jsNumber(num value) {
  if (value is double &&
      value.isFinite &&
      value.abs() <= 9007199254740991 &&
      value == value.truncateToDouble()) {
    return value.toInt();
  }
  return value;
}

/// 只扫描顶层前八个属性，不进入 params/result 载荷，也不受嵌套同名键影响。
List<_LeadingProperty> _leadingJsonProperties(String prefix) {
  final properties = <_LeadingProperty>[];
  var cursor = 0;
  void skipWhitespace() {
    while (cursor < prefix.length && _isJsonSpace(prefix.codeUnitAt(cursor))) {
      cursor++;
    }
  }

  bool next() {
    skipWhitespace();
    final separator = cursor < prefix.length ? prefix[cursor] : '';
    cursor++;
    return separator == ',';
  }

  skipWhitespace();
  if (cursor >= prefix.length || prefix[cursor] != '{') return properties;
  cursor++;
  while (properties.length < 8) {
    skipWhitespace();
    final keyEnd = _endOfString(prefix, cursor);
    if (keyEnd < 0) break;
    final String key;
    try {
      key = jsonDecode(prefix.substring(cursor, keyEnd)) as String;
    } on FormatException {
      break;
    }
    cursor = keyEnd;
    skipWhitespace();
    if (cursor >= prefix.length || prefix[cursor] != ':') break;
    cursor++;
    skipWhitespace();
    final current = cursor < prefix.length ? prefix[cursor] : '';
    if (current == '{' || current == '[') {
      properties.add(_LeadingProperty(key));
      final valueEnd = _skipJsonContainer(prefix, cursor);
      if (valueEnd == null) break;
      cursor = valueEnd;
      if (!next()) break;
      continue;
    }
    final literalEnd = _skipJsonLiteral(prefix, cursor);
    if (literalEnd != null) {
      properties.add(_LeadingProperty(key));
      cursor = literalEnd;
      if (!next()) break;
      continue;
    }
    final stringEnd = _endOfString(prefix, cursor);
    if (stringEnd >= 0) {
      try {
        properties.add(
          _LeadingProperty(
            key,
            value: jsonDecode(prefix.substring(cursor, stringEnd)),
          ),
        );
      } on FormatException {
        break;
      }
      cursor = stringEnd;
      if (!next()) break;
      continue;
    }
    final rest = prefix.substring(cursor);
    final matchLength = _matchJsonNumber(rest, 0);
    final numberEnd = cursor + (matchLength < 0 ? 0 : matchLength);
    final delimiter = numberEnd < prefix.length
        ? prefix.codeUnitAt(numberEnd)
        : -1;
    final delimited =
        delimiter == 44 ||
        delimiter == 125 ||
        (delimiter >= 0 && _isJsonSpace(delimiter));
    if (matchLength < 0 || !delimited) {
      if (matchLength >= 0 || rest.isEmpty || rest == '-') {
        properties.add(_LeadingProperty(key, unreadableNumber: true));
      }
      break;
    }
    final Object? number;
    try {
      number = jsonDecode(prefix.substring(cursor, numberEnd));
    } on FormatException {
      properties.add(_LeadingProperty(key, unreadableNumber: true));
      break;
    }
    if (number is! num) {
      properties.add(_LeadingProperty(key, unreadableNumber: true));
      break;
    }
    properties.add(_LeadingProperty(key, value: _jsNumber(number)));
    cursor = numberEnd;
    if (!next()) break;
  }
  return properties;
}
