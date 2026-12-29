import 'package:flutter/material.dart';
import '../../../../../core/theme/semantic_colors.dart';
import '../../../../../data/database/task_database.dart';

/// 日历与任务卡片的取色。
///
/// 标签体系下线后，颜色源是任务的归属层级：分组色 > 清单色 > 中性默认色。
/// 分组比清单细一级（`task_list_groups` 的 color 列注释即声明「NULL = 用清单/主题色」），
/// 因此分组优先。
class CalendarColorUtils {
  static const List<int> maxDiffOrder = [0, 5, 10, 3, 8, 1, 6, 11, 4, 9, 2, 7];

  /// 解析清单/分组 color 列存的十六进制字符串（`#RRGGBB` 或 `RRGGBB`）。
  /// 空值或非法值返回 null，由调用方回退到下一级色源。
  static Color? parseHexColor(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final value = int.tryParse(raw.replaceFirst('#', ''), radix: 16);
    if (value == null) return null;
    return Color(value | 0xFF000000);
  }

  /// 按任务归属取色：`listGroupId` 优先，其次 `listId`，都没有则中性默认色。
  ///
  /// [colorMap] 的键由 `taskColorMapProvider` 生成，形如 `group:12` / `list:3`。
  static Color taskColorFromList({
    required int? listGroupId,
    required int? listId,
    required Map<String, Color> colorMap,
    required bool isDark,
  }) {
    if (listGroupId != null) {
      final groupColor = colorMap['group:$listGroupId'];
      if (groupColor != null) {
        return isDark ? groupColor.withValues(alpha: 0.85) : groupColor;
      }
    }
    if (listId != null) {
      final listColor = colorMap['list:$listId'];
      if (listColor != null) {
        return isDark ? listColor.withValues(alpha: 0.85) : listColor;
      }
    }
    return defaultTaskColor(isDark);
  }

  static Color defaultTaskColor(bool isDark) {
    return SemanticColors.defaultTagColorFor(
      isDark ? Brightness.dark : Brightness.light,
    );
  }

  /// 任务色（无归属语义的渲染位）：恒为中性默认色。
  static Color taskColor(bool isDark) => defaultTaskColor(isDark);

  /// **日历所有任务渲染位的唯一取色入口。**
  ///
  /// 2026-10-30 实测缺陷：时间块任务卡（日 / 三日 / 周 / 时间线 / 周宫格）
  /// 全部直接调用 [defaultTaskColor]，同屏十几个任务条是**同一种灰**；月视图
  /// 的 `MonthGrid.taskColorMap` 参数声明后零引用。结果是日历失去了「按清单/
  /// 分组认色」这一唯一的视觉分组线索，用户只能靠读文字分辨任务属于哪。
  ///
  /// 归属色是**内容语义**（同一条任务在列表、日历、详情里必须是同一个颜色），
  /// 所以这里统一收敛：所有日历渲染位都从这里取色，不再各自决定。
  ///
  /// [colorMap] 为空（provider 未就绪）时回退中性默认色——不是「没颜色」，
  /// 而是「色源暂时未知」，视觉上仍是一致的中性档。
  static Color taskColorOf({
    required Task? task,
    required Map<String, Color> colorMap,
    required bool isDark,
  }) {
    if (task == null) return defaultTaskColor(isDark);
    return taskColorFromList(
      listGroupId: task.listGroupId,
      listId: task.listId,
      colorMap: colorMap,
      isDark: isDark,
    );
  }
}
