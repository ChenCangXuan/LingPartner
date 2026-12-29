import 'dart:ui' show Offset;

/// 任务页自动化端口（2026-11-10 从 `checklist_page.dart` 抽出）。
///
/// ## 为什么单独一个文件
///
/// 用户 2026-11-10 的目标要求「删除现有自研 `checklist_page`」。
/// 那文件曾同时承载本端口定义，而新页面 `TaskBoardPage` 与 `lib/devtest/**`
/// 都依赖它——直接删页面会连带删掉端口，编译断。
///
/// 抽出后：**端口是接口契约**（不依赖任何页面实现），留在 `lib/app/`；
/// 自研 `ChecklistPage` 可安全删除。
///
/// ## 依赖方向（硬约束）
///
/// `lib/devtest/**`（否则 marionette_flutter 被拖进 release 依赖图）。所以
/// 这里只声明一个抽象端口 + 一个可空全局句柄，由页面在 debug 期自己发布；
/// devtest 侧读这个句柄。方向仍是 devtest 读 app。
///
/// ## 为什么必须是「端口」而不是让 devtest 自己去元素树里找 State
///
/// 清单页的拖拽、抽屉、分组三段状态全是 `_ChecklistPageState` 的私有字段，
/// 从外部只能靠 `GlobalKey`/元素树反射去摸，那既不稳（热重载换代就断）也
/// 绕不过类型检查。端口把「能做什么」显式列出来，devtest 只能调这几件。
///
/// ## 调试门
///
/// 全局句柄只在 assert 体内发布（见 `_ChecklistPageState.initState`）：
/// release 下 assert 被摘除，句柄恒为 `null`，本端口在产品里不可达。
abstract class ChecklistAutomationPort {
  /// 页面结构化状态快照（不含 `ok` / `route`，由调用方补）。
  ///
  /// **字段口径**：`activeGroupKey` 用 `null` 表示「全部」，与页面内部
  /// 状态同一口径（不是空串——空串会与「未分组」混淆）。
  Map<String, dynamic> automationSnapshot();

  /// 开/关清单抽屉，返回**动作完成后**的真实开合态。
  ///
  /// 返回 `bool` 而不是回显入参：动画可能被打断（`TickerCanceled`），
  /// 回显入参会在「点了但没开」时谎报成功。
  Future<bool> automationSetDrawer({required bool open});

  /// 切到指定分组段。`'all'` = 全部；`'none'` = 未分组；数字 = 分组 id。
  Map<String, dynamic> automationSwitchGroup(String groupId);

  /// 注入一次完整拖拽（按下 → 分步移动 → 松手），返回落库判据。
  ///
  /// `committed` 与「手势跑完了」是两件事：前者要求数据真的变了。
  ///
  /// ## 与 `dshpartner.dragFrom` 的分工（2026-11-10 定）
  ///
  /// 本方法**绕过手势竞技场**（直接调页面私有回调），它验的是「长按之后
  /// 的拖拽落库结果」，不是手势本身。**手势验证用 `dragFrom`**——那个走
  /// 真实指针事件、真的等 600ms 长按。
  ///
  /// 保留本方法的理由：它能在**同一处**给出 `committed` 判据（拖拽前后各
  /// 读一次库比对四个字段），那是 `dragFrom` 给不了的业务断言。两者不重复。
  Future<Map<String, dynamic>> automationDragTask({
    required int taskId,
    required Offset from,
    required Offset to,
  });
}

/// **可选能力**：拖拽中间态取证（只有实现了它的页面才支持）。
///
/// ## 为什么单独一个接口而不是塞进 [ChecklistAutomationPort]
///
/// `ChecklistPage` 已退役（生产入口是 `TaskBoardPage`），不该为它实现新方法。
/// 用独立接口 + `is` 判断，旧页面无需改动，新页面按需实现。
///
/// 用途：`dragFrom` 一次性投完手势，中间态（幽灵卡 / 插入位指示线）只存在
/// 几十毫秒，`screencap` 抓不到。要证「拖进去的位置有显示」，必须能把
/// 拖拽**停在 dragging 相位**上截图。
abstract interface class ChecklistDragHoldPort {
  /// 拖到目标位置但**不松手**。
  Future<Map<String, dynamic>> automationDragHold({
    required int taskId,
    required Offset from,
    required Offset to,
  });

  /// 松手并落库，返回 `committed` 判据。
  Future<Map<String, dynamic>> automationDragRelease();
}

/// 当前挂载的清单页自动化端口（仅 debug 期由页面发布，release 恒 `null`）。
ChecklistAutomationPort? checklistAutomation;
