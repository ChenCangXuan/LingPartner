part of 'file_library_detail_page.dart';

/// A picture is a root modal, not an external app or a second file-library
/// route. The original list and detail retain the same navigator and state.
class _LibraryPictureViewer extends StatefulWidget {
  const _LibraryPictureViewer({required this.image, required this.title});

  final MemoryImage image;
  final String title;

  static Future<void> open(
    BuildContext context,
    Uint8List bytes,
    String title,
  ) {
    final PartnerTokenColors colors = context.tokenColors;
    final Color background = Theme.of(context).brightness == Brightness.dark
        ? colors.surfaceBase
        : colors.inverseSurface;
    return showGeneralDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: false,
      barrierLabel: '关闭图片预览',
      barrierColor: background,
      pageBuilder: (_, _, _) =>
          _LibraryPictureViewer(image: MemoryImage(bytes), title: title),
    );
  }

  @override
  State<_LibraryPictureViewer> createState() => _LibraryPictureViewerState();
}

class _LibraryPictureViewerState extends State<_LibraryPictureViewer> {
  static const double _minScale = 0.5;
  static const double _maxScale = 4;
  final TransformationController _transform = TransformationController();
  late final ImageStreamListener _sizeListener = ImageStreamListener((
    ImageInfo info,
    bool _,
  ) {
    _imageSize = Size(
      info.image.width.toDouble(),
      info.image.height.toDouble(),
    );
    info.dispose();
  }, onError: (Object _, StackTrace? _) => _imageSize = null);
  ImageStream? _stream;
  Size? _imageSize;
  final Set<int> _activePointers = <int>{};
  Offset? _singleTapStart;

  void _pointerDown(PointerDownEvent event) {
    _singleTapStart = _activePointers.isEmpty ? event.localPosition : null;
    _activePointers.add(event.pointer);
  }

  void _pointerMove(PointerMoveEvent event) {
    final Offset? start = _singleTapStart;
    if (start != null && (event.localPosition - start).distance > kTouchSlop) {
      _singleTapStart = null;
    }
  }

  void _pointerUp(PointerUpEvent event, Size viewport) {
    _activePointers.remove(event.pointer);
    final Offset? start = _singleTapStart;
    _singleTapStart = null;
    if (_activePointers.isEmpty &&
        start != null &&
        (event.localPosition - start).distance <= kTouchSlop) {
      // A parent GestureDetector loses the tap arena to InteractiveViewer's
      // scale recognizer. This only observes the raw single-pointer tap; it
      // does not join the arena or take away the viewer's pan and pinch.
      _onSurfaceTap(event.localPosition, viewport);
    }
  }

  void _pointerCancel(PointerCancelEvent event) {
    _activePointers.remove(event.pointer);
    _singleTapStart = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ImageStream next = widget.image.resolve(
      createLocalImageConfiguration(context),
    );
    if (next.key == _stream?.key) return;
    _stream?.removeListener(_sizeListener);
    _imageSize = null;
    _stream = next..addListener(_sizeListener);
  }

  @override
  void dispose() {
    _stream?.removeListener(_sizeListener);
    _transform.dispose();
    super.dispose();
  }

  void _close() {
    if (ModalRoute.of(context)?.isCurrent ?? false) {
      Navigator.of(context).pop();
    }
  }

  void _onSurfaceTap(Offset position, Size area) {
    final Size? image = _imageSize;
    // The barrier has no independent dismiss tap, even outside SafeArea.
    // Only genuine empty space at the untransformed in-app view may close.
    if (image == null || !_transform.value.isIdentity()) {
      return;
    }
    final Size painted = applyBoxFit(BoxFit.contain, image, area).destination;
    if (!Alignment.center
        .inscribe(painted, Offset.zero & area)
        .contains(position)) {
      _close();
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors colors = context.tokenColors;
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    final double navigationInset = MediaQuery.viewPaddingOf(context).bottom;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light.copyWith(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarIconBrightness: dark
            ? Brightness.light
            : Brightness.dark,
        systemNavigationBarContrastEnforced: false,
      ),
      child: Material(
        color: dark ? colors.surfaceBase : colors.inverseSurface,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            SafeArea(
              child: Stack(
                children: <Widget>[
                  Positioned.fill(
                    child: LayoutBuilder(
                      builder:
                          (BuildContext context, BoxConstraints constraints) {
                            return Listener(
                              behavior: HitTestBehavior.opaque,
                              onPointerDown: _pointerDown,
                              onPointerMove: _pointerMove,
                              onPointerUp: (PointerUpEvent event) =>
                                  _pointerUp(event, constraints.biggest),
                              onPointerCancel: _pointerCancel,
                              child: InteractiveViewer(
                                key: const ValueKey<String>(
                                  'library.detail.pictureViewer',
                                ),
                                transformationController: _transform,
                                minScale: _minScale,
                                maxScale: _maxScale,
                                child: Center(
                                  child: Image(
                                    image: widget.image,
                                    fit: BoxFit.contain,
                                    width: double.infinity,
                                    height: double.infinity,
                                    semanticLabel: widget.title,
                                    frameBuilder: (_, child, frame, sync) =>
                                        frame != null || sync
                                        ? KeyedSubtree(
                                            key: const ValueKey<String>(
                                              'library.detail.picturePixels',
                                            ),
                                            child: child,
                                          )
                                        : child,
                                    errorBuilder: (_, _, _) => Padding(
                                      padding: const EdgeInsets.all(
                                        AppSpacing.pageMargin,
                                      ),
                                      child: Text(
                                        '图片已损坏，无法预览',
                                        textAlign: TextAlign.center,
                                        style: PartnerTypography.sectionTitleOf(
                                          colors,
                                          size: PartnerTypography.bodyMedium,
                                          color: dark
                                              ? colors.textPrimary
                                              : colors.onInverseSurface,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                    ),
                  ),
                  Positioned(
                    top: AppSpacing.md,
                    right: AppSpacing.pageMargin,
                    child: AppTopBarButton(
                      key: const ValueKey<String>(
                        'library.detail.imageViewerClose',
                      ),
                      icon: AppIcons.close,
                      tooltip: '关闭图片预览',
                      onPressed: _close,
                    ),
                  ),
                ],
              ),
            ),
            if (navigationInset > 0)
              // Some Android three-button configurations keep the system
              // theme's navigation icon brightness. Match just its own inset
              // to that theme, leaving the picture viewport fully dark.
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                height: navigationInset,
                child: IgnorePointer(
                  child: ColoredBox(
                    key: const ValueKey<String>(
                      'library.detail.systemNavigationInset',
                    ),
                    color: colors.surfaceBase,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
