part of 'app_overflow_menu.dart';

/// 文本操作留在选区浮层内。由原控件决定哪些动作可用、何时清除选区。
class AppTextSelectionMenu extends StatelessWidget {
  const AppTextSelectionMenu({
    super.key,
    required this.anchors,
    required this.buttonItems,
  });

  final TextSelectionToolbarAnchors anchors;
  final List<ContextMenuButtonItem> buttonItems;

  static Widget editable(BuildContext context, EditableTextState state) {
    if (SystemContextMenu.isSupportedByField(state)) {
      return SystemContextMenu.editableText(editableTextState: state);
    }
    return AppTextSelectionMenu(
      anchors: state.contextMenuAnchors,
      buttonItems: state.contextMenuButtonItems,
    );
  }

  static Widget region(BuildContext context, SelectableRegionState state) =>
      AppTextSelectionMenu(
        anchors: state.contextMenuAnchors,
        buttonItems: state.contextMenuButtonItems,
      );

  @override
  Widget build(BuildContext context) {
    if (buttonItems.isEmpty) return const SizedBox.shrink();
    final platform = Theme.of(context).platform;
    if (platform == TargetPlatform.android) {
      // 继续由系统处理拖动手柄、上下翻转和横向放不下时的「更多」。
      return TextSelectionToolbar(
        anchorAbove: anchors.primaryAnchor,
        anchorBelow: anchors.secondaryAnchor ?? anchors.primaryAnchor,
        toolbarBuilder: _surface,
        children: AdaptiveTextSelectionToolbar.getAdaptiveButtons(
          context,
          buttonItems,
        ).toList(),
      );
    }
    if (platform != TargetPlatform.windows &&
        platform != TargetPlatform.linux) {
      return AdaptiveTextSelectionToolbar.buttonItems(
        anchors: anchors,
        buttonItems: buttonItems,
      );
    }

    final safe = MediaQuery.paddingOf(context);
    final margin = EdgeInsets.fromLTRB(
      safe.left + AppSpacing.sm,
      safe.top + AppSpacing.sm,
      safe.right + AppSpacing.sm,
      safe.bottom + MediaQuery.viewInsetsOf(context).bottom + AppSpacing.sm,
    );
    final offset = anchors.primaryAnchor - margin.topLeft;
    return Padding(
      padding: margin,
      child: CustomSingleChildLayout(
        delegate: DesktopTextSelectionToolbarLayoutDelegate(
          anchor: Offset(
            offset.dx < 0 ? 0 : offset.dx,
            offset.dy < 0 ? 0 : offset.dy,
          ),
        ),
        child: SizedBox(
          width: _MenuStyle.constraints.minWidth,
          child: _surface(
            context,
            SingleChildScrollView(
              primary: false,
              padding: _MenuStyle.padding,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final item in buttonItems) _button(context, item),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  static Widget _surface(BuildContext context, Widget child) {
    final style = _MenuStyle(context);
    return Material(
      color: style.paper,
      shape: style.shape,
      surfaceTintColor: style.tint,
      elevation: _MenuStyle.elevation,
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }

  Widget _button(BuildContext context, ContextMenuButtonItem item) {
    final colors = context.tokenColors;
    return Semantics(
      button: true,
      enabled: item.onPressed != null,
      child: InkWell(
        onTap: item.onPressed,
        hoverColor: colors.iconHoverBg,
        focusColor: colors.primaryTint2,
        highlightColor: colors.iconPressedBg,
        child: Container(
          constraints: const BoxConstraints(
            minHeight: PartnerTheme.buttonHeightMD,
          ),
          alignment: AlignmentDirectional.centerStart,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.sm,
          ),
          child: Text(
            AdaptiveTextSelectionToolbar.getButtonLabel(context, item),
            style: context.textTheme.bodyMedium?.copyWith(
              color: item.onPressed == null
                  ? colors.textTertiary
                  : colors.textPrimary,
            ),
          ),
        ),
      ),
    );
  }
}
