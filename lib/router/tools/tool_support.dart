/// 工具族的公共支撑：参数读取、稳定错误码、把「函数」包成 [RouterTool]。
///
/// 为什么要这一层：十三在用族的三十多个工具如果各写各的参数校验，错误码必然分叉
/// （同一个「没传 id」在 T1 报 `missing_argument`、在 T2 报 `need id`）。
/// 参数读取集中在这里，错误码就只有一个来源。
library;

import 'dart:async';
import 'dart:convert';

import '../../core/compute/compute_sandbox.dart';
import '../tool_api.dart';
import 'domain_ports.dart';

/// 工具层的稳定码。
abstract final class ToolErrorCodes {
  static const String missingArgument = 'missing_argument';
  static const String badArgument = 'bad_argument';
  static const String notFound = 'not_found';
  static const String mustReadFirst = 'must-read-first';
  static const String batchOverLimit = 'batch_over_limit';
  static const String noPort = 'no_port';
  static const String timeout = 'timeout';
}

/// 参数缺失 / 形状不符（由 [ToolArgs] 抛，被 [FnRouterTool.invoke] 接住转成失败结果）。
final class ArgumentErrorLite implements Exception {
  const ArgumentErrorLite(this.code, this.detail);
  final String code;
  final String detail;

  String get message => detail.isEmpty ? code : '$code:$detail';
}

/// 参数读取器。
abstract final class ToolArgs {
  /// 必填字符串。
  static String needString(Map<String, Object?> args, String name) {
    final Object? value = args[name];
    if (value == null) {
      throw const ArgumentErrorLite(ToolErrorCodes.missingArgument, '');
    }
    if (value is! String || value.trim().isEmpty) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
    }
    return value;
  }

  /// 必填字符串（带自定义名，用于错误消息）。
  static String needStringNamed(Map<String, Object?> args, String name, String label) {
    final Object? value = args[name];
    if (value == null) {
      throw ArgumentErrorLite(ToolErrorCodes.missingArgument, label);
    }
    if (value is! String || value.trim().isEmpty) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, label);
    }
    return value;
  }

  static String? optString(Map<String, Object?> args, String name) {
    final Object? value = args[name];
    if (value == null) return null;
    if (value is String) return value.isEmpty ? null : value;
    return value.toString();
  }

  static int needInt(Map<String, Object?> args, String name) {
    final Object? value = args[name];
    if (value == null) {
      throw ArgumentErrorLite(ToolErrorCodes.missingArgument, name);
    }
    if (value is int) return value;
    if (value is num) return value.toInt();
    final int? parsed = int.tryParse(value.toString());
    if (parsed == null) throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
    return parsed;
  }

  static int? optInt(Map<String, Object?> args, String name) {
    final Object? value = args[name];
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value.toString());
  }

  static bool optBool(Map<String, Object?> args, String name, bool fallback) {
    final Object? value = args[name];
    if (value == null) return fallback;
    if (value is bool) return value;
    final String text = value.toString();
    if (text == 'true') return true;
    if (text == 'false') return false;
    throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
  }

  static List<Object?>? _tryDecodeJsonList(Object? value) {
    if (value is! String) return null;
    final String trimmed = value.trim();
    if (!trimmed.startsWith('[') || !trimmed.endsWith(']')) return null;
    try {
      final Object? decoded = jsonDecode(trimmed);
      if (decoded is List) return decoded.cast<Object?>();
    } on FormatException {
      return null;
    }
    return null;
  }

  static Map<Object?, Object?>? _tryDecodeJsonMap(Object? value) {
    if (value is! String) return null;
    final String trimmed = value.trim();
    if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) return null;
    try {
      final Object? decoded = jsonDecode(trimmed);
      if (decoded is Map) return decoded;
    } on FormatException {
      return null;
    }
    return null;
  }

  /// 字符串数组参数自动解包（契约 `06` §6.2.2 A8）。
  ///
  /// 兼容模型将字符串数组误序列化为 JSON 数组字符串（如 `'["a","b"]'`），
  /// 自动反序列化为 `List<String>` 并逐项校验元素为字符串。
  static List<String> stringListArg(
    Map<String, Object?> args,
    String name, {
    bool required = false,
    bool allowSingleString = false,
    bool rejectBlankItems = true,
  }) {
    Object? value = args[name];
    if (value == null) {
      if (required) {
        throw ArgumentErrorLite(ToolErrorCodes.missingArgument, name);
      }
      return const <String>[];
    }

    if (value is String) {
      final String trimmed = value.trim();
      final List<Object?>? unwrapped = _tryDecodeJsonList(trimmed);
      if (unwrapped != null) {
        value = unwrapped;
      } else if (trimmed.startsWith('[')) {
        // 以 '[' 开头却不是合法 JSON 数组串：显式拒绝，不伪装成单元素。
        throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
      } else if (allowSingleString) {
        if (rejectBlankItems && trimmed.isEmpty) {
          throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
        }
        return <String>[value];
      } else {
        throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
      }
    }

    if (value is! List<Object?>) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
    }

    final List<String> out = <String>[];
    for (final Object? element in value) {
      if (element is! String) {
        throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
      }
      if (rejectBlankItems && element.trim().isEmpty) {
        throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
      }
      out.add(element);
    }
    if (required && out.isEmpty) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
    }
    return out;
  }

  static List<Object?> needList(Map<String, Object?> args, String name) {
    Object? value = args[name];
    if (value == null) {
      throw ArgumentErrorLite(ToolErrorCodes.missingArgument, name);
    }
    final List<Object?>? unwrapped = _tryDecodeJsonList(value);
    if (unwrapped != null) value = unwrapped;
    if (value is! List<Object?>) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
    }
    return value;
  }

  /// 必填的 id 列表：既接受 `["a","b"]`，也接受单值 `"a"` 或 JSON 编码数组串 `'["a","b"]'`。
  static List<String> needIds(Map<String, Object?> args, String name) {
    Object? value = args[name];
    if (value == null) {
      throw ArgumentErrorLite(ToolErrorCodes.missingArgument, name);
    }
    final List<Object?>? unwrapped = _tryDecodeJsonList(value);
    if (unwrapped != null) {
      value = unwrapped;
    } else if (value is String) {
      if (value.trim().isEmpty) {
        throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
      }
      return <String>[value];
    }
    if (value is! List<Object?>) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
    }
    final List<String> out = <String>[];
    for (final Object? element in value) {
      if (element == null) continue;
      final List<Object?>? nested = _tryDecodeJsonList(element);
      if (nested != null) {
        for (final Object? sub in nested) {
          if (sub == null) continue;
          final String text = sub.toString().trim();
          if (text.isNotEmpty) out.add(text);
        }
        continue;
      }
      final String text = element.toString();
      if (text.trim().isNotEmpty) out.add(text);
    }
    if (out.isEmpty) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
    }
    return out;
  }

  static List<String> optIds(Map<String, Object?> args, String name) {
    final Object? raw = args[name];
    if (raw == null) return const <String>[];
    final List<Object?>? unwrapped = _tryDecodeJsonList(raw);
    if (unwrapped != null) {
      if (unwrapped.isEmpty) return const <String>[];
      return needIds(<String, Object?>{name: unwrapped}, name);
    }
    if (raw is String && raw.trim().isEmpty) return const <String>[];
    if (raw is List && raw.isEmpty) return const <String>[];
    return needIds(args, name);
  }

  static Map<String, Object?> needMap(Map<String, Object?> args, String name) {
    Object? value = args[name];
    if (value == null) {
      throw ArgumentErrorLite(ToolErrorCodes.missingArgument, name);
    }
    final Map<Object?, Object?>? unwrapped = _tryDecodeJsonMap(value);
    if (unwrapped != null) value = unwrapped;
    if (value is! Map) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
    }
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in value.entries)
        '${entry.key}': entry.value,
    };
  }

  static Map<String, Object?>? optMap(Map<String, Object?> args, String name) {
    if (args[name] == null) return null;
    return needMap(args, name);
  }

  static List<Map<String, Object?>> needMapList(
    Map<String, Object?> args,
    String name,
  ) {
    final List<Object?> raw = needList(args, name);
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Object? item in raw) {
      final Object? element = _tryDecodeJsonMap(item) ?? item;
      if (element is! Map) {
        throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$name[]');
      }
      out.add(<String, Object?>{
        for (final MapEntry<Object?, Object?> entry in element.entries)
          '${entry.key}': entry.value,
      });
    }
    return out;
  }

  /// 枚举参数：不在闭集里就拒（提醒覆盖项、投递模式、触达信道都靠它把关）。
  static String needEnum(
    Map<String, Object?> args,
    String name,
    List<String> allowed,
  ) {
    final String value = needStringNamed(args, name, name);
    if (!allowed.contains(value)) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$name(可选 ${allowed.join('|')})');
    }
    return value;
  }

  static String? optEnum(
    Map<String, Object?> args,
    String name,
    List<String> allowed,
    String? fallback,
  ) {
    final String? value = optString(args, name);
    if (value == null) return fallback;
    if (!allowed.contains(value)) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$name(可选 ${allowed.join('|')})');
    }
    return value;
  }

  static DateTime needIso(Map<String, Object?> args, String name) {
    final String text = needStringNamed(args, name, name);
    final DateTime? parsed = DateTime.tryParse(text);
    if (parsed == null) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$name(需 ISO-8601)');
    }
    return parsed.toUtc();
  }

  static DateTime? optIso(Map<String, Object?> args, String name) {
    final String? text = optString(args, name);
    if (text == null) return null;
    final DateTime? parsed = DateTime.tryParse(text);
    if (parsed == null) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$name(需 ISO-8601)');
    }
    return parsed.toUtc();
  }

  /// 记录里的必填非空字符串字段（如 `fields.title`）。
  static void requireNonEmptyString(
    Map<String, Object?> record,
    String key,
    String label,
  ) {
    final Object? value = record[key];
    if (value is! String || value.trim().isEmpty) {
      throw ArgumentErrorLite(ToolErrorCodes.missingArgument, label);
    }
  }

  /// 从记录里取 id（批量项的形状是 `{id, ...}`）。
  static String idOf(Map<String, Object?> record, String label) {
    final Object? value = record['id'];
    if (value == null || value.toString().trim().isEmpty) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$label.id');
    }
    return value.toString();
  }

  /// 记录里某个字段必须是映射（批量项的 `patch`）。
  static Map<String, Object?> mapOf(
    Map<String, Object?> record,
    String key,
    String label,
  ) {
    final Object? value = _tryDecodeJsonMap(record[key]) ?? record[key];
    if (value is! Map) {
      throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$label.$key');
    }
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in value.entries)
        '${entry.key}': entry.value,
    };
  }
}

/// 顶层便捷入口：同 [ToolArgs.stringListArg]，自动解包 JSON 数组字符串。
List<String> stringListArg(
  Map<String, Object?> args,
  String name, {
  bool required = false,
  bool allowSingleString = false,
  bool rejectBlankItems = true,
}) => ToolArgs.stringListArg(
  args,
  name,
  required: required,
  allowSingleString: allowSingleString,
  rejectBlankItems: rejectBlankItems,
);

/// 把「规格 + 处理函数」包成 [RouterTool]。
///
/// 失败口径统一在这里：
/// - [ArgumentErrorLite] → `missing_argument:` / `bad_argument:`
/// - [DomainFailure] → 端口给的稳定码（`must-read-first` 等）
/// - 其余异常**继续上抛**，交给注册表压成 `tool_error:<类型名>`
///   （那是未知故障，不该被工具层伪装成稳定码）。
final class FnRouterTool implements RouterTool {
  FnRouterTool({
    required this.spec,
    required FutureOr<ToolResult> Function(Map<String, Object?> args) handler,
  }) : _handler = handler;

  @override
  final ToolSpec spec;

  final FutureOr<ToolResult> Function(Map<String, Object?> args) _handler;

  @override
  Future<ToolResult> invoke(Map<String, Object?> arguments) async {
    try {
      return await _handler(arguments);
    } on ArgumentErrorLite catch (error) {
      return ToolResult.fail(error.message);
    } on DomainFailure catch (failure) {
      return ToolResult.fail(
        failure.detail == null ? failure.code : '${failure.code}:${failure.detail}',
      );
    } on ComputeAbort catch (abort) {
      // T7 复用 T6 的日期语义（一份实现两处用），它的稳定码要原样透出：
      // 「单位不认识」是模型的用法错误，不是壳的未知故障，不该被压成 tool_error。
      return ToolResult.fail(abort.code);
    } on ArgumentError catch (error) {
      // 端口层抛的 ArgumentError 说的是「入参不对」（比如工作区没登记），
      // 不是壳的未知故障：压成 tool_error:<类型名> 会把原因吃掉，模型只能瞎猜。
      // 这里给一句脱敏后的人话，模型才知道该改哪个入参。
      return ToolResult.fail(redactArgumentMessage(error.message));
    }
  }
}

/// 把 ArgumentError 的 message 脱敏成人可读的稳定码串。
///
/// 只做四件事：
/// - 折叠连续空白成单空格；
/// - 把 Windows 盘符路径与 POSIX 绝对路径替换成占位符（不让本机目录流进工具回执）；
/// - 长度上限 200 字，超出截断并补省略号；
/// - 空 message 回落 [ToolErrorCodes.badArgument]。
///
/// **不含路径的串必须原样保留**（unregistered_workspace:eng-ws-a 这类稳定码
/// 是模型改入参的唯一线索，脱敏成一句话反而把它毁了）。
String redactArgumentMessage(Object? message) {
  String text = message?.toString() ?? '';
  text = text.trim();
  if (text.isEmpty) return ToolErrorCodes.badArgument;
  // Windows 盘符路径：C:\Projects\X、c:/dev/x。
  text = text.replaceAll(
    RegExp(r'[A-Za-z]:[\\/][^\s，。；;、）)]*'),
    '<path>',
  );
  // POSIX 绝对路径：/home/u/proj、/tmp/ws-a。
  text = text.replaceAll(
    RegExp(r'(?:/[^\s，。；;、）)]+)+'),
    '<path>',
  );
  // 折叠连续空白。
  text = text.replaceAll(RegExp(r'\s+'), ' ');
  text = text.trim();
  if (text.isEmpty) return ToolErrorCodes.badArgument;
  if (text.length > 200) {
    return '${text.substring(0, 200)}…';
  }
  return text;
}

/// 写链前置：读纪律与批量上限的**工具层**校验（端口侧还会再查一遍）。
///
/// 返回 null 表示放行；否则返回给模型的失败结果（含未读 id，让它知道要先读哪几条）。
ToolResult? guardWrite({
  required WriteContext context,
  required List<String> ids,
}) {
  if (ids.length > context.batchLimit) {
    return ToolResult.fail(
      '${ToolErrorCodes.batchOverLimit}(单次上限 ${context.batchLimit} 条，请分批)',
    );
  }
  final List<String> unread = context.ledger.missing(context.domain, ids);
  if (unread.isNotEmpty) {
    return ToolResult.fail(
      '${ToolErrorCodes.mustReadFirst}(未读：${unread.join(',')})',
    );
  }
  return null;
}

/// JSON Schema 参数的简写构造。
Map<String, Object?> toolParams(
  Map<String, Map<String, Object?>> properties, {
  List<String> required = const <String>[],
}) =>
    <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        for (final MapEntry<String, Map<String, Object?>> entry
            in properties.entries)
          entry.key: <String, Object?>{
            'type': entry.value['type'] ?? 'string',
            if (entry.value['description'] != null)
              'description': entry.value['description'],
            if (entry.value['enum'] != null) 'enum': entry.value['enum'],
            if (entry.value['items'] != null) 'items': entry.value['items'],
          },
      },
      if (required.isNotEmpty) 'required': required,
    };

/// 参数描述用的小助手。
Map<String, Object?> param(String type, String description) =>
    <String, Object?>{'type': type, 'description': description};
