/// 对话页全屏图片预览页（支持双指缩放、双击定点缩放、缩放锁页、单击显隐工具栏与本地保存）。
///
/// 缩放视口即整块页面区域：缩放控件在最外层铺满，图片居中放在里面，
/// 因此 1.0 表示“适屏”，放大作用于图片本身而不是它适配后的那一小块矩形。
library;

import 'dart:async';
import 'dart:io' show Directory, File, Platform;
import 'dart:math' as math;
import 'dart:typed_data' show Uint8List;
import 'dart:ui' as ui show ImageDescriptor, ImmutableBuffer;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/theme/app_icon_size.dart';
import '../../core/theme/darkroom_tokens.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/theme/app_icons.dart';

/// 单张待预览图片。
class PartnerPreviewImage {
  const PartnerPreviewImage({
    required this.bytes,
    required this.name,
    this.heroTag,
  });

  final Uint8List bytes;
  final String name;
  final Object? heroTag;
}

/// 全屏图片查看器（对话气泡图片与输入栏暂存缩略图共用）。
class PartnerImagePreviewPage extends StatefulWidget {
  const PartnerImagePreviewPage({
    super.key,
    required this.images,
    this.initialIndex = 0,
  });

  final List<PartnerPreviewImage> images;
  final int initialIndex;

  /// 打开全屏图片预览页。
  static Future<void> open(
    BuildContext context, {
    required List<PartnerPreviewImage> images,
    int initialIndex = 0,
  }) {
    if (images.isEmpty) return Future<void>.value();
    final int safeIndex = initialIndex.clamp(0, images.length - 1);
    final Color scrim = DarkroomTokens.background.withValues(alpha: 0.94);
    return Navigator.of(context).push<void>(
      PageRouteBuilder<void>(
        opaque: false,
        barrierColor: scrim,
        pageBuilder:
            (BuildContext _, Animation<double> _, Animation<double> _) {
              return PartnerImagePreviewPage(
                images: images,
                initialIndex: safeIndex,
              );
            },
        transitionsBuilder:
            (
              BuildContext _,
              Animation<double> animation,
              Animation<double> _,
              Widget child,
            ) {
              return FadeTransition(opacity: animation, child: child);
            },
      ),
    );
  }

  @override
  State<PartnerImagePreviewPage> createState() =>
      _PartnerImagePreviewPageState();
}

class _PartnerImagePreviewPageState extends State<PartnerImagePreviewPage>
    with SingleTickerProviderStateMixin {
  /// 双击放大的目标倍率（相对适屏基准），受每张图的清晰上限约束。
  static const double _doubleTapScale = 2.5;
  static const double _zoomLockThreshold = 1.01;

  /// 1.0 即“整图适屏”，不允许缩到比适屏更小。
  static const double _minScale = 1.0;
  static const double _maxScaleFloor = 2.0;
  static const double _maxScaleCeiling = 6.0;
  static const double _maxScaleFallback = 4.0;

  /// 解码宽度上限 = 屏幕物理宽 × 该系数，用来给长截图与相机原图的解码内存封顶。
  static const double _decodeScreenFactor = 2.0;

  /// 允许比“一个原图像素对应一个设备像素”再放大这么多倍，再往上只会更糊。
  static const double _crispTolerance = 2.0;

  /// 手动翻页阈值：横向位移超过它才翻页（40 像素不翻、80 像素翻）。
  static const double _pageSwipeThreshold = 60.0;

  late final PageController _pageController;
  late final AnimationController _zoomAnimController;
  late int _currentIndex;

  final Map<int, TransformationController> _transformControllers =
      <int, TransformationController>{};
  final Map<int, int> _nativeWidths = <int, int>{};
  final Map<int, int> _nativeHeights = <int, int>{};
  Animation<Matrix4>? _zoomAnimation;
  TapDownDetails? _doubleTapDetails;
  Size _viewportSize = Size.zero;
  double _devicePixelRatio = 1.0;

  bool _clamping = false;
  int _activePointers = 0;
  bool _gestureHadMultiplePointers = false;
  Offset? _pointerDownPosition;

  bool _isZoomed = false;
  bool _chromeVisible = true;
  bool _saving = false;
  String? _statusMessage;
  Timer? _statusTimer;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex.clamp(0, widget.images.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(_onZoomTick);
    unawaited(_measureImages());
  }

  @override
  void dispose() {
    _statusTimer?.cancel();
    _zoomAnimController.removeListener(_onZoomTick);
    _zoomAnimController.dispose();
    for (final TransformationController ctrl in _transformControllers.values) {
      ctrl.dispose();
    }
    _transformControllers.clear();
    _pageController.dispose();
    super.dispose();
  }

  /// 只读图片头部拿原始像素尺寸：用于算清晰倍率与解码上限，不做整图解码。
  Future<void> _measureImages() async {
    for (int index = 0; index < widget.images.length; index++) {
      ui.ImmutableBuffer? buffer;
      ui.ImageDescriptor? descriptor;
      try {
        buffer = await ui.ImmutableBuffer.fromUint8List(widget.images[index].bytes);
        descriptor = await ui.ImageDescriptor.encoded(buffer);
        final int width = descriptor.width;
        final int height = descriptor.height;
        if (!mounted) return;
        if (width == _nativeWidths[index] && height == _nativeHeights[index]) {
          continue;
        }
        setState(() {
          _nativeWidths[index] = width;
          _nativeHeights[index] = height;
        });
      } catch (_) {
        // 头信息读不出时按保守倍率显示，不影响预览与保存。
      } finally {
        descriptor?.dispose();
        buffer?.dispose();
      }
    }
  }

  TransformationController _controllerFor(int index) {
    return _transformControllers.putIfAbsent(index, () {
      final TransformationController ctrl = TransformationController();
      ctrl.addListener(() {
        if (index != _currentIndex || !mounted) return;
        _clampTranslation(index);
        final bool zoomed = ctrl.value.getMaxScaleOnAxis() > _zoomLockThreshold;
        if (zoomed != _isZoomed) {
          setState(() => _isZoomed = zoomed);
        }
      });
      return ctrl;
    });
  }

  void _onZoomTick() {
    final Animation<Matrix4>? anim = _zoomAnimation;
    if (anim == null) return;
    _controllerFor(_currentIndex).value = anim.value;
  }

  void _onPageChanged(int index) {
    final int previous = _currentIndex;
    _zoomAnimController.stop();
    final TransformationController? prevCtrl = _transformControllers[previous];
    if (prevCtrl != null &&
        prevCtrl.value.getMaxScaleOnAxis() > _zoomLockThreshold) {
      prevCtrl.value = Matrix4.identity();
    }
    setState(() {
      _currentIndex = index;
      _isZoomed =
          _controllerFor(index).value.getMaxScaleOnAxis() > _zoomLockThreshold;
    });
  }

  /// 解码宽度上限：长截图与相机原图按屏幕物理宽的两倍封顶，避免整图全量解码。
  int? _decodeWidthFor(double viewportWidth, double devicePixelRatio) {
    if (viewportWidth <= 0 || devicePixelRatio <= 0) return null;
    return (viewportWidth * devicePixelRatio * _decodeScreenFactor).round();
  }

  /// 图片自身在视口里的几何：显示矩形与它在视口内的居中偏移。
  _PageGeometry? _geometryFor(int index, Size viewport) {
    final int? nativeWidth = _nativeWidths[index];
    final int? nativeHeight = _nativeHeights[index];
    if (nativeWidth == null ||
        nativeHeight == null ||
        nativeWidth <= 0 ||
        nativeHeight <= 0 ||
        viewport.width <= 0 ||
        viewport.height <= 0) {
      return null;
    }
    final double aspect = nativeWidth / nativeHeight;
    final double displayWidth = math
        .min(math.min(viewport.width, viewport.height * aspect), nativeWidth.toDouble());
    final double displayHeight = displayWidth / aspect;
    return _PageGeometry(
      viewport: viewport,
      displayWidth: displayWidth,
      displayHeight: displayHeight,
      offsetX: (viewport.width - displayWidth) / 2,
      offsetY: (viewport.height - displayHeight) / 2,
    );
  }

  /// 每张图的清晰上限：解码宽 / 实际显示宽（设备像素口径），再留一点数字放大余量。
  double _maxScaleFor(int index, Size viewport, double devicePixelRatio) {
    final _PageGeometry? geo = _geometryFor(index, viewport);
    if (geo == null || devicePixelRatio <= 0) return _maxScaleFallback;
    final int? cap = _decodeWidthFor(viewport.width, devicePixelRatio);
    final int nativeWidth = _nativeWidths[index]!;
    final double decodedWidth = cap == null
        ? nativeWidth.toDouble()
        : math.min(nativeWidth, cap).toDouble();
    final double crisp = decodedWidth / (geo.displayWidth * devicePixelRatio);
    return (crisp * _crispTolerance)
        .clamp(_maxScaleFloor, _maxScaleCeiling)
        .toDouble();
  }

  /// 把平移量夹在图片实际渲染矩形内；图片比视口窄/矮的那根轴钉在居中位置。
  void _clampTranslation(int index) {
    if (_clamping) return;
    final _PageGeometry? geo = _geometryFor(index, _viewportSize);
    if (geo == null) return;
    final TransformationController ctrl = _controllerFor(index);
    final Matrix4 matrix = ctrl.value;
    final double scale = matrix.getMaxScaleOnAxis();
    final Offset clamped = geo.clampTranslation(
      matrix.storage[12],
      matrix.storage[13],
      scale,
    );
    if ((clamped.dx - matrix.storage[12]).abs() < 0.01 &&
        (clamped.dy - matrix.storage[13]).abs() < 0.01) {
      return;
    }
    _clamping = true;
    ctrl.value = matrix.clone()..setTranslationRaw(clamped.dx, clamped.dy, 0.0);
    _clamping = false;
  }

  // 翻页改由指针计数手动驱动：页签常驻禁滚，双指出现过就整段放弃翻页。
  void _onPointerDown(PointerDownEvent event) {
    _activePointers += 1;
    if (_activePointers == 1) {
      _pointerDownPosition = event.position;
      _gestureHadMultiplePointers = false;
    } else {
      _gestureHadMultiplePointers = true;
    }
  }

  void _onPointerCancel(PointerCancelEvent event) {
    _activePointers = math.max(0, _activePointers - 1);
    _gestureHadMultiplePointers = true;
    if (_activePointers == 0) _pointerDownPosition = null;
  }

  void _onPointerUp(PointerUpEvent event) {
    _activePointers = math.max(0, _activePointers - 1);
    if (_activePointers > 0) return;
    final Offset? start = _pointerDownPosition;
    _pointerDownPosition = null;
    final bool hadMultiple = _gestureHadMultiplePointers;
    _gestureHadMultiplePointers = false;
    if (start == null || hadMultiple || _isZoomed) return;
    final Offset delta = event.position - start;
    if (delta.dx.abs() < _pageSwipeThreshold ||
        delta.dx.abs() <= delta.dy.abs()) {
      return;
    }
    final int target = delta.dx < 0 ? _currentIndex + 1 : _currentIndex - 1;
    if (target < 0 || target >= widget.images.length) return;
    _pageController.animateToPage(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  void _handleDoubleTap() {
    final TransformationController ctrl = _controllerFor(_currentIndex);
    final Matrix4 begin = ctrl.value;
    final bool zoomed = begin.getMaxScaleOnAxis() > _zoomLockThreshold;
    final Size viewport = _viewportSize;
    final double maxScale = _maxScaleFor(
      _currentIndex,
      viewport,
      _devicePixelRatio,
    );
    final double target = math.min(_doubleTapScale, maxScale);
    final _PageGeometry? geo = _geometryFor(_currentIndex, viewport);
    final Matrix4 end;
    if (zoomed || target <= _zoomLockThreshold || geo == null) {
      end = Matrix4.identity();
    } else {
      final Offset tap =
          _doubleTapDetails?.localPosition ?? viewport.center(Offset.zero);
      final Offset clamped = geo.clampTranslation(
        -tap.dx * (target - 1.0),
        -tap.dy * (target - 1.0),
        target,
      );
      end = Matrix4.diagonal3Values(target, target, 1.0)
        ..setTranslationRaw(clamped.dx, clamped.dy, 0.0);
    }
    _zoomAnimation = Matrix4Tween(begin: begin, end: end).animate(
      CurvedAnimation(parent: _zoomAnimController, curve: Curves.easeOutCubic),
    );
    _zoomAnimController.forward(from: 0.0);
  }

  Widget _buildImageFrame(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) {
    if (wasSynchronouslyLoaded || frame != null) return child;
    return Center(
      child: SizedBox(
        width: AppIconSize.lg,
        height: AppIconSize.lg,
        child: CircularProgressIndicator(
          strokeWidth: AppSpacing.quarter,
          color: DarkroomTokens.foreground.withValues(alpha: 0.68),
        ),
      ),
    );
  }

  Widget _buildPage(
    int index,
    BoxConstraints constraints,
    double devicePixelRatio,
  ) {
    final PartnerPreviewImage img = widget.images[index];
    final Widget content = Image.memory(
      img.bytes,
      fit: BoxFit.scaleDown,
      gaplessPlayback: true,
      cacheWidth: _decodeWidthFor(constraints.maxWidth, devicePixelRatio),
      filterQuality: FilterQuality.medium,
      frameBuilder: _buildImageFrame,
    );
    final Widget viewer = InteractiveViewer(
      transformationController: _controllerFor(index),
      minScale: _minScale,
      maxScale: _maxScaleFor(index, constraints.biggest, devicePixelRatio),
      panEnabled: true,
      scaleEnabled: true,
      child: Center(child: content),
    );
    if (img.heroTag != null) {
      return Hero(tag: img.heroTag!, child: viewer);
    }
    return viewer;
  }

  void _showStatus(String message) {
    _statusTimer?.cancel();
    if (!mounted) return;
    setState(() => _statusMessage = message);
    _statusTimer = Timer(const Duration(seconds: 2), () {
      if (!mounted) return;
      setState(() => _statusMessage = null);
    });
  }

  String _sanitizeFilename(String raw) {
    final String base = p.basename(raw.trim());
    final String cleaned = base.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    if (cleaned.isEmpty) {
      return 'partner_${DateTime.now().millisecondsSinceEpoch}.png';
    }
    final String ext = p.extension(cleaned);
    if (ext.isEmpty) {
      return '${cleaned}_${DateTime.now().millisecondsSinceEpoch}.png';
    }
    final String stem = p.basenameWithoutExtension(cleaned);
    return '${stem}_${DateTime.now().millisecondsSinceEpoch}$ext';
  }

  Future<Directory> _resolveSaveDirectory() async {
    if (Platform.isAndroid) {
      final Directory publicPictures = Directory(
        '/storage/emulated/0/Pictures/DSHPartner',
      );
      try {
        if (!await publicPictures.exists()) {
          await publicPictures.create(recursive: true);
        }
        return publicPictures;
      } catch (_) {
        final Directory? external = await getExternalStorageDirectory();
        if (external != null) {
          final Directory fallback = Directory(
            p.join(external.path, 'Pictures'),
          );
          await fallback.create(recursive: true);
          return fallback;
        }
      }
    }
    final Directory docs = await getApplicationDocumentsDirectory();
    final Directory fallback = Directory(
      p.join(docs.path, 'DSHPartner_Images'),
    );
    await fallback.create(recursive: true);
    return fallback;
  }

  Future<void> _saveCurrentImage() async {
    if (_saving) return;
    final PartnerPreviewImage current = widget.images[_currentIndex];
    setState(() => _saving = true);
    try {
      final Directory dir = await _resolveSaveDirectory();
      final String filename = _sanitizeFilename(current.name);
      final File target = File(p.join(dir.path, filename));
      await target.writeAsBytes(current.bytes, flush: true);
      if (Platform.isAndroid) {
        try {
          const MethodChannel channel = MethodChannel('dshpartner/storage');
          await channel.invokeMethod<bool>('scanMediaFile', <String, String>{
            'path': target.path,
          });
        } catch (_) {
          // 通道未注册或测试环境跳过媒体库扫描，文件已落盘。
        }
      }
      _showStatus('已保存到系统相册');
    } catch (_) {
      _showStatus('保存失败，请检查存储权限');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
  @override
  Widget build(BuildContext context) {
    final int total = widget.images.length;
    final PartnerPreviewImage current = widget.images[_currentIndex];
    final Color barBg = DarkroomTokens.background.withValues(alpha: 0.56);
    final double devicePixelRatio = MediaQuery.devicePixelRatioOf(context);

    return Scaffold(
      backgroundColor: DarkroomTokens.background,
      body: Stack(
        children: <Widget>[
          GestureDetector(
            key: const ValueKey<String>('partner_image_preview_dismiss'),
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _chromeVisible = !_chromeVisible),
            onDoubleTapDown: (TapDownDetails d) => _doubleTapDetails = d,
            onDoubleTap: _handleDoubleTap,
            child: Listener(
              onPointerDown: _onPointerDown,
              onPointerUp: _onPointerUp,
              onPointerCancel: _onPointerCancel,
              child: PageView.builder(
                controller: _pageController,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: total,
                onPageChanged: _onPageChanged,
                itemBuilder: (BuildContext _, int index) {
                  return LayoutBuilder(
                    builder: (BuildContext _, BoxConstraints constraints) {
                      _viewportSize = constraints.biggest;
                      _devicePixelRatio = devicePixelRatio;
                      return _buildPage(index, constraints, devicePixelRatio);
                    },
                  );
                },
              ),
            ),
          ),
          // 顶部操作栏
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_chromeVisible,
              child: AnimatedOpacity(
                opacity: _chromeVisible ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 180),
                child: ColoredBox(
                  color: barBg,
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.md,
                        vertical: AppSpacing.xs,
                      ),
                      child: Row(
                        children: <Widget>[
                          if (total > 1)
                            Padding(
                              padding: const EdgeInsets.only(
                                right: AppSpacing.sm,
                              ),
                              child: Text(
                                '${_currentIndex + 1} / $total',
                                style: TextStyle(
                                  fontSize: PartnerTypography.bodySmall,
                                  color: DarkroomTokens.foreground,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          Expanded(
                            child: Text(
                              current.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: PartnerTypography.bodySmall,
                                color: DarkroomTokens.foreground.withValues(
                                  alpha: 0.84,
                                ),
                              ),
                            ),
                          ),
                          Semantics(
                            button: true,
                            label: '关闭预览',
                            child: IconButton(
                              key: const ValueKey<String>(
                                'partner_image_preview_close',
                              ),
                              onPressed: () => Navigator.of(context).pop(),
                              icon: Icon(
                                AppIcons.close,
                                size: AppIconSize.lg,
                                color: DarkroomTokens.foreground,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          // 底部操作栏（保存图片）
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_chromeVisible,
              child: AnimatedOpacity(
                opacity: _chromeVisible ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 180),
                child: ColoredBox(
                  color: barBg,
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.lg,
                        vertical: AppSpacing.sm,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: <Widget>[
                          Semantics(
                            button: true,
                            label: '保存图片',
                            child: TextButton.icon(
                              key: const ValueKey<String>(
                                'partner_image_preview_save',
                              ),
                              onPressed: _saving ? null : _saveCurrentImage,
                              icon: Icon(
                                AppIcons.download,
                                size: AppIconSize.md,
                                color: DarkroomTokens.foreground,
                              ),
                              label: Text(
                                _saving ? '保存中...' : '保存图片',
                                style: TextStyle(
                                  fontSize: PartnerTypography.bodySmall,
                                  color: DarkroomTokens.foreground,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          // 保存反馈轻提示
          if (_statusMessage != null)
            Positioned(
              left: AppSpacing.xl,
              right: AppSpacing.xl,
              bottom: AppSpacing.space16 + AppSpacing.lg,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.lg,
                    vertical: AppSpacing.sm,
                  ),
                  decoration: smoothDecoration(
                    color: DarkroomTokens.background.withValues(alpha: 0.88),
                    borderRadius: AppRadius.borderMD,
                    borderColor: DarkroomTokens.foreground.withValues(
                      alpha: 0.16,
                    ),
                  ),
                  child: Text(
                    _statusMessage!,
                    style: TextStyle(
                      fontSize: PartnerTypography.bodySmall,
                      color: DarkroomTokens.foreground,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
/// 图片在视口里的实际渲染矩形：既不是原图像素，也不是整块视口。
class _PageGeometry {
  const _PageGeometry({
    required this.viewport,
    required this.displayWidth,
    required this.displayHeight,
    required this.offsetX,
    required this.offsetY,
  });

  final Size viewport;
  final double displayWidth;
  final double displayHeight;
  final double offsetX;
  final double offsetY;

  /// 把平移量夹在图片矩形内；图片比视口窄或矮的那根轴钉在居中位置。
  Offset clampTranslation(double tx, double ty, double scale) {
    return Offset(
      _clampAxis(tx, offsetX, viewport.width, displayWidth, scale),
      _clampAxis(ty, offsetY, viewport.height, displayHeight, scale),
    );
  }

  double _clampAxis(
    double translation,
    double offset,
    double viewportExtent,
    double contentExtent,
    double scale,
  ) {
    if (contentExtent * scale <= viewportExtent + 0.001) {
      return viewportExtent / 2 - (offset + contentExtent / 2) * scale;
    }
    final double lower = viewportExtent - (offset + contentExtent) * scale;
    final double upper = -offset * scale;
    if (translation < lower) return lower;
    if (translation > upper) return upper;
    return translation;
  }
}
