import 'dart:ui' as ui;

import 'package:image/image.dart' as img;

/// 图片边缘黑/暗边裁剪与内容区域检测。
///
/// 资料库导入的部分图片（截图、第三方缩放图）会带有黑边或暗灰边，
/// 直接在网格中按原图比例显示会把这些边也展示出来。本工具在：
/// 1) 缩略图生成阶段把黑/暗边裁掉，减少存储；
/// 2) UI 显示阶段按内容实际比例计算容器，让 BoxFit.cover 把残留边裁出可视区。
///
/// 注意：白底文档的白色背景会被视为内容而非边，避免过度裁剪。
class ImageEdgeTrimmer {
  ImageEdgeTrimmer._();

  /// 单边最大裁剪比例：防止 JPEG 伪影或内容稀疏时把正常背景裁掉。
  static const double _maxEdgeRatio = 0.25;

  /// 对 image 包解码出的图片裁剪黑/暗边。
  ///
  /// [threshold] 判定为边的阈值；JPEG 压缩/截图伪影可能让黑边不是纯黑，
  /// 资料库缩略图场景默认使用更宽松的 35。
  /// [maxEdgeRatio] 单边最大裁剪比例，默认 0.25。
  static img.Image trimImagePackage(
    img.Image src, {
    int threshold = 35,
    double maxEdgeRatio = _maxEdgeRatio,
  }) {
    final w = src.width;
    final h = src.height;
    if (w == 0 || h == 0) return src;

    final rect = _detectContentRectImagePackage(
      src,
      threshold: threshold,
      maxEdgeRatio: maxEdgeRatio,
    );
    if (rect == null) return src;

    final newW = rect.width.toInt();
    final newH = rect.height.toInt();
    final left = rect.left.toInt();
    final top = rect.top.toInt();
    if (newW <= 0 ||
        newH <= 0 ||
        (top == 0 && left == 0 && newH == h && newW == w)) {
      return src;
    }
    return img.copyCrop(src, x: left, y: top, width: newW, height: newH);
  }

  /// 检测 image 包图片中实际内容的矩形区域（裁剪黑/暗边）。
  static ui.Rect? _detectContentRectImagePackage(
    img.Image src, {
    required int threshold,
    required double maxEdgeRatio,
  }) {
    final w = src.width;
    final h = src.height;
    if (w == 0 || h == 0) return null;

    final maxEdgeW = (w * maxEdgeRatio).round();
    final maxEdgeH = (h * maxEdgeRatio).round();

    bool isEdge(int x, int y) {
      final p = src.getPixel(x, y);
      final r = p.r.toInt();
      final g = p.g.toInt();
      final b = p.b.toInt();
      final maxChannel = r > g ? (r > b ? r : b) : (g > b ? g : b);
      // 只把偏黑/暗的像素视为边；白色/浅色背景属于正常内容。
      return maxChannel <= threshold;
    }

    // 上
    int top = 0;
    var found = false;
    outer:
    for (var y = 0; y < h && y <= maxEdgeH; y++) {
      for (var x = 0; x < w; x++) {
        if (!isEdge(x, y)) {
          top = y;
          found = true;
          break outer;
        }
      }
    }
    if (!found) return null;

    // 下
    int bottom = h - 1;
    outer:
    for (var y = h - 1; y >= 0 && y >= h - 1 - maxEdgeH; y--) {
      for (var x = 0; x < w; x++) {
        if (!isEdge(x, y)) {
          bottom = y;
          break outer;
        }
      }
    }

    // 左
    int left = 0;
    outer:
    for (var x = 0; x < w && x <= maxEdgeW; x++) {
      for (var y = 0; y < h; y++) {
        if (!isEdge(x, y)) {
          left = x;
          break outer;
        }
      }
    }

    // 右
    int right = w - 1;
    outer:
    for (var x = w - 1; x >= 0 && x >= w - 1 - maxEdgeW; x--) {
      for (var y = 0; y < h; y++) {
        if (!isEdge(x, y)) {
          right = x;
          break outer;
        }
      }
    }

    final newW = right - left + 1;
    final newH = bottom - top + 1;
    if (newW <= 0 || newH <= 0) return null;
    // 内容面积过小（<25% 原图）视为误检，放弃裁剪。
    if (newW * newH < w * h * 0.25) return null;
    return ui.Rect.fromLTWH(
      left.toDouble(),
      top.toDouble(),
      newW.toDouble(),
      newH.toDouble(),
    );
  }

  /// 检测 Flutter [ui.Image] 中实际内容的矩形区域（裁剪黑/暗边）。
  ///
  /// 返回 null 表示整张图为空、无法读取像素或无需裁剪。
  static Future<ui.Rect?> detectContentRect(
    ui.Image image, {
    int threshold = 35,
    double maxEdgeRatio = _maxEdgeRatio,
  }) async {
    final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (byteData == null) return null;
    final bytes = byteData.buffer.asUint8List();
    final w = image.width;
    final h = image.height;
    if (bytes.length < w * h * 4) return null;

    final maxEdgeW = (w * maxEdgeRatio).round();
    final maxEdgeH = (h * maxEdgeRatio).round();

    bool isEdge(int offset) {
      final r = bytes[offset];
      final g = bytes[offset + 1];
      final b = bytes[offset + 2];
      final maxChannel = r > g ? (r > b ? r : b) : (g > b ? g : b);
      // 只把偏黑/暗的像素视为边；白色/浅色背景属于正常内容。
      return maxChannel <= threshold;
    }

    int top = 0;
    var found = false;
    outer:
    for (var y = 0; y < h && y <= maxEdgeH; y++) {
      final row = y * w * 4;
      for (var x = 0; x < w; x++) {
        if (!isEdge(row + x * 4)) {
          top = y;
          found = true;
          break outer;
        }
      }
    }
    if (!found) return null;

    int bottom = h - 1;
    outer:
    for (var y = h - 1; y >= 0 && y >= h - 1 - maxEdgeH; y--) {
      final row = y * w * 4;
      for (var x = 0; x < w; x++) {
        if (!isEdge(row + x * 4)) {
          bottom = y;
          break outer;
        }
      }
    }

    int left = 0;
    outer:
    for (var x = 0; x < w && x <= maxEdgeW; x++) {
      for (var y = 0; y < h; y++) {
        if (!isEdge((y * w + x) * 4)) {
          left = x;
          break outer;
        }
      }
    }

    int right = w - 1;
    outer:
    for (var x = w - 1; x >= 0 && x >= w - 1 - maxEdgeW; x--) {
      for (var y = 0; y < h; y++) {
        if (!isEdge((y * w + x) * 4)) {
          right = x;
          break outer;
        }
      }
    }

    final newW = right - left + 1;
    final newH = bottom - top + 1;
    if (newW <= 0 || newH <= 0) return null;
    // 内容面积过小（<25% 原图）视为误检，放弃裁剪。
    if (newW * newH < w * h * 0.25) return null;
    return ui.Rect.fromLTWH(
      left.toDouble(),
      top.toDouble(),
      newW.toDouble(),
      newH.toDouble(),
    );
  }
}
