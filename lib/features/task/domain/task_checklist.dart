import 'dart:convert';

/// 任务内清单项（tasks.checklist JSON 列的内存形态）。
///
/// 列格式：JSON 数组 `[{"n":"内容","d":0|1}, ...]`；NULL=无清单。
/// 轻量检查清单随任务行存取（设计文档 v2 §2.2），不建表、不进搜索索引。
class ChecklistItem {
  final String n;
  final bool d;

  const ChecklistItem({required this.n, this.d = false});

  ChecklistItem toggle() => ChecklistItem(n: n, d: !d);

  Map<String, dynamic> toJson() => {'n': n, 'd': d ? 1 : 0};
}

class TaskChecklist {
  const TaskChecklist._();

  /// 解析容错：NULL/空串/非法 JSON/结构不符均返回空清单。
  static List<ChecklistItem> parse(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final v = jsonDecode(raw);
      if (v is! List) return const [];
      final out = <ChecklistItem>[];
      for (final e in v) {
        if (e is Map && e['n'] is String) {
          final d = e['d'];
          out.add(ChecklistItem(n: e['n'] as String, d: d == 1 || d == true));
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 编码：空清单返回 NULL（清除列值）。
  static String? encode(List<ChecklistItem> items) {
    if (items.isEmpty) return null;
    return jsonEncode([for (final i in items) i.toJson()]);
  }
}
