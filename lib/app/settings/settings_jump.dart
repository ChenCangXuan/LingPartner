/// 跨页跳到「设置」某页的请求通道。
///
/// ## 为什么需要它
///
/// 「她的记忆档案」页要给出契约 `08` §8.8.2 要求的「直达『我的伙伴』设置组
/// 快捷入口」，但指纹页挂在对话 tab 的内层导航里，设置是底栏另一个 tab。
/// 二级页不是路由（见 [SettingsHost] 文件头），所以这条跳转只能由壳层承接：
/// 页面侧投一个请求，`HomeShell` 收到后切到设置 tab 并以 `initialPage` 直达。
///
/// 它是**单槽**通道：同一时刻只保留最后一次请求，没有队列语义。壳层未注册
/// 处理器时请求被丢弃（例如裸 pump 的测试），页面不因此报错。
library;

import 'settings_index.dart';

/// 设置页跳转总线。
abstract final class SettingsJump {
  /// 当前受理方。生产由 `HomeShell` 在 `initState` 注册、`dispose` 注销。
  static void Function(SettingsPageId page)? handler;

  /// 请求切到设置 tab 并直达 [page]。无人受理时静默丢弃。
  static void to(SettingsPageId page) => handler?.call(page);
}
