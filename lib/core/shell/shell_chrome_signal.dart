import 'package:flutter/foundation.dart';

/// 壳层底部导航栏的显隐信号（进程内唯一真源）。
///
/// ## 为什么需要它
///
/// 多选态下页面底部会挂一条批量操作栏。修前批量栏与底部导航栏**同屏叠着
/// 两条底栏**：一条是「已选 N 项 + 完成/移到/分享/删除」，一条是五个导航项，
/// 用户看到的是两套互相争抢的底部 chrome，批量栏还被导航栏顶得离拇指更远。
///
/// 裁定（2026-12-06）：进入多选时**整体收起底部导航栏**，批量栏落到屏幕
/// 最底并自己补系统安全区；退出多选时导航栏回来。导航栏的形状、尺寸、
/// 配色与动效一律不动，这里只改「显不显示」。
///
/// ## 谁写谁读
///
/// - 写：进入/退出多选的页面。任务清单与日历共用
///   `selectionModeProvider('task_board')`；记录页与资料库用各自的局部
///   `SelectionModeController`。
/// - 读：`AppShell` 决定 `bottomNavigationBar` 是否为 null（多选态收起时由它
///   让出系统导航栏高度）。
///
/// ## 为什么是全局 ValueNotifier 而不是 provider
///
/// 写方有一处不是 `Consumer`（`RecordGridScaffold` 是普通 `State`），读方
/// `AppShell` 也是普通 `StatefulWidget`。用一个进程内单例信号，两边都能直接
/// 读写，不必把两个壳层组件改成 Consumer 而牵动整棵 build。
///
/// ## 生命周期约定
///
/// 页面销毁时写回 `false`（见 `RecordGridScaffold.dispose`），避免任何
/// 异常路径把导航栏永久藏起来。
final ValueNotifier<bool> shellNavHidden = ValueNotifier<bool>(false);

/// 多选选中数量（进程内唯一真源）。
///
/// ## 为什么需要它
///
/// 批量操作栏不再自己显示「已选 N 项」（同屏重复），计数改由页面顶栏标题承担。
/// 但记录页把资料库以 `showOwnTopBar: false` 嵌入，顶栏归记录页所有，
/// 脚手架够不到那根顶栏——计数只能走信号交给顶栏的持有者。
///
/// ## 谁写谁读
///
/// - 写：`RecordGridScaffold._onSelectionChanged`（进入/退出多选、勾选变化）。
/// - 读：交出顶栏控制权的宿主页（如 `RecordsPage`）渲染「已选 N 项」。
///
/// 生命周期同 [shellNavHidden]：页面销毁时归 0。
final ValueNotifier<int> shellSelectionCount = ValueNotifier<int>(0);

/// 「退出多选」请求（tick 递增，进程内唯一真源）。
///
/// ## 为什么需要它
///
/// 多选态下壳层底栏整体收起，顶栏归宿主页所有，选择态却握在脚手架手里——
/// 宿主页要在顶栏放一个「退出多选」按钮，但脚手架没有对外出口。走信号：
/// 宿主页调 [requestShellSelectionExit]，脚手架监听后退出多选。
///
/// ## 谁写谁读
///
/// - 写：宿主页顶栏的「退出多选」按钮。
/// - 读：`RecordGridScaffold`（选择态的实际持有者）。
final ValueNotifier<int> shellSelectionExitRequest = ValueNotifier<int>(0);

/// 发出一次「退出多选」请求。
void requestShellSelectionExit() {
  shellSelectionExitRequest.value = shellSelectionExitRequest.value + 1;
}