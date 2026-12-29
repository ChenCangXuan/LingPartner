import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_workspace_surface.dart';
import 'desktop_detail_frame.dart';

abstract final class DesktopDirectoryStyle {
  static const width = 300.0;
  static const listPadding = EdgeInsets.all(AppSpacing.md);

  static IconData disclosure(bool expanded) =>
      expanded ? AppIcons.chevronDown : AppIcons.chevronRight;
}

/// 只有能选择正文对象或范围的一列才是目录。详情、执行过程和日历议程属于正文。
enum DesktopPaneKind {
  partner(PartnerLayout.withDirectory),
  tasks(680),
  calendar(940),
  settings(820),
  assignments(840),
  notes(800),
  files(800),
  people(900),
  single(double.infinity);

  const DesktopPaneKind(this.minimum);
  final double minimum;
  bool fits(BuildContext context, double available) =>
      MediaQuery.sizeOf(context).height >= 420 && available >= minimum;
  bool get compactPicker =>
      this == partner || this == tasks || this == calendar || this == settings;
}

/// 键盘、标题按钮和页面共用一份布局决定。页面只提供目录和正文。
class DesktopPaneHost extends InheritedWidget {
  const DesktopPaneHost({
    super.key,
    required this.active,
    required this.expanded,
    required this.wide,
    required this.showDirectory,
    this.heading,
    this.notice,
    required super.child,
  });

  final DesktopPaneKind active;
  final bool expanded;
  final bool wide;
  final VoidCallback showDirectory;
  final Widget? heading;
  final Widget? notice;

  static DesktopPaneHost? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DesktopPaneHost>();

  @override
  bool updateShouldNotify(DesktopPaneHost oldWidget) =>
      active != oldWidget.active ||
      expanded != oldWidget.expanded ||
      wide != oldWidget.wide ||
      heading != oldWidget.heading ||
      notice != oldWidget.notice;
}

/// 常驻导航右侧仅有一个工作区。目录与窗口同色，内容边缘由工作区统一绘制。
class DesktopPanes extends StatelessWidget {
  const DesktopPanes({
    super.key,
    this.kind = DesktopPaneKind.single,
    this.directory,
    required this.child,
  });
  final DesktopPaneKind kind;
  final Widget? directory;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final host = DesktopPaneHost.of(context);
    final current = host?.active == kind;
    final heading = current ? host?.heading : null;
    final expanded = !current || (host?.expanded ?? true);
    final theme = Theme.of(context);
    final adaptiveDirectory =
        kind == DesktopPaneKind.assignments ||
        kind == DesktopPaneKind.notes ||
        kind == DesktopPaneKind.files ||
        kind == DesktopPaneKind.people;
    final paper = DesktopWorkspaceSurface.paperOf(context);
    final directoryTheme = theme.copyWith(
      scaffoldBackgroundColor: paper,
      canvasColor: paper,
      colorScheme: theme.colorScheme.copyWith(
        surface: paper,
        surfaceContainerLow: paper,
      ),
      extensions: [
        for (final extension in theme.extensions.values)
          if (extension is! PartnerTokenColors) extension,
        context.tokenColors.copyWith(surfaceBase: paper, surfaceRaised: paper),
      ],
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (current && host?.notice != null) host!.notice!,
        if ((directory == null ||
                (kind == DesktopPaneKind.people && !expanded)) &&
            heading != null)
          heading,
        Expanded(key: const ValueKey('desktop.body'), child: child),
      ],
    );
    final split = LayoutBuilder(
      builder: (context, bounds) => Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (directory != null)
            Visibility(
              visible: expanded,
              maintainState: true,
              child: SizedBox(
                key: const ValueKey('desktop.context.directory'),
                width: adaptiveDirectory
                    ? (bounds.maxWidth * .2)
                          .clamp(
                            DesktopDirectoryStyle.width,
                            DesktopDetailMetrics.maxDirectory,
                          )
                          .toDouble()
                    : DesktopDirectoryStyle.width,
                child: DecoratedBox(
                  key: const ValueKey('desktop.directory.seam'),
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    border: Border(
                      right: BorderSide(
                        color: context.tokenColors.dividerSubtle,
                        width: AppSpacing.hairline,
                      ),
                    ),
                  ),
                  child: Theme(
                    data: directoryTheme,
                    child: Material(
                      color: paper,
                      clipBehavior: Clip.hardEdge,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ?heading,
                          Expanded(
                            key: const ValueKey('desktop.directory.body'),
                            child: directory!,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          Expanded(key: const ValueKey('desktop.content'), child: content),
        ],
      ),
    );
    // 目录和正文共用同一个外轮廓，折叠后仍沿主导航侧保持圆角。
    return host == null
        ? split
        : DesktopWorkspaceSurface(wide: host.wide, child: split);
  }
}

/// 同层目录的标题、操作和列表起点保持一致。
class DesktopDirectoryHeading extends StatelessWidget {
  const DesktopDirectoryHeading({
    super.key,
    required this.title,
    this.summary = false,
    required this.actions,
  });
  final String title;
  final bool summary;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.lg,
      AppSpacing.md,
      AppSpacing.lg,
      AppSpacing.xs,
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: summary
                ? Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: context.tokenColors.textSecondary)
                : Theme.of(context).textTheme.titleLarge,
          ),
        ),
        for (final action in actions) ...[
          const SizedBox(width: AppSpacing.xs),
          action,
        ],
      ],
    ),
  );
}
