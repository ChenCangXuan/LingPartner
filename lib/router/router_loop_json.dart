part of 'router_loop.dart';

String encodeToolResult(ToolResult result) => jsonEncode(result.toJson());

String canonicalToolCallSignature(String name, String rawArgs) {
  final String trimmed = rawArgs.trim();
  if (trimmed.isEmpty) return '$name::{}';
  try {
    final Object? decoded = decodeJsonValue(trimmed);
    return '$name::${jsonEncode(_canonicalizeJsonValue(decoded))}';
  } on FormatException {
    return '$name::$trimmed';
  }
}

Object? _canonicalizeJsonValue(Object? value) {
  if (value is Map) {
    final List<String> keys = <String>[
      for (final Object? k in value.keys) '$k',
    ]..sort();
    return <String, Object?>{
      for (final String key in keys) key: _canonicalizeJsonValue(value[key]),
    };
  }
  if (value is List) {
    return <Object?>[
      for (final Object? item in value) _canonicalizeJsonValue(item),
    ];
  }
  return value;
}

/// 把参数 JSON 解成对象。
///
/// 单独抽出来是为了让测试能直接构造「供应商返回了坏 JSON」这一条：
/// 模型给的 arguments 是自由文本，坏 JSON 是**常态**而不是异常。
Map<String, Object?> _decodeJsonObject(String text) {
  final Object? value = decodeJsonValue(text);
  if (value is Map) {
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> e in value.entries)
        e.key.toString(): e.value,
    };
  }
  throw const FormatException('not_object');
}

/// JSON 解码（薄封装，避免 `dart:convert` 的调用散点）。
///
/// **只解 JSON，不 eval**：模型返回的 arguments 是不可信输入，任何「当代码执行」
/// 的捷径都会把 RW-27 的沙箱变成一个笑话。计算类能力只经 `compute` 工具，
/// 那条路有自己的解释器与黑名单。
Object? decodeJsonValue(String text) => jsonDecode(text);

/// JSON 编码（同上）。
String encodeJsonValue(Object? value) => jsonEncode(value);
