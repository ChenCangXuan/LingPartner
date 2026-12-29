/// compute 求值期的值模型（契约 `02` §2.2.2B T6）。
///
/// 值域刻意收得很窄：`num` / `String` / `bool` / `null` / `List<Object?>` /
/// `Map<Object?, Object?>` / 函数值。**没有** Dart 对象、类型、句柄——
/// 一旦值能携带任意对象，「无 IO、无网络、无文件」就只是命名上的承诺。
///
/// 这里的判定口径（真值、相等、文本化）必须与 `compute_sandbox.dart` 的渲染器
/// 一致，否则同一脚本的草稿与结果会分叉。
library;

import 'compute_sandbox.dart';

/// 逻辑真值。
///
/// 口径：`null`、`false`、`0`、`''` 为假；其余（含空列表与空映射）为真。
/// 空列表**不**当假是刻意的：`if xs { }` 与 `if len(xs) > 0 { }` 必须等价，
/// 把空列表当假会让「有值但为空」的中转态（如 `sum([])` 的累计器）在分支里消失。
bool computeTruthy(Object? value) {
  if (value == null) return false;
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) return value.isNotEmpty;
  return true;
}

/// 深相等：列表与映射按内容比，函数按身份比，其余按 Dart `==`。
///
/// 模型写 `plan["day"] == "2026-11-04"` 靠字符串 `==` 就够；
/// 但 `overlaps(...) == [[...]]` 这类比较必须按内容，否则恒假。
bool computeEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is num && b is num) return a == b;
  if (a is List<Object?> && b is List<Object?>) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (!computeEquals(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map<Object?, Object?> && b is Map<Object?, Object?>) {
    if (a.length != b.length) return false;
    for (final MapEntry<Object?, Object?> entry in a.entries) {
      if (!b.containsKey(entry.key)) return false;
      if (!computeEquals(b[entry.key], entry.value)) return false;
    }
    return true;
  }
  if (a is ComputeCallableValue || b is ComputeCallableValue) return false;
  return a == b;
}

/// 文本化（`+` 遇字符串、`str()`、草稿摘要都用它）。
///
/// 数字整数化：`3.0` 渲染成 `3`——分钟、小时、天数都是数值，草稿里不该出现
/// `90.0 分钟` 这种噪声；真要小数请写 `round(x, 2)`。
String computeText(Object? value) {
  if (value == null) return '';
  if (value is String) return value;
  if (value is num) return _numberText(value);
  if (value is bool) return value ? 'true' : 'false';
  if (value is ComputeCallableValue) return '<fn>';
  return renderComputeValue(
    value,
    maxDepth: 6,
    maxChars: 4000,
    maxEntries: 2000,
  );
}

String _numberText(num value) {
  if (value is int) return value.toString();
  final double d = value.toDouble();
  if (d.isNaN || d.isInfinite) return d.toString();
  if (d == d.roundToDouble() && d.abs() < 1e15) return d.round().toString();
  return d.toString();
}

/// 除法的确定性口径：`/` 一律 double（与 Dart 一致），整除用 `intDiv`。
double computeDivNums(num a, num b) => a / b;

// ---------------------------------------------------------------------------
// 参数守卫（库函数的错误码从这里出，才不漂移）
// ---------------------------------------------------------------------------

List<Object?> computeAsList(Object? value, String who) {
  if (value is List<Object?>) return value;
  if (value == null) {
    throw ComputeAbort(
      '${ComputeErrorCodes.typeError}:$who 需要列表，实到 null',
    );
  }
  throw ComputeAbort(
    '${ComputeErrorCodes.typeError}:$who 需要列表，实到 ${value.runtimeType}',
  );
}

Map<Object?, Object?> computeAsMap(Object? value, String who) {
  if (value is Map<Object?, Object?>) return value;
  throw ComputeAbort(
    '${ComputeErrorCodes.typeError}:$who 需要映射，实到 ${value.runtimeType}',
  );
}

num computeAsNum(Object? value, String who) {
  if (value is num) return value;
  if (value is String) {
    final num? parsed = num.tryParse(value.trim());
    if (parsed != null) return parsed;
    throw ComputeAbort('${ComputeErrorCodes.typeError}:$who 文本「$value」不是数字');
  }
  throw ComputeAbort(
    '${ComputeErrorCodes.typeError}:$who 需要数字，实到 ${value.runtimeType}',
  );
}

String computeAsString(Object? value, String who) {
  if (value is String) return value;
  if (value == null) return '';
  if (value is num || value is bool) return computeText(value);
  throw ComputeAbort(
    '${ComputeErrorCodes.typeError}:$who 需要字符串，实到 ${value.runtimeType}',
  );
}

/// 下标归一化：负数从尾部数；越界返回 null（不抛）。
///
/// 越界返回 null 而不是报错，是因为模型大量写「探测式」访问
/// （`plan["day3"]` 可能不存在）。让它抛错只会换来一次整脚本重跑。
int? computeNormalizeIndex(Object? raw, int length, String who) {
  if (raw == null) return null;
  final num value;
  if (raw is num) {
    value = raw;
  } else if (raw is String) {
    final num? parsed = num.tryParse(raw);
    if (parsed == null) return null;
    value = parsed;
  } else {
    return null;
  }
  final int adjusted = value.toInt() < 0 ? value.toInt() + length : value.toInt();
  if (adjusted < 0 || adjusted >= length) return null;
  return adjusted;
}
