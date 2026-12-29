import 'package:flutter/material.dart';

import '../../app/back_dispatcher.dart';
import '../../core/logging/app_logger.dart';
import 'selection_mode_controller.dart';

/// 多选态下把系统返回改成「退出多选」，而不是退出页面。
///
/// ## 修前为什么是错的（2026-11-12）
///
/// 修前本组件叫 `SelectionModePopScope`，实现是一个
/// `PopScope(canPop: !isSelectionMode)`。两个问题叠在一起：
///
/// 1. **`canPop: false` 是全局开关**：它挂在 `ModalRoute` 的 popEntries 上，
///    只要有一个没撤掉，整条路由就 pop 不了（`Route.popDisposition` 遍历
///    全部 popEntry，任一为 false 即 `doNotPop`）。
/// 2. **回调是广播的**：`ModalRoute.onPopInvokedWithResult` 会通知**每一个**
///    注册者（`routes.dart`）。本组件与 `AppShell` 的根 `PopScope` 在同一条
///    路由上，于是用户按一次返回，这里退出多选，根 `PopScope` 也照样跑完
///    自己的整套流程——页面级申报没人认领，最后落到「再按一次返回」的提示。
///    用户看到的是「我只想退出多选，怎么弹了张要退到后台的卡」。
///
/// ## 现在怎么工作
///
/// 不再碰路由。本组件把自己注册成一个 [BackHandler]：
///
/// - 多选态时 `handleBack()` 返回 true（退出多选），这次返回到此为止；
/// - 非多选态时返回 false，调度继续问下一个（抽屉 → 路由栈 → 提示）。
///
/// 优先级天然正确：`AppShell` 的 `_handleSystemBack` 先问注册表、后问路由栈。
///
/// `isBackReachable` 由 [BackHandlerMixin] 维护：资料库列表不在当前 tab、
/// 或被详情页盖住时，它的多选态不会被这一次返回清掉。
class SelectionModeBackScope extends StatefulWidget {
  const SelectionModeBackScope({
    super.key,
    required this.controller,
    required this.child,
  });

  /// 选择模式控制器（由页面持有）。
  final SelectionModeController controller;

  final Widget child;

  @override
  State<SelectionModeBackScope> createState() => _SelectionModeBackScopeState();
}

class _SelectionModeBackScopeState extends State<SelectionModeBackScope>
    with BackHandlerMixin {
  @override
  bool handleBack() {
    if (!widget.controller.state.isSelectionMode) return false;
    AppLogger.instance.i('返回键拦截：退出选择模式', tag: LogTag.nav);
    widget.controller.exitSelectionMode();
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
