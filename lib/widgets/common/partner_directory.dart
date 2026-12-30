import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import 'app_top_bar.dart';
import 'partner_surface.dart';

/// Pages provide destinations. The directory owns the hierarchy, hit areas,
/// search, selection and dismissal so that all five pages behave alike.
class DirectoryAction {
  const DirectoryAction(
    this.title,
    this.icon,
    this.onTap, {
    this.group = '',
    this.selected = false,
    this.leading,
    this.trailing,
    this.onLongPress,
    this.closeOnSelect = true,
    this.key,
  });
  final String title, group;
  final IconData icon;
  final VoidCallback onTap;
  final bool selected;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onLongPress;
  final bool closeOnSelect;
  final Key? key;
}

/// 目录行与组标题的辅助动作，不复用悬浮顶栏按钮。
class DirectoryTool extends StatelessWidget {
  const DirectoryTool({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: AppSpacing.section,
    child: IconButton(
      icon: Icon(icon, size: AppIconSize.md),
      padding: EdgeInsets.zero,
      tooltip: tooltip,
      onPressed: onPressed,
      color: context.tokenColors.textSecondary,
    ),
  );
}

class PartnerDirectory extends StatefulWidget {
  const PartnerDirectory({
    super.key,
    required this.title,
    required this.items,
    this.onClose,
    this.footer,
    this.content,
    this.searchableContent,
    this.more,
    this.groupActions = const <String, Widget>{},
  });
  final String title;
  final List<DirectoryAction> items;
  final VoidCallback? onClose;
  final Widget? footer;
  final Widget? content, more;
  final Widget Function(String query)? searchableContent;

  /// 分组标题右侧的唯一动作，例如「我的清单」旁的新建。
  final Map<String, Widget> groupActions;

  @override
  State<PartnerDirectory> createState() => _PartnerDirectoryState();
}

class _PartnerDirectoryState extends State<PartnerDirectory> {
  String? _search;
  void _toggle() {
    setState(() => _search = _search == null ? '' : null);
  }

  Widget _row(DirectoryAction action) {
    final row = PartnerActionRow(
      key: action.key,
      title: action.title,
      leading: action.leading,
      icon: action.icon,
      selected: action.selected,
      directoryEntry: true,
      trailing: action.trailing ?? const SizedBox.shrink(),
      onTap: () {
        if (action.closeOnSelect) widget.onClose?.call();
        action.onTap();
      },
    );
    final longPress = action.onLongPress;
    if (longPress == null) return row;
    return GestureDetector(onLongPress: longPress, child: row);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final type = Theme.of(context).textTheme;
    final query = _search?.trim().toLowerCase() ?? '';
    final rows = <Widget>[];
    var group = '';
    for (final entry in widget.items) {
      if (query.isNotEmpty &&
          !('${entry.group} ${entry.title}').toLowerCase().contains(query)) {
        continue;
      }
      if (entry.group != group && entry.group.isNotEmpty) {
        group = entry.group;
        rows.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.sm,
              AppSpacing.lg,
              AppSpacing.sm,
              AppSpacing.xs,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(
                      group,
                      style: type.labelMedium?.copyWith(
                        color: colors.textSecondary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
                ?widget.groupActions[group],
              ],
            ),
          ),
        );
      }
      rows.add(
        entry == widget.items.first && query.isEmpty
            ? Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                child: Material(
                  color: colors.surfaceCard,
                  borderRadius: BorderRadius.circular(context.shape.button),
                  child: _row(entry),
                ),
              )
            : _row(entry),
      );
    }
    return Material(
      color: colors.surfaceRaised,
      child: SafeArea(
        right: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.md,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: _search == null
                        ? Semantics(
                            header: true,
                            child: Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: type.titleLarge?.copyWith(
                                fontSize: PartnerTypography.h2,
                                color: colors.textPrimary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          )
                        : TextField(
                            autofocus: true,
                            onChanged: (s) => setState(() => _search = s),
                            decoration: InputDecoration(
                              hintText: '搜索${widget.title}',
                              border: InputBorder.none,
                            ),
                          ),
                  ),
                  IconButton(
                    constraints: const BoxConstraints.tightFor(
                      width: AppSpacing.section,
                      height: AppSpacing.section,
                    ),
                    tooltip: _search == null ? '搜索目录' : '结束搜索',
                    icon: Icon(
                      _search == null ? AppIcons.search : AppIcons.close,
                      size: AppIconSize.lg,
                    ),
                    onPressed: _toggle,
                  ),
                  if (_search == null) ?widget.more,
                  if (widget.onClose != null && _search == null)
                    IconButton(
                      constraints: const BoxConstraints.tightFor(
                        width: AppSpacing.section,
                        height: AppSpacing.section,
                      ),
                      tooltip: '收起目录',
                      icon: const Icon(AppIcons.close, size: AppIconSize.lg),
                      onPressed: widget.onClose,
                    ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              Expanded(
                child: ListView(
                  key: PageStorageKey(
                    'partner.directory.${widget.title}.${widget.searchableContent == null && query.isEmpty}',
                  ),
                  padding: EdgeInsets.zero,
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  children: [
                    ...rows,
                    if (query.isEmpty && widget.content != null)
                      widget.content!,
                    ?widget.searchableContent?.call(query),
                    if (widget.searchableContent == null &&
                        rows.isEmpty &&
                        query.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.all(AppSpacing.lg),
                        child: Text(
                          '没有匹配的项目',
                          style: type.bodyMedium?.copyWith(
                            color: colors.textSecondary,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (widget.footer != null) widget.footer!,
            ],
          ),
        ),
      ),
    );
  }
}

/// A retained page registers its own builder. The shell only asks the visible
/// page for its actions. Details and selection tools don't install a button.
typedef DirectoryBuilder = Widget Function(VoidCallback close);

class DirectorySlot {
  DirectorySlot(this.open);
  final VoidCallback open;
  BuildContext? _owner;
  DirectoryBuilder? _builder;
  DirectoryBuilder? get builder => _owner?.mounted == true ? _builder : null;
  VoidCallback attach(BuildContext context, DirectoryBuilder build) {
    _owner = context;
    _builder = build;
    return open;
  }
}

class DirectoryScope extends InheritedWidget {
  const DirectoryScope({super.key, required this.slot, required super.child});
  final DirectorySlot slot;
  static DirectorySlot? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DirectoryScope>()?.slot;
  @override
  bool updateShouldNotify(DirectoryScope oldWidget) => oldWidget.slot != slot;
}

class PartnerDirectoryButton extends StatelessWidget {
  const PartnerDirectoryButton({super.key, required this.directory});
  final DirectoryBuilder directory;
  @override
  Widget build(BuildContext context) => AppTopBarButton(
    icon: AppIcons.panelLeft,
    tooltip: '打开目录',
    liftSurface: true,
    onPressed: DirectoryScope.maybeOf(context)?.attach(context, directory),
  );
}
