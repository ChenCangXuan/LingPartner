part of 'partner_chat_shell_frame.dart';

typedef _QuickGuideBand = ({double top, double bottom});

extension _QuickEmptyGuideLayer on _PartnerChatShellFrameState {
  bool get _hasQuickEmptyTurn => _desktop != null
      ? _desktop!.messages.isEmpty && !_desktop!.pending && _desktop!.writable
      : _controller.messages.value.isEmpty &&
            _controller.streamingPrefix.value == null &&
            !_controller.sending.value;

  Widget _buildQuickEmptyGuide() => Positioned.fill(
    child: IgnorePointer(
      child: AnimatedBuilder(
        animation: Listenable.merge([
          _seatBottom,
          _controller.messages,
          _controller.streamingPrefix,
          _controller.sending,
          _controller.scroll,
        ]),
        builder: (context, _) => _hasQuickEmptyTurn
            ? _QuickEmptyGuide(
                readBand: _readQuickGuideBand,
                child: Text(
                  '和${PartnerCopy.name}说点什么',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    color: context.tokenColors.textTertiary,
                  ),
                ),
              )
            : const SizedBox.shrink(),
      ),
    ),
  );

  RenderBox? _attachedQuickGuideBox(GlobalKey key, {RenderBox? inStack}) {
    // A GlobalKey can still report the element being removed in this frame.
    // Inspect the render handle without findRenderObject's active-element
    // precondition, then reject any box not attached to our live stack.
    final context = key.currentContext;
    final box = context is Element ? context.renderObject : null;
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        box.size.isEmpty) {
      return null;
    }
    if (inStack == null) return box;
    for (var parent = box.parent; parent != null; parent = parent.parent) {
      if (identical(parent, inStack)) return box;
    }
    return null;
  }

  _QuickGuideBand? _readQuickGuideBand() {
    final stack = _attachedQuickGuideBox(_chatStackKey);
    if (stack == null) return null;
    final seat = _attachedQuickGuideBox(_seatKey, inStack: stack);
    final input = _attachedQuickGuideBox(_inputDockKey, inStack: stack);
    if (seat == null || input == null) return null;

    final height = stack.size.height;
    final top = seat
        .localToGlobal(Offset(0, seat.size.height), ancestor: stack)
        .dy;
    double dockHeight(RenderBox surface) {
      final top = surface.localToGlobal(Offset.zero, ancestor: stack).dy;
      return (height - top).clamp(0.0, height);
    }

    var dock = dockHeight(input);
    for (final key in [
      _referenceDockKey,
      _pendingDockKey,
      _bubbleContextBannerKey,
    ]) {
      final surface = _attachedQuickGuideBox(key, inStack: stack);
      if (surface == null) continue;
      final measured = dockHeight(surface);
      if (measured > dock) dock = measured;
    }
    return (top: top.clamp(0.0, height), bottom: height - dock);
  }
}

class _QuickEmptyGuide extends SingleChildRenderObjectWidget {
  const _QuickEmptyGuide({required this.readBand, required super.child});

  final _QuickGuideBand? Function() readBand;

  @override
  _QuickEmptyGuideRender createRenderObject(BuildContext context) =>
      _QuickEmptyGuideRender(readBand);

  @override
  void updateRenderObject(
    BuildContext context,
    _QuickEmptyGuideRender renderObject,
  ) {
    renderObject.readBand = readBand;
    renderObject.markNeedsPaint();
  }
}

/// The real paragraph is laid out like Center; it never contributes height
/// to the stack. By paint time both its sibling edges are from this frame.
class _QuickEmptyGuideRender extends RenderProxyBox {
  _QuickEmptyGuideRender(this.readBand);

  _QuickGuideBand? Function() readBand;
  Offset? _visibleOffset;

  @override
  void performLayout() {
    child?.layout(constraints.loosen(), parentUsesSize: true);
    size = constraints.biggest;
  }

  Offset? _place() {
    final text = child;
    final band = readBand();
    if (text is! RenderParagraph ||
        band == null ||
        text.didExceedMaxLines ||
        band.bottom - band.top < text.size.height) {
      return null;
    }
    final ordinary = Alignment.center.alongOffset((size - text.size) as Offset);
    if (ordinary.dy >= band.top &&
        ordinary.dy + text.size.height <= band.bottom) {
      return ordinary;
    }
    return Offset(ordinary.dx, (band.top + band.bottom - text.size.height) / 2);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final next = _place();
    if (next != _visibleOffset) {
      _visibleOffset = next;
      markNeedsSemanticsUpdate();
    }
    if (next != null && child != null) {
      context.paintChild(child!, offset + next);
    }
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final offset = _visibleOffset ?? Offset.zero;
    transform.translateByDouble(offset.dx, offset.dy, 0, 1);
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (_visibleOffset != null) super.visitChildrenForSemantics(visitor);
  }
}
