import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'desktop_window_frame.dart';

import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_top_bar_geometry.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/app_top_bar_action_surface.dart';

const double _wordmarkWidth = 132;

class DesktopWindowTopBar extends StatelessWidget {
  const DesktopWindowTopBar({
    super.key,
    required this.showLeads,
    required this.showLeadsEntry,
    this.showWorks = false,
    this.showWorksEntry = false,
    this.showWorkspaces = false,
    this.showWorkspacesEntry = false,
    this.showExecution = false,
    this.showExecutionEntry = false,
    required this.connected,
    required this.busy,
    this.backLabel = '返回笔记',
    required this.onBack,
    required this.onOpenLeads,
    this.onOpenWorks,
    this.onOpenPartnerLink,
    this.onOpenWorkspaces,
    this.onOpenExecution,
    required this.onStop,
    this.appearance,
  }) : assert(
         (showLeads ? 1 : 0) +
                 (showWorks ? 1 : 0) +
                 (showWorkspaces ? 1 : 0) +
                 (showExecution ? 1 : 0) <=
             1,
       );

  final bool showLeads;
  final bool showLeadsEntry;
  final bool showWorks;
  final bool showWorksEntry;
  final bool showWorkspaces;
  final bool showWorkspacesEntry;
  final bool showExecution;
  final bool showExecutionEntry;
  final bool connected;
  final bool busy;
  final String backLabel;
  final VoidCallback onBack;
  final VoidCallback onOpenLeads;
  final VoidCallback? onOpenWorks;
  final VoidCallback? onOpenPartnerLink;
  final VoidCallback? onOpenWorkspaces;
  final VoidCallback? onOpenExecution;
  final VoidCallback onStop;
  final Widget? appearance;

  @override
  Widget build(BuildContext context) {
    final double width = MediaQuery.sizeOf(context).width;
    final bool wide = width >= 800;
    final bool compact = width < 800;
    final bool compactExit = width < 500;
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    final bool subpage =
        showLeads || showWorks || showWorkspaces || showExecution;
    Widget iconAction({
      required Key key,
      required IconData icon,
      required String tooltip,
      required VoidCallback? onPressed,
    }) => IconButton(
      key: key,
      tooltip: tooltip,
      icon: Icon(icon, size: AppIconSize.lg),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(
        width: AppTopBarGeometry.buttonDiameter,
        height: AppTopBarGeometry.buttonDiameter,
      ),
      style: IconButton.styleFrom(
        minimumSize: const Size.square(AppTopBarGeometry.buttonDiameter),
        maximumSize: const Size.square(AppTopBarGeometry.buttonDiameter),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: EdgeInsets.zero,
      ),
      onPressed: onPressed,
    );
    return AppTopBar(
      title: showLeads
          ? '负责人'
          : showWorks
          ? '交办的事'
          : showWorkspaces
          ? '工作区'
          : showExecution
          ? '执行来源'
          : null,
      titleWidget: subpage
          ? null
          : Row(
              mainAxisSize: MainAxisSize.max,
              children: <Widget>[
                if (wide && context.dependOnInheritedWidgetOfExactType<DesktopWindowFrame>() == null)
                  SvgPicture.asset(
                    dark
                        ? 'assets/brand/LingPartner-Gummy-row-reverse.svg'
                        : 'assets/brand/LingPartner-Gummy-row.svg',
                    width: _wordmarkWidth,
                    semanticsLabel: 'LingPartner',
                  ),
                const Spacer(),
                if (showWorksEntry)
                  if (compact)
                    iconAction(
                      key: const ValueKey<String>('desktop.work.open'),
                      icon: AppIcons.navChecklist,
                      tooltip: '交办的事',
                      onPressed: busy ? null : onOpenWorks,
                    )
                  else
                    AppButton(
                      key: const ValueKey<String>('desktop.work.open'),
                      variant: AppButtonVariant.neutralText,
                      label: '交办的事',
                      onPressed: busy ? null : onOpenWorks,
                    ),
                if (showWorkspacesEntry)
                  if (compact)
                    iconAction(
                      key: const ValueKey<String>('desktop.workspaces.open'),
                      icon: AppIcons.folder,
                      tooltip: '工作区',
                      onPressed: busy ? null : onOpenWorkspaces,
                    )
                  else
                    AppButton(
                      key: const ValueKey<String>('desktop.workspaces.open'),
                      variant: AppButtonVariant.neutralText,
                      label: '工作区',
                      onPressed: busy ? null : onOpenWorkspaces,
                    ),
                if (showLeadsEntry)
                  if (wide)
                    AppButton(
                      key: const ValueKey<String>('desktop.leads.open'),
                      variant: AppButtonVariant.neutralText,
                      label: '负责人',
                      onPressed: busy ? null : onOpenLeads,
                    )
                  else
                    iconAction(
                      key: const ValueKey<String>('desktop.leads.open'),
                      icon: AppIcons.users,
                      tooltip: '负责人',
                      onPressed: busy ? null : onOpenLeads,
                    ),
                if (showExecutionEntry)
                  iconAction(
                    key: const ValueKey<String>('desktop.execution.open'),
                    tooltip: '执行来源',
                    icon: AppIcons.terminal,
                    onPressed: busy ? null : onOpenExecution,
                  ),
                if (onOpenPartnerLink case final onOpenPartnerLink?)
                  if (compact)
                    iconAction(
                      key: const ValueKey<String>('desktop.partnerLink.open'),
                      icon: AppIcons.link,
                      tooltip: '配对手机',
                      onPressed: busy ? null : onOpenPartnerLink,
                    )
                  else
                    AppButton(
                      key: const ValueKey<String>('desktop.partnerLink.open'),
                      variant: AppButtonVariant.neutralText,
                      label: '配对手机',
                      onPressed: busy ? null : onOpenPartnerLink,
                    ),
                ?appearance,
              ],
            ),
      leading: subpage
          ? KeyedSubtree(
              key: ValueKey<String>(
                showLeads
                    ? 'desktop.leads.back'
                    : showWorks
                    ? 'desktop.work.back'
                    : showWorkspaces
                    ? 'desktop.workspaces.back'
                    : 'desktop.execution.back',
              ),
              child: AppTopBarButton.back(
                context,
                tooltip: backLabel,
                liftSurface: true,
                onPressed: onBack,
              ),
            )
          : null,
      rightSlot: connected
          ? compactExit
                ? AppTopBarRightSlot.single
                : AppTopBarRightSlot.dual
          : AppTopBarRightSlot.single,
      trailing: connected
          ? AppTopBarActionSurface(
              enabled: !busy,
              tintOnPress: false,
              child: compactExit
                  ? IconButton(
                      key: const ValueKey<String>('desktop.background.stop'),
                      tooltip: '退出后台',
                      icon: const Icon(AppIcons.logOut, size: AppIconSize.lg),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: AppTopBarGeometry.buttonDiameter,
                        height: AppTopBarGeometry.buttonDiameter,
                      ),
                      style: IconButton.styleFrom(
                        minimumSize: const Size.square(
                          AppTopBarGeometry.buttonDiameter,
                        ),
                        maximumSize: const Size.square(
                          AppTopBarGeometry.buttonDiameter,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: EdgeInsets.zero,
                      ),
                      onPressed: busy ? null : onStop,
                    )
                  : AppButton(
                      variant: AppButtonVariant.neutralText,
                      width: AppButtonWidth.fill,
                      label: '退出后台',
                      onPressed: busy ? null : onStop,
                    ),
            )
          : null,
    );
  }
}
