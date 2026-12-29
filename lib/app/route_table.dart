/// 常驻导航的路由表（契约 `07` §7.15；验收 S18）。
///
/// ## 五个底部导航项（§7.15，2026-11-05 用户裁定）
///
/// | # | 导航项 | wire | 承载 |
/// |---|---|---|---|
/// | 1 | 清单 | `checklist` | 清单页（`12` §12.8.4） |
/// | 2 | 日历 | `calendar` | 五视图（`12` §12.8.5） |
/// | 3 | 伙伴 | `conversation` | 完整对话页（`07` §7.6.1a） |
/// | 4 | 记录 | `records` | 笔记 + 资料库（`12` §12.8.6） |
/// | 5 | 设置 | `settings` | 设置与我的 |
///
/// **禁令**：不新增第六个导航项；不把引擎终端视图/工具面板做成导航项；
/// 不把导航栏做成可隐藏。
///
/// ## 为什么这张表是「唯一真源」
///
/// 契约把检查手段写成「路由表条目数 == 5（`scripts/check_routes.py`）」。
/// 那句话要求存在**一份可被脚本读取的路由表**——否则「条目数」无从数起。
/// 把五件散在各个页面的构造点里，脚本只能靠猜。
///
/// 本文件因此只做一件事：**声明导航项与下钻面**，不写页面实现。
///
/// ## 与旧口径的差别（2026-11-05）
///
/// 旧五值是 `conversation`/`tasks`/`notes`/`library`/`settings`，即
/// 「任务板 / 笔记 / 资料库 / 设置 / 会话」五个并列界面。用户裁定后：
/// 任务板改名 `checklist` 且降为「清单」；笔记与资料库合并成 `records`；
/// 日历从「清单页里的一个视图」升为独立的 `calendar`。
///
/// ## 下钻面与导航项的分界（§7.15 的替代动作）
///
/// > 引擎执行细节走只读「执行详情」入口，它是完整页内的下钻面，
/// > **不是导航项**。
///
/// [PartnerRouteTable.drilldown] 就是那一类。它们**不计入**导航项的 5 条，
/// 因此也不能出现在底部导航栏里。
library;

/// 一个导航项（或下钻面）的声明（**只有声明，不含页面实现**）。
class PartnerRoute {
  const PartnerRoute({
    required this.wire,
    required this.label,
    required this.surface,
    this.isPersistent = true,
  });

  /// 稳定 wire 值（`scripts/check_routes.py` 读它，`AppShell` 也按它建页）。
  final String wire;

  /// 用户可见的名字（**导航栏不渲染它**：导航栏只有图标，见 §7.15）。
  /// 这个名字只用于无障碍语义标签与调试。
  final String label;

  /// 表面归属（`完整页` / `下钻面`）。
  final String surface;

  /// 是否属于导航项。
  final bool isPersistent;

  /// 是否为下钻面（完整页内的只读入口，不是导航项）。
  bool get isDrilldown => !isPersistent;

  Map<String, Object?> toJson() => <String, Object?>{
    'wire': wire,
    'label': label,
    'surface': surface,
    'isPersistent': isPersistent,
  };
}

/// 常驻导航路由表（§7.15 的唯一真源）。
abstract final class PartnerRouteTable {
  /// 导航项（**恰好五条**，顺序即导航栏自左向右的顺序）。
  ///
  /// 加第六条必须同时改契约 §7.15 与 `scripts/check_routes.py` 的
  /// `EXPECTED_COUNT`——那在 diff 里一眼可见，正是这条纪律要的效果。
  static const List<PartnerRoute> persistent = <PartnerRoute>[
    PartnerRoute(
      wire: 'checklist',
      label: '清单',
      surface: '完整页',
    ),
    PartnerRoute(
      wire: 'calendar',
      label: '日历',
      surface: '完整页',
    ),
    PartnerRoute(
      wire: 'conversation',
      label: '伙伴',
      surface: '完整页',
    ),
    PartnerRoute(
      wire: 'records',
      label: '记录',
      surface: '完整页',
    ),
    PartnerRoute(
      wire: 'settings',
      label: '设置',
      surface: '完整页',
    ),
  ];

  /// 下钻面（**不是导航项**，不计入 5 条）。
  ///
  /// 它们只能从某个完整页内部进入，且**只读**（§7.15 + `02` §2.4.2）。
  static const List<PartnerRoute> drilldown = <PartnerRoute>[
    PartnerRoute(
      wire: 'execution_detail',
      label: '执行详情',
      surface: '下钻面',
      isPersistent: false,
    ),
    PartnerRoute(
      wire: 'proposal_detail',
      label: '提案详情',
      surface: '下钻面',
      isPersistent: false,
    ),
    PartnerRoute(
      wire: 'observation_settings',
      label: '观察设置',
      surface: '下钻面',
      isPersistent: false,
    ),
  ];

  /// 全部导航项 wire 值（供脚本与单测对表）。
  static List<String> get persistentWires => <String>[
    for (final PartnerRoute r in persistent) r.wire,
  ];

  /// 全部下钻面 wire 值。
  static List<String> get drilldownWires => <String>[
    for (final PartnerRoute r in drilldown) r.wire,
  ];

  /// 导航项的条数（§7.15 的 5）。
  static int get persistentCount => persistent.length;

  /// 该 wire 是否属于导航项。
  static bool isPersistentWire(String wire) => persistentWires.contains(wire);

  /// 该 wire 是否为下钻面。
  static bool isDrilldownWire(String wire) => drilldownWires.contains(wire);

  /// 按 wire 查（导航项与下钻面一起查）。
  static PartnerRoute? byWire(String wire) {
    for (final PartnerRoute r in persistent) {
      if (r.wire == wire) return r;
    }
    for (final PartnerRoute r in drilldown) {
      if (r.wire == wire) return r;
    }
    return null;
  }
}
