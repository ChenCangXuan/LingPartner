/// bundle 的**导出字段定义与包内文本格式**（契约 `10` §10.2.3、§10.2.5）。
///
/// ## 为什么渲染与解析必须在同一个文件里
///
/// `任务/tasks.md` 与 `记录/**/*.md` 是「SQLite 真源 → 文本投影」的**单向**
/// 转换。导出侧写、导入侧读，如果两侧各写一份格式逻辑，就必然漂：导出多写一个
/// 键、导入不认识它，表现为「字段静默丢失」——那正是 P2（`contentSha256`
/// 往返一致）要防的失败形态，而它不会报错。
///
/// 所以本文件同时提供 `render*` 与 `parse*`，并在测试里成对断言
/// （`export_roundtrip_test.dart`）。**禁止在别处另写一份任务行/记录头的
/// 格式逻辑。**
///
/// ## 与 `TaskFieldSpec.exportFields` 的关系
///
/// 任务列的**导出名**真源仍是 `TaskFieldSpec` 的
/// `exportFields`（门禁 `check_task_fields.py` 保证它与 Drift 列集一致）。
/// 本文件不复制那份映射，只引用它；这里定义的是**包内文本形态**
/// （复选框行 + 缩进 YAML 块）与记录 front-matter 的键序。
library;

import 'dart:convert';

/// 安全标题清洗（契约 §10.2.5 原文的六步，顺序不可换）。
///
/// 原文：NFKC → 去控制字符与路径分隔符 → 保留 Unicode 字母/数字/汉字 →
/// 其余替换 `_` → 截断 60 码点 → 空标题落 `无标题`。
///
/// **为什么顺序不可换**：NFKC 会把全角 `／` 归一成 `/`，若先按 `/` 过滤再
/// 归一，那个斜杠就活着进了文件名——一步顺序之差就是一个路径穿越面。
/// 截断在最后，因为前面的替换会改变长度（`_` 与 emoji 的码点数不同）。
abstract final class SafeName {
  /// 中文空标题的落点（§10.2.5 原文）。
  static const String emptyFallback = '无标题';

  /// 标题码点上限（§10.2.5：截断 60 码点）。
  static const int maxCodePoints = 60;

  /// 清洗一个用户可见标题，得到可作文件名的片段。
  static String sanitizeTitle(String raw) {
    // 1. NFKC：全角字母数字、全角斜杠、全角点全部归一。
    String value = _nfkc(raw);
    // 2. 去控制字符与路径分隔符（`/` `\` `:` `*` `?` `"` `<` `>` `|`）。
    //
    // 后七个不是契约点名的「路径分隔符」，但它们是 Windows 与 Android
    // 外部存储共同拒绝的文件名字符，进包后会让「解包到用户选的目录」失败。
    // 宁可替换成 `_` 也不留一个必然失败的路径。
    value = value.replaceAll(_controlOrSeparator, '_');
    // 3. 保留 Unicode 字母/数字/汉字，其余替换 `_`。
    //
    // 用「替换非法字符」而不是「保留白名单」：白名单会把 emoji 之外的
    // 组合附加符、变音符一并杀掉，而它们属于「字母」的扩展。
    final StringBuffer out = StringBuffer();
    for (final int rune in value.runes) {
      if (_isWordRune(rune)) {
        out.writeCharCode(rune);
      } else {
        out.write('_');
      }
    }
    value = out.toString();
    // 4. 连续 `_` 折叠成一个（不是契约原文，但不折叠会让「把 emoji 全换成
    // 下划线」的文件名变成 `_____`，人读不出这是什么）。
    value = value.replaceAll(RegExp('_+'), '_');
    // 5. 首尾下划线与空格去掉。
    value = value.replaceAll(RegExp(r'^[_\s]+|[_\s]+$'), '');
    // 6. 截断 60 码点（不是 60 个 UTF-16 单元：emoji 占两个单元，
    // 按单元截会切出半个代理对，写出非法 UTF-8）。
    final List<int> runes = value.runes.toList(growable: false);
    if (runes.length > maxCodePoints) {
      value = String.fromCharCodes(runes.take(maxCodePoints));
    }
    // 7. 空标题落 `无标题`。
    if (value.isEmpty) return emptyFallback;
    return value;
  }

  /// `folderPath` 逐段规范化（§10.2.5）。
  ///
  /// 返回 `null` 表示该路径**必须拒绝**（含 `.`、`..`、空段、超段数）。
  /// 返回 `[]` 表示「未归档」。
  ///
  /// **拒绝而不是清洗**：`..` 与 `.` 是穿越语义，把 `..` 洗成 `_` 会让
  /// 「用户以为自己把文件放在上一级」变成「它悄悄躺在当前级」——
  /// 那是静默改数据，比失败更糟。
  static List<String>? normalizeFolderPath(String? raw) {
    if (raw == null) return const <String>[];
    final String trimmed = _nfkc(raw).trim();
    if (trimmed.isEmpty) return const <String>[];
    final List<String> segments = <String>[];
    for (final String piece in trimmed.split(RegExp(r'[/\\]'))) {
      final String segment = _nfkc(piece).trim();
      if (segment.isEmpty) return null; // 空段（`a//b`）
      if (segment == '.' || segment == '..') return null;
      if (segment.contains('\u0000')) return null;
      if (segments.length >= maxFolderDepth) return null;
      segments.add(segment);
    }
    return segments;
  }

  /// `folderPath` 段数上限（§10.2.5「段数与段长设上限」，数值归实施）。
  ///
  /// 8 段的理由：4 段已能表达「年份/季度/项目/子项」这种真实结构，
  /// 再深的多半是误操作；上限的存在是为了挡住「一万段路径」这类
  /// 让路径长度爆炸的输入，不是为了限制正常用法。
  static const int maxFolderDepth = 8;

  /// 单段长度上限（码点）。
  static const int maxFolderSegmentCodePoints = 60;

  /// 检查一段 folderPath 的长度（分开判是为了给出精确的拒绝原因）。
  static bool segmentWithinLimit(String segment) =>
      segment.runes.length <= maxFolderSegmentCodePoints;

  /// 依名 `<recordId>-<安全标题>.md`（§10.2.1 原文的命名形态）。
  static String recordFileName(String recordId, String title) =>
      '$recordId-${sanitizeTitle(title)}.md';

  static final RegExp _controlOrSeparator = RegExp(r'[\x00-\x1F\x7F/\\:*?"<>|]');

  /// 是否是「字母 / 数字 / 汉字」。
  ///
  /// 判据用 Unicode 属性近似：ASCII 字母数字、CJK 统一表意文字与扩展 A、
  /// 假名、谚文、以及 `\p{L}` 覆盖的其余字母。Dart 的 RegExp 支持 `\p{L}`
  /// 与 `\p{N}`（`unicode: true`），所以直接用它们，不自造码点表。
  static bool _isWordRune(int rune) {
    if (rune == 0x2D) return true; // `-`：记录 ID 里的连字符要在标题里保留可读
    final String ch = String.fromCharCode(rune);
    return _wordRe.hasMatch(ch);
  }

  static final RegExp _wordRe = RegExp(r'^[\p{L}\p{N}]$', unicode: true);

  /// NFKC 的可执行子集。
  ///
  /// Dart 没有内置 Unicode 归一化，这里手写**包内必需**的那一部分：
  /// 全角 ASCII（U+FF01–U+FF5E → U+0021–U+007E）、全角空格（U+3000 → U+0020）、
  /// 半角假名不处理（不属于本工程的文件名来源）。
  ///
  /// **为什么不做完整 NFKC**：完整实现需要一个几千行的分解表，而本工程的
  /// 标题来源是用户手输中文与模型输出，实际会遇到的只有全角形式。这里
  /// 覆盖了它，其余原样——不假装自己做了 NFKC。
  static String _nfkc(String input) {
    final StringBuffer out = StringBuffer();
    for (final int rune in input.runes) {
      if (rune >= 0xFF01 && rune <= 0xFF5E) {
        out.writeCharCode(rune - 0xFEE0);
      } else if (rune == 0x3000) {
        out.writeCharCode(0x20);
      } else {
        out.writeCharCode(rune);
      }
    }
    return out.toString();
  }
}

/// 任务块的包内文本形态：**复选框行 + 紧随其后的缩进 YAML 块**（§10.2.3）。
///
/// ```
/// - [ ] 写周报
///   task:
///     id: 3
///     status: pending
///     parentTaskId: 1
/// ```
///
/// ## 为什么不用纯 YAML 文件
///
/// 契约 §10.2.3 原文：「Markdown 复选框行 + 紧随其后的缩进 YAML 块
/// （`task:` 键）。**单一文件，不另出机器形态，避免双真源**」。
/// 复选框行给人看（任务树一眼可读），YAML 块给机器读（字段无歧义）。
/// 只出一份，不并列一份 `tasks.yaml`。
///
/// ## 缩进即层级
///
/// 子任务的复选框行缩进 2 个空格/层。**层级同时写在 YAML 的 `parentTaskId`
/// 里**，两处必须一致；不一致即拒绝导入（§10.2.5「文件名与 front-matter
/// 身份不一致即拒绝导入」的同一条纪律扩展到层级）。
abstract final class TaskMarkdownFormat {
  /// 每个父子层级的缩进（空格数）。
  static const int indentPerLevel = 2;

  /// YAML 块的起始键。
  static const String blockKey = 'task:';

  /// 渲染一行任务。
  ///
  /// [fields] 的键必须来自 `TaskFieldSpec.exportFields` 的值（导出名）。
  /// 值为 `null` 的键**写出 `null`** 而不是省略：省略与 null 在 YAML 里
  /// 是两种事实（「没这个字段」vs「这个字段是空」），而契约 §12.6.1 对
  /// `kind` 一列明确要求「null 不在读取时折叠」。
  static String renderTaskLine({
    required int depth,
    required bool completed,
    required String title,
    required Map<String, Object?> fields,
  }) {
    final String pad = ' ' * (depth * indentPerLevel);
    final StringBuffer out = StringBuffer()
      ..writeln('$pad- [${completed ? 'x' : ' '}] ${_singleLine(title)}')
      ..writeln('$pad  $blockKey');
    for (final MapEntry<String, Object?> e in fields.entries) {
      out.writeln('$pad    ${e.key}: ${_scalar(e.value)}');
    }
    return out.toString();
  }

  /// 解析 `tasks.md` 全文。
  ///
  /// 返回 `(depth, completed, title, fields)` 列表，顺序即文件顺序
  /// （导出按 `sortOrder`/`siblingOrder` 排好，导入按同序还原）。
  ///
  /// **失败即抛**：格式不对不允许「尽量解析」。半解析出来的任务树比没有
  /// 任务树难清理得多（用户分不清哪些结构是有效的）——与
  /// `TaskBatchCommitter.commit` 的整批语义同一条理由。
  static List<ParsedTaskLine> parse(String text) {
    final List<String> lines = const LineSplitter().convert(text);
    final List<ParsedTaskLine> out = <ParsedTaskLine>[];
    int i = 0;
    // ---- 前言（可选的清单/分组摘要）----
    //
    // `tasks.md` 的可读性要求它在文件顶部带一段人读摘要（清单名、分组名）。
    // 前言**只允许出现在第一个复选框行之前**，且**不得含 `task:` 块**——
    // 否则一段像任务块的文字会被静默当成任务（§10.2.5 的「文件名与
    // front-matter 身份不一致即拒绝」是同一类错误的镜像）。
    //
    // 解析纪律：第一个 `- [` 行之后，任何非复选框行都是格式错误。
    while (i < lines.length && !lines[i].trimLeft().startsWith('- [')) {
      if (lines[i].trim() == blockKey) {
        throw FormatException('tasks.md 第 ${i + 1} 行：任务块出现在任何复选框行之前');
      }
      i += 1;
    }
    while (i < lines.length) {
      final String line = lines[i];
      if (line.trim().isEmpty) {
        i += 1;
        continue;
      }
      if (!line.trimLeft().startsWith('- [')) {
        throw FormatException('tasks.md 第 ${i + 1} 行不是复选框行');
      }
      final int indent = line.length - line.trimLeft().length;
      if (indent % indentPerLevel != 0) {
        throw FormatException('tasks.md 第 ${i + 1} 行缩进不是 $indentPerLevel 的倍数');
      }
      final int depth = indent ~/ indentPerLevel;
      final String body = line.trimLeft().substring(3); // 去掉 `- [`
      if (!body.startsWith('x] ') && !body.startsWith(' ] ')) {
        throw FormatException('tasks.md 第 ${i + 1} 行的复选框不是 `- [ ]`/`- [x]`');
      }
      final bool completed = body.startsWith('x]');
      final String title = _unescape(body.substring(3));
      i += 1;

      final Map<String, Object?> fields = <String, Object?>{};
      // YAML 块：紧随其后的更深缩进行。
      int? blockIndent;
      bool sawKey = false;
      while (i < lines.length) {
        final String raw = lines[i];
        if (raw.trim().isEmpty) {
          i += 1;
          continue;
        }
        final int nextIndent = raw.length - raw.trimLeft().length;
        if (nextIndent <= indent) break; // 下一行回到同级或更外层
        if (!sawKey) {
          if (raw.trim() != blockKey) {
            throw FormatException('tasks.md 第 ${i + 1} 行应为 `$blockKey`');
          }
          sawKey = true;
          blockIndent = nextIndent;
          i += 1;
          continue;
        }
        if (nextIndent <= blockIndent!) break;
        final String trimmed = raw.trim();
        final int colon = trimmed.indexOf(':');
        if (colon <= 0) {
          throw FormatException('tasks.md 第 ${i + 1} 行不是 `key: value`');
        }
        final String key = trimmed.substring(0, colon).trim();
        final String valueText = trimmed.substring(colon + 1).trim();
        fields[key] = _parseScalar(valueText);
        i += 1;
      }
      if (!sawKey) {
        throw FormatException('任务「$title」缺少 `$blockKey` 块');
      }
      out.add(
        ParsedTaskLine(
          depth: depth,
          completed: completed,
          title: title,
          fields: fields,
        ),
      );
    }
    return out;
  }

  /// 渲染的标题里不允许换行（一行一条）。
  static String _singleLine(String title) =>
      title.replaceAll(RegExp(r'[\r\n]+'), ' ');

  /// 极小 YAML 标量的写与读（只覆盖本格式会用到的类型）。
  ///
  /// **为什么不用 `yaml` 包做这一行**：块级 YAML 需要整段缩进对齐才能解析，
  /// 而每行是独立字段；用包会让「一行一个值」退化成「拼一段 YAML 再解析」，
  /// 错误定位从「第 N 行」变成「整块失败」。字段值类型又是闭集
  /// （字符串 / 整数 / 布尔 / null / ISO 时间 / JSON 文本），手写足够。
  static String _scalar(Object? value) {
    if (value == null) return 'null';
    if (value is bool) return value ? 'true' : 'false';
    if (value is num) return value.toString();
    if (value is DateTime) return value.toUtc().toIso8601String();
    final String text = value.toString();
    if (text.isEmpty) return '""';
    if (_needsQuote(text)) return jsonEncode(text);
    return text;
  }

  static bool _needsQuote(String text) {
    if (text == 'null' || text == 'true' || text == 'false') return true;
    if (num.tryParse(text) != null) return true;
    return RegExp(r'''^[\s"'#\-?:,\[\]{}&*!|>%@`]|[\s:]$|[\r\n]''').hasMatch(text);
  }

  static Object? _parseScalar(String text) {
    if (text == 'null' || text.isEmpty) return null;
    if (text == 'true') return true;
    if (text == 'false') return false;
    if (text.startsWith('"') && text.endsWith('"') && text.length >= 2) {
      try {
        return jsonDecode(text);
      } on FormatException {
        return text;
      }
    }
    final int? asInt = int.tryParse(text);
    if (asInt != null) return asInt;
    final double? asDouble = double.tryParse(text);
    if (asDouble != null) return asDouble;
    return text;
  }

  static String _unescape(String text) => text;
}

/// 解析出的一行任务。
class ParsedTaskLine {
  const ParsedTaskLine({
    required this.depth,
    required this.completed,
    required this.title,
    required this.fields,
  });

  /// 嵌套深度（0 = 根任务）。
  final int depth;

  /// 复选框状态（`completed`）。
  final bool completed;

  final String title;

  /// YAML 块的键值（导出名 → 值）。
  final Map<String, Object?> fields;
}

/// 记录的包内 front-matter 键序（§10.2.3 原文列举的字段）。
///
/// **键序固定**：`MemoryDocument.renderForWrite` 出于同一理由（G5 的
/// 「逐字节相同」）固定了字段顺序。记录也要：P2 的判据是「两次导出
/// `contentSha256` 往返一致」，而 Map 的插入序取决于构造路径——
/// 同一记录从不同路径构造会得到不同字节，hash 就漂了。
abstract final class RecordFrontMatter {
  /// 固定键序（缺的键跳过，不补 null）。
  static const List<String> orderedKeys = <String>[
    'id',
    'typeKey',
    'kind',
    'format',
    'title',
    'folderPath',
    'occurredAt',
    'source',
    'version',
    'createdAt',
    'updatedAt',
    'contentSha256',
    'fields',
    'attachments',
    'sourceUpdatedAt',
  ];

  /// 记录正文的 front-matter 分隔符（与心智 MD 同一形态，便于人读）。
  static const String delimiter = '---';

  /// 渲染一条记录为包内 MD：`---\n<yaml>\n---\n\n<body>`。
  ///
  /// **正文首尾空白不增删**（§10.2.5）：`body` 原样拼在后面，
  /// 不 `trim()`、不补换行。
  static String render(Map<String, Object?> frontMatter, String body) {
    final StringBuffer out = StringBuffer('$delimiter\n');
    for (final String key in orderedKeys) {
      if (!frontMatter.containsKey(key)) continue;
      out.writeln('$key: ${_yamlScalar(frontMatter[key])}');
    }
    // 契约里没在 orderedKeys 里但必须往返的键（扩展字段）按字典序追加，
    // 保证「同一输入两次渲染逐字节相同」。
    final List<String> extra = frontMatter.keys
        .where((String k) => !orderedKeys.contains(k))
        .toList(growable: false)
      ..sort();
    for (final String key in extra) {
      out.writeln('$key: ${_yamlScalar(frontMatter[key])}');
    }
    out.writeln(delimiter);
    out.writeln();
    out.write(body);
    return out.toString();
  }

  /// 按「front-matter 结束边界」切分（§10.2.3：「按 frontmatter 结束边界切
  /// 正文，不增删首尾空白」）。
  static ({Map<String, Object?> frontMatter, String body})? split(String raw) {
    final String text = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
    if (!text.startsWith('$delimiter\n')) return null;
    final int end = text.indexOf('\n$delimiter', delimiter.length);
    if (end < 0) return null;
    final String yamlText = text.substring(delimiter.length + 1, end);
    int bodyStart = end + 1 + delimiter.length;
    // 渲染的字节形态是 `---\n<yaml>\n---\n\n<body>`。所以 `---` 之后有
    // **两个**换行：一个是 `---` 自身的行终止，一个是渲染器固定写入的空行。
    // 只吃掉这两个，正文自己的首部空行必须保留（否则「正文首尾空白不增删」
    // 不成立）。早先只吃了一个，表现是导入侧正文开头多一个换行 →
    // `contentSha256` 与导出的不一致 → 整个包被判 hash 不符。
    if (bodyStart < text.length && text[bodyStart] == '\n') bodyStart += 1;
    if (bodyStart < text.length && text[bodyStart] == '\n') bodyStart += 1;
    final String body = text.substring(bodyStart);
    final Map<String, Object?> frontMatter = <String, Object?>{};
    for (final String line in const LineSplitter().convert(yamlText)) {
      if (line.trim().isEmpty) continue;
      final int colon = line.indexOf(':');
      if (colon <= 0) return null;
      frontMatter[line.substring(0, colon).trim()] = _yamlParse(
        line.substring(colon + 1).trim(),
      );
    }
    return (frontMatter: frontMatter, body: body);
  }

  static String _yamlScalar(Object? value) {
    if (value == null) return 'null';
    if (value is bool) return value ? 'true' : 'false';
    if (value is num) return value.toString();
    if (value is DateTime) return value.toUtc().toIso8601String();
    final String text = value.toString();
    if (text.isEmpty) return '""';
    if (RegExp(r'''^[\s"'#\-?:,\[\]{}&*!|>%@`]|[\s:]$|[\r\n]''').hasMatch(text) ||
        text == 'null' ||
        text == 'true' ||
        text == 'false' ||
        num.tryParse(text) != null) {
      return jsonEncode(text);
    }
    return text;
  }

  static Object? _yamlParse(String text) {
    if (text == 'null' || text.isEmpty) return null;
    if (text == 'true') return true;
    if (text == 'false') return false;
    if (text.startsWith('"') && text.endsWith('"') && text.length >= 2) {
      try {
        return jsonDecode(text);
      } on FormatException {
        return text;
      }
    }
    final int? asInt = int.tryParse(text);
    if (asInt != null) return asInt;
    return text;
  }
}

/// 任务列的导出名真源别名。
///
/// 存在的理由：让导入/导出两侧**不各自 import 一个业务层文件**，
/// 而把「导出名从哪来」这件事收敛到本文件一处。真源仍是
/// `TaskFieldSpec.exportFields`（门禁对账），这里只是转发。
abstract final class TaskExportFields {
  /// 不含 `deletedAt` 的导出键集合之外的一切，由调用方按 §10.1.2 的
  /// `softDeletePolicy` 决定是否导出墓碑（默认 `excluded`）。
  static const List<String> softDeleteExcluded = <String>['deletedAt'];
}
