part of 'remote_workbench_body.dart';

/// 一处动作，一条解释，先读标题再操作。旋转或键盘压缩时保留滚动空间。
class _RemoteOpeningPage extends StatelessWidget {
  const _RemoteOpeningPage({
    required this.icon,
    required this.title,
    required this.description,
    required this.actionLabel,
    required this.onAction,
  });
  final IconData icon;
  final String title;
  final String description;
  final String actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return LayoutBuilder(
      builder: (context, box) {
        final topSpace = box.maxHeight > AppSpacing.space16 * 4
            ? AppSpacing.space16
            : AppSpacing.md;
        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.xl,
            topSpace,
            AppSpacing.xl,
            AppSpacing.xl,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ExcludeSemantics(
                child: Icon(
                  icon,
                  color: tokens.primaryText,
                  size: AppIconSize.lg,
                ),
              ),
              const SizedBox(height: AppSpacing.lg),
              Semantics(
                header: true,
                child: Text(
                  title,
                  style: PartnerTypography.emptyTitle(tokens.textPrimary),
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Container(
                width: RemoteEditorialTokens.emptyMarkerWidth,
                height: RemoteEditorialTokens.emptyMarkerHeight,
                color: tokens.primary,
              ),
              const SizedBox(height: AppSpacing.lg),
              Text(
                description,
                style: PartnerTypography.emptyDescription(tokens.textSecondary),
              ),
              const SizedBox(height: AppSpacing.xl),
              AppButton(label: actionLabel, onPressed: onAction),
            ],
          ),
        );
      },
    );
  }
}

/// Keep the live transcript, existing chrome and solid dock in one viewport.
class _RemoteStreamComposerOverlay extends StatefulWidget {
  const _RemoteStreamComposerOverlay({
    required this.header,
    required this.hasBottomOverlay,
    required this.streamBuilder,
    required this.overlayBuilder,
  });

  final Widget? header;
  final bool hasBottomOverlay;
  final Widget Function(
    double totalDock,
    double legacyOpaqueDock,
    double topChrome,
    double? topFadeRecoveryBottom,
  )
  streamBuilder;
  final Widget Function(
    Key? receipt,
    Key? context,
    ValueChanged<BuildContext>? inputMeasured,
  )
  overlayBuilder;

  @override
  State<_RemoteStreamComposerOverlay> createState() =>
      _RemoteStreamComposerOverlayState();
}

class _RemoteStreamComposerOverlayState
    extends State<_RemoteStreamComposerOverlay> {
  final _stackKey = GlobalKey();
  final _headerKey = GlobalKey();
  final _overlayKey = GlobalKey();
  final _receiptKey = GlobalKey();
  final _contextKey = GlobalKey();
  BuildContext? _inputSurface;
  double _overlayHeight = 0;
  double _opaqueDockHeight = 0;
  bool _roundDock = false;
  double _headerHeight = 0;
  double? _headerRecoveryBottom;

  void _measure() {
    if (!mounted) return;
    final top = chatReadingLayoutHeight(_headerKey) ?? 0.0;
    final recovery = chatReadingHeaderBottom(
      _stackKey.currentContext,
      _headerKey.currentContext,
    );
    final total = chatReadingLayoutHeight(_overlayKey) ?? 0.0;
    final aboveInput =
        chatReadingDockHeight(_stackKey, _receiptKey.currentContext) ??
        chatReadingDockHeight(_stackKey, _contextKey.currentContext);
    final opaque =
        aboveInput ?? chatReadingDockHeight(_stackKey, _inputSurface) ?? 0.0;
    final previousRecovery = _headerRecoveryBottom;
    final recoveryUnchanged =
        recovery == previousRecovery ||
        (recovery != null &&
            previousRecovery != null &&
            (recovery - previousRecovery).abs() < 0.5);
    if ((top - _headerHeight).abs() < 0.5 &&
        recoveryUnchanged &&
        (total - _overlayHeight).abs() < 0.5 &&
        _roundDock == (aboveInput == null) &&
        (opaque - _opaqueDockHeight).abs() < 0.5) {
      return;
    }
    setState(() {
      _headerHeight = top;
      _headerRecoveryBottom = recovery;
      _overlayHeight = total;
      _opaqueDockHeight = opaque;
      _roundDock = aboveInput == null;
    });
  }

  void _inputMeasured(BuildContext surface) {
    _inputSurface = surface;
    _measure();
  }

  void _scheduleMeasure() =>
      WidgetsBinding.instance.addPostFrameCallback((_) => _measure());

  @override
  Widget build(BuildContext context) {
    _scheduleMeasure();
    final total = widget.hasBottomOverlay ? _overlayHeight : 0.0;
    final live = widget.header != null;
    final opaque = live && widget.hasBottomOverlay ? _opaqueDockHeight : 0.0;
    // Preserve the old bottom mask for the unscoped composer, notably debugState.
    const legacyStrip =
        RemoteComposerOverlayMetrics.presetStripHeight +
        AppSpacing.xs +
        AppSpacing.sm;
    final legacyOpaque = live
        ? 0.0
        : (total > legacyStrip ? total - legacyStrip : total);
    final top = !live
        ? 0.0
        : _headerHeight > 0
        ? _headerHeight
        : MediaQuery.paddingOf(context).top + AppTopBarGeometry.barHeight;
    final statusTop = MediaQuery.paddingOf(context).top;
    return NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (_) {
        _scheduleMeasure();
        return false;
      },
      child: Stack(
        key: _stackKey,
        fit: StackFit.expand,
        children: <Widget>[
          Positioned.fill(
            child: widget.streamBuilder(
              total,
              legacyOpaque,
              top,
              live ? _headerRecoveryBottom : null,
            ),
          ),
          if (live)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: statusTop + AppTopBarGeometry.barHeight,
              child: IgnorePointer(
                // Both the workbench and its AppShell can consume viewInsets.
                // Restore raw view metrics only for this paint sibling. Never
                // put them back into the transcript or the editor's layout.
                child: MediaQuery.fromView(
                  view: View.of(context),
                  child: const _RemoteImeTitleBacking(),
                ),
              ),
            ),
          if (widget.header != null)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SizeChangedLayoutNotifier(
                key: _headerKey,
                child: widget.header!,
              ),
            ),
          if (widget.hasBottomOverlay) ...[
            if (opaque > 0)
              ChatReadingDockBackdrop(height: opaque, followInput: _roundDock),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: SizeChangedLayoutNotifier(
                key: _overlayKey,
                child: widget.overlayBuilder(
                  live ? _receiptKey : null,
                  live ? _contextKey : null,
                  live ? _inputMeasured : null,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// During a real keyboard resize the transcript can rise behind the title.
// Clear the status and action band without changing the original lower fade.
class _RemoteImeTitleBacking extends StatelessWidget {
  const _RemoteImeTitleBacking();

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.viewInsetsOf(context).bottom <= 0) {
      return const SizedBox.shrink();
    }
    final paper = context.tokenColors.surfaceBase;
    return LayoutBuilder(
      builder: (context, bounds) {
        // Use the same physical lower ramp as the action-only backing: adding
        // the safe top must not shift its first or last painted row.
        final lowerFade = 1 - AppTopBarGeometry.buttonInset / bounds.maxHeight;
        return DecoratedBox(
          key: const ValueKey('remote.ime-title-backing'),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [paper, paper, paper.withValues(alpha: 0)],
              stops: [0, lowerFade, 1],
            ),
          ),
        );
      },
    );
  }
}
