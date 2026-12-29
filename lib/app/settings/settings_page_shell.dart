/// 二级设置页共用左侧返回、居中页名和本页操作。
library;

import 'package:flutter/material.dart';

import '../../core/theme/app_spacing.dart';
import '../../core/theme/settings_home_tokens.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_top_bar.dart';
import '../../widgets/common/primary_page_scaffold.dart';

/// 二级设置页的「返回」通道。
///
/// 设置二级页不是路由：hub 与二级页是同一个路由里的两种状态（见 [SettingsHost]）。
/// 所以页面内的返回动作不能靠 `Navigator.pop`——那个栈里只有一条根路由，
/// `maybePop` 会静默返回 false（修前就是这样，点了没反应）。
///
/// 由 [SettingsHost] 在二级页上方插入本 scope，页面只管喊「返回」，
/// 由谁把状态切回 hub 是宿主的事。
class SettingsPageBackScope extends InheritedWidget {
  const SettingsPageBackScope({
    super.key,
    required this.onBack,
    required this.storageId,
    required super.child,
  });

  /// 宿主提供的返回动作。
  final VoidCallback onBack;

  /// 本页的稳定标识（页面 wire）。用于给页内滚动容器生成唯一的
  /// [PageStorageKey]——同一个路由的 PageStorage 桶里，多页共用一个 key
  /// 会互相覆盖滚动偏移。
  final String storageId;

  static SettingsPageBackScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SettingsPageBackScope>();

  @override
  bool updateShouldNotify(SettingsPageBackScope oldWidget) =>
      onBack != oldWidget.onBack || storageId != oldWidget.storageId;
}

/// 二级设置页外壳。
class SettingsPageShell extends StatelessWidget {
  const SettingsPageShell({
    super.key,
    required this.title,
    required this.child,
    this.extraMenuItems = const <AppOverflowMenuItem>[],
  });

  final String title;
  final Widget child;

  /// 当前页面的更多操作。
  final List<AppOverflowMenuItem> extraMenuItems;

  @override
  Widget build(BuildContext context) {
    final SettingsPageBackScope? back = SettingsPageBackScope.maybeOf(context);
    return Column(
      children: <Widget>[
        AppTopBar(
          title: title,
          centerTitleWhenPossible: true,
          liftMenuSurface: true,
          leading: AppTopBarButton.back(
            context,
            onPressed: back?.onBack ?? () => Navigator.of(context).maybePop(),
            liftSurface: true,
          ),
          menuItems: extraMenuItems,
        ),
        Expanded(child: child),
      ],
    );
  }
}

/// 二级页使用与首页相同的最大行宽，保留整页可滚动区域及各自的阅读位置。
class SettingsPageBody extends StatelessWidget {
  const SettingsPageBody({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    // 滚动位置跟着页面走：进二级页再返回 hub、或从别的导航项切回来，
    // 该页应停在离开时的位置。PageStorage 只认 [PageStorageKey] 祖先，
    // 普通 `ValueKey` 不参与，所以这里必须显式给。
    final String storageId =
        SettingsPageBackScope.maybeOf(context)?.storageId ?? 'detached';
    return PageListEdge(
      child: LayoutBuilder(
        builder: (context, bounds) {
          final inset =
              (bounds.maxWidth - SettingsHomeTokens.maxCompactWidth) / 2;
          final margin = inset > AppSpacing.pageMargin
              ? inset
              : AppSpacing.pageMargin;
          return ListView(
            key: PageStorageKey<String>('settingsBody_$storageId'),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: EdgeInsets.fromLTRB(
              margin,
              AppSpacing.md,
              margin,
              AppSpacing.xl,
            ),
            children: children,
          );
        },
      ),
    );
  }
}
