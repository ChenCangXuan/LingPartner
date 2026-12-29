/// 任务包的前言和提醒格式。任务正文仍由 TaskMarkdownFormat 处理。
library;

import 'dart:convert';

import 'package:yaml/yaml.dart';

import '../services/export/field_definitions.dart' show SafeName;

typedef TaskListHeader = ({int id, String name, int sortOrder, String? color});
typedef TaskGroupHeader = ({int id, String name, int sortOrder, int listId});

/// 任务前言保留清单颜色、排序和分组归属。旧包允许省略颜色和排序。
class TaskTreeIndex {
  const TaskTreeIndex({required this.lists, required this.groups});

  final List<ParsedTaskPreambleEntry> lists;
  final List<ParsedTaskPreambleEntry> groups;

  /// 前言里出现过的清单 id（任务归属位的引用完整性判据）。
  Set<int> get listIds => <int>{
    for (final ParsedTaskPreambleEntry e in lists) e.id,
  };

  /// 前言里出现过的分组 id。
  Set<int> get groupIds => <int>{
    for (final ParsedTaskPreambleEntry e in groups) e.id,
  };

  static String renderPreamble({
    required Iterable<TaskListHeader> lists,
    required Iterable<TaskGroupHeader> groups,
  }) {
    final StringBuffer out = StringBuffer()
      ..writeln('# 任务')
      ..writeln()
      ..writeln('清单：');
    for (final TaskListHeader list
        in (lists.toList()..sort(
          (TaskListHeader a, TaskListHeader b) =>
              a.sortOrder.compareTo(b.sortOrder),
        ))) {
      out.writeln(
        '- ${SafeName.sanitizeTitle(list.name)} '
        '(id=${list.id}, sortOrder=${list.sortOrder}'
        '${list.color == null ? '' : ', color=${jsonEncode(list.color)}'})',
      );
    }
    out.writeln();
    out.writeln('分组：');
    for (final TaskGroupHeader group
        in (groups.toList()..sort(
          (TaskGroupHeader a, TaskGroupHeader b) =>
              a.sortOrder.compareTo(b.sortOrder),
        ))) {
      out.writeln(
        '- ${SafeName.sanitizeTitle(group.name)} (id=${group.id}, '
        'list=${group.listId})',
      );
    }
    out.writeln();
    return out.toString();
  }

  /// 从 `tasks.md` 全文抽出清单与分组。
  ///
  /// 宽容度：前言缺失 → 两个空列表（老包 / 无清单的包）。**不抛异常**：
  /// 前言是可选段。
  static TaskTreeIndex parse(String text) {
    final List<ParsedTaskPreambleEntry> lists = <ParsedTaskPreambleEntry>[];
    final List<ParsedTaskPreambleEntry> groups = <ParsedTaskPreambleEntry>[];
    List<ParsedTaskPreambleEntry>? current;
    for (final String raw in const LineSplitter().convert(text)) {
      final String line = raw.trim();
      // 第一个复选框行之后就是任务区，前言结束。
      if (line.startsWith('- [')) break;
      if (line == '清单：' || line == '清单:') {
        current = lists;
        continue;
      }
      if (line == '分组：' || line == '分组:') {
        current = groups;
        continue;
      }
      if (current == null || !line.startsWith('- ')) continue;
      final ParsedTaskPreambleEntry? entry = _parseEntry(line.substring(2));
      if (entry != null) current.add(entry);
    }
    return TaskTreeIndex(lists: lists, groups: groups);
  }

  /// `名字 (id=1)` / `名字 (id=1, list=2)` → 条目。
  ///
  /// 名字落地时是**清洗后**的（`SafeName.sanitizeTitle` 有损），读回来只能
  /// 拿到清洗后的名字——如实还原它，不假装能恢复原文。
  static ParsedTaskPreambleEntry? _parseEntry(String body) {
    final int open = body.lastIndexOf('(');
    final int close = body.lastIndexOf(')');
    if (open < 0 || close < open) return null;
    final String name = body.substring(0, open).trim();
    final Map<String, String> attrs = <String, String>{};
    for (final String piece in body.substring(open + 1, close).split(',')) {
      final int eq = piece.indexOf('=');
      if (eq <= 0) continue;
      attrs[piece.substring(0, eq).trim()] = piece.substring(eq + 1).trim();
    }
    final int? id = int.tryParse(attrs['id'] ?? '');
    if (id == null || name.isEmpty) return null;
    return ParsedTaskPreambleEntry(
      id: id,
      name: name,
      listId: int.tryParse(attrs['list'] ?? ''),
      // `sortOrder` 与 `color` 是 W3-3/W3-4 新增的前言属性。
      // **旧包没有这两个键**（导出侧此前只写 `id`）——缺失时保持 null，
      // 由建清单的调用方决定默认值，不在这里替历史包编一个。
      sortOrder: int.tryParse(attrs['sortOrder'] ?? ''),
      color: _decodeColor(attrs['color']),
    );
  }

  /// `color` 在包里是 JSON 编码的字符串（可能带引号，如 `"#AABBCC"`）。
  ///
  /// 导出侧用 `jsonEncode(list.color)`，所以读回来要解一次引号；
  /// 历史包直接写裸值也能吃（tryDecode 失败就用原文）。
  static String? _decodeColor(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is String && decoded.trim().isNotEmpty) return decoded;
    } catch (_) {
      // 不是合法 JSON → 当裸字符串用，不让一个颜色字段把整包导入打崩。
      return raw;
    }
    return raw;
  }
}

/// 前言里的一条清单/分组。
class ParsedTaskPreambleEntry {
  const ParsedTaskPreambleEntry({
    required this.id,
    required this.name,
    required this.listId,
    this.sortOrder,
    this.color,
  });

  /// 源设备上的清单排序（旧包为 null）。
  final int? sortOrder;

  /// 源设备上的清单颜色（旧包为 null）。
  final String? color;

  /// 源设备上的 id（只作批内引用键，不落成本机主键）。
  final int id;
  final String name;

  /// 分组挂的清单（清单条目为 null）。
  final int? listId;
}

/// 解析出的一条提醒覆盖（`任务/reminders.yaml`）。
class ParsedReminderOverride {
  const ParsedReminderOverride({
    required this.taskId,
    required this.mode,
    required this.leadMinutes,
    required this.fixedTime,
    required this.updatedAt,
  });

  final int taskId;
  final String mode;
  final int? leadMinutes;
  final String? fixedTime;
  final String? updatedAt;
}

typedef TaskReminderEntry = ({
  int taskId,
  String mode,
  int? leadMinutes,
  String? fixedTime,
  DateTime updatedAt,
});

/// 只携带任务覆盖值，设备默认设置和投递状态不随包恢复。
abstract final class TaskReminderFormat {
  static String render(Iterable<TaskReminderEntry> rows) {
    final StringBuffer out = StringBuffer()
      ..writeln('# 提醒覆盖（§10.2.3：投递状态不恢复）')
      ..writeln('defaults:')
      ..writeln('  mode: default')
      ..writeln('overrides:');
    for (final TaskReminderEntry row
        in (rows.toList()..sort(
          (TaskReminderEntry a, TaskReminderEntry b) =>
              a.taskId.compareTo(b.taskId),
        ))) {
      out
        ..writeln('  - taskId: ${row.taskId}')
        ..writeln('    mode: ${row.mode}');
      if (row.leadMinutes != null) {
        out.writeln('    leadMinutes: ${row.leadMinutes}');
      }
      if (row.fixedTime != null) out.writeln('    fixedTime: ${row.fixedTime}');
      out.writeln('    updatedAt: ${row.updatedAt.toUtc().toIso8601String()}');
    }
    return out.toString();
  }

  /// 保留所有逐项错误，调用方据此拒绝整包。
  static ({List<ParsedReminderOverride> rows, List<String> errors}) parse(
    String text,
  ) {
    final List<ParsedReminderOverride> out = <ParsedReminderOverride>[];
    final List<String> errors = <String>[];
    final Object? decoded;
    try {
      decoded = loadYaml(text);
    } on YamlException catch (error) {
      errors.add('reminders_invalid:${error.message}');
      return (rows: out, errors: errors);
    }
    if (decoded is! Map) {
      errors.add('reminders_invalid:root_not_map');
      return (rows: out, errors: errors);
    }
    final Object? overrides = decoded['overrides'];
    if (overrides == null) return (rows: out, errors: errors); // 空包/无覆盖：合法。
    if (overrides is! List) {
      errors.add('reminders_invalid:overrides_not_list');
      return (rows: out, errors: errors);
    }
    for (final Object? item in overrides) {
      if (item is! Map) {
        errors.add('reminders_invalid:override_not_map');
        continue;
      }
      final int? taskId = _intOfYaml(item['taskId']);
      final String? mode = item['mode'] == null ? null : '${item['mode']}';
      if (taskId == null) {
        errors.add('reminders_invalid:task_id_missing');
        continue;
      }
      if (mode == null) {
        errors.add('reminders_invalid:mode_missing:$taskId');
        continue;
      }
      out.add(
        ParsedReminderOverride(
          taskId: taskId,
          mode: mode,
          leadMinutes: _intOfYaml(item['leadMinutes']),
          fixedTime: item['fixedTime'] == null ? null : '${item['fixedTime']}',
          updatedAt: item['updatedAt'] == null ? null : '${item['updatedAt']}',
        ),
      );
    }
    return (rows: out, errors: errors);
  }

  static int? _intOfYaml(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse('${value ?? ''}');
  }
}
