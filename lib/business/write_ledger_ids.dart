/// 域账本里两个 JSON 列的**只读还原**（纯函数，无 IO、无异常）。
///
/// ## 为什么单独一个文件
///
/// 写链幂等（W3-1 §4.5）要在**写入之前**查账本：同一 `(planId, stepIndex)`
/// 已经提交过，就跳过写入、把真实业务 ID 从账本还原出来计入回执。
///
/// 这一步只允许读账本的**六列**（`operation_id` / `status` /
/// `record_ids_json` / `placeholder_map_json` / `read_back_hash` / `at`），
/// 所以「怎么从这两列里安全地取出 ID 与占位映射」成了一个被任务域与记录域
/// **共用**的小口径。两个域各写一遍就会分叉（任务域写 `[1,2]`、记录域写
/// `["rec-1"]`，见下），分叉之后幂等跳过会一半命中一半不命中。
///
/// ## 两种既有形态（都必须吃下）
///
/// - 任务域：`[1,2]`（`recordIds.join(',')` 外面套方括号，元素是数字字面量）
/// - 记录域：`["rec-01J9..."]`（`jsonEncode` 出来的真 JSON 数组）
///
/// 两者都是**合法 JSON**，只是元素类型不同。所以这里对元素类型放宽到
/// `String` 与 `int`（`int` 走 `toString`），其余类型跳过。
///
/// ## 失败语义
///
/// **不抛**。账本是旁路事实，读不懂就当作「没记录过」——宁可多写一次
/// （业务侧还有自己的 CAS 与唯一约束兜底），也不能让一条坏账本行把整批
/// 提交打崩。解析失败/形态不符一律返回空表/空映射。
library;

import 'dart:convert';

/// 从 `record_ids_json` 还原真实业务 ID 列表。
///
/// 解析失败、不是 JSON 数组、空串、`null` 一律返回空表（不抛）。
/// 元素为 `String` 直接取；为 `int` 走 `toString`（任务域的 `[1,2]` 形态）；
/// 其余类型（`null` / `double` / 嵌套结构）跳过该元素，不影响其余元素。
List<String> parseRecordIdsJson(String? raw) {
  if (raw == null) return const <String>[];
  final String text = raw.trim();
  if (text.isEmpty) return const <String>[];
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return const <String>[];
  }
  if (decoded is! List) return const <String>[];
  final List<String> ids = <String>[];
  for (final Object? element in decoded) {
    if (element is String) {
      if (element.isNotEmpty) ids.add(element);
    } else if (element is int) {
      ids.add(element.toString());
    }
  }
  return ids;
}

/// 从 `placeholder_map_json` 还原占位符映射。
///
/// 解析失败、不是 JSON 对象、`null` 一律返回空映射（不抛）。
/// **值必须是字符串**：非字符串的值（数字/布尔/嵌套结构）跳过该键——
/// 占位符的语义是「这个占位符被换成了哪个真实 ID」，而真实 ID 在本工程里
/// 一律是字符串（任务域是整数的十进制写法，记录域是 `rec-...`）。
Map<String, String> parsePlaceholderMapJson(String? raw) {
  if (raw == null) return const <String, String>{};
  final String text = raw.trim();
  if (text.isEmpty) return const <String, String>{};
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return const <String, String>{};
  }
  if (decoded is! Map) return const <String, String>{};
  final Map<String, String> map = <String, String>{};
  decoded.forEach((Object? key, Object? value) {
    if (key is String && value is String) map[key] = value;
  });
  return map;
}
