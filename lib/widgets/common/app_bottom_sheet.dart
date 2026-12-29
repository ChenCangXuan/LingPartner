import 'package:flutter/material.dart';

import '../../core/theme/palette/palette_slots.dart';
import 'app_center_dialog.dart';

/// 动作面板沿用居中布局，底栏保持可见。拖动只从标题开始，列表手势交给正文。
abstract final class AppBottomSheet {
  static Color scrimColor(BuildContext context) =>
      AppCenterDialog.scrimColor(context);

  static const double scrimBlurSigma = 1.0;

  static BorderRadius topRadius(BuildContext context) =>
      BorderRadius.all(Radius.circular(PaletteShape.of(context).radius3xl));

  /// 新建和编辑共用自管拖动的下沿面板。手柄、滚动联动与收起高度由正文控制，
  /// 避免系统拖动与任务详情的吸附、键盘和返回手势争抢同一次操作。
  static Future<T?> showEditor<T>(
    BuildContext context, {
    required WidgetBuilder builder,
    RouteSettings? routeSettings,
  }) => showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useRootNavigator: true,
    enableDrag: false,
    routeSettings: routeSettings,
    builder: builder,
  );

  /// 正文可滚动，底部操作随草稿同步更新。两个区域共享当前弹层的上下文，
  /// 便于键盘提交、按钮提交和取消走同一个返回路径。
  static Future<T?> showForm<T>(
    BuildContext context, {
    required String title,
    required ({Widget body, Widget actions}) Function(
      BuildContext context,
      StateSetter update,
    )
    builder,
  }) => AppCenterDialog.showBuilder<T>(
    context,
    builder: (_) => StatefulBuilder(
      builder: (sheet, update) {
        final form = builder(sheet, update);
        return AppCenterDialog(
          title: title,
          enableDrag: true,
          actions: form.actions,
          child: form.body,
        );
      },
    ),
  );

  /// 无标题的日期面板保留自己的分段标题。
  /// [visibilityNotifier] 由日历跨层拖放的调用方管理，这里不接管它的生命周期。
  static Future<T?> show<T>(
    BuildContext context, {
    required String title,
    required Widget child,
    String? subtitle,
    bool enableDrag = true,
    bool isDismissible = true,
    ValueNotifier<double>? visibilityNotifier,
    Widget? actions,
    ScrollController? scrollController,
  }) {
    return AppCenterDialog.showBuilder<T>(
      context,
      barrierDismissible: isDismissible,
      builder: (_) => AppCenterDialog(
        title: title.isEmpty ? null : title,
        subtitle: subtitle,
        showClose: title.isNotEmpty,
        enableDrag: enableDrag && isDismissible && title.isNotEmpty,
        actions: actions,
        scrollController: scrollController,
        child: child,
      ),
    );
  }
}
