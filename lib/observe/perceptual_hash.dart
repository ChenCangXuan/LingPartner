/// 感知哈希差分（契约 `08` §8.2.3；V6、V7）。
///
/// **算法选择**：dHash（差分哈希）。理由是与 pHash 相比它：
/// - 不需要 DCT，纯整数运算，5 秒一帧的路径上开销可忽略；
/// - 实现对「亮度渐变」不敏感，而屏幕截图的变化主要是布局而非色偏。
///
/// **位宽 64 位**，存 `BIGINT` 或 16 位十六进制串（§8.2.3 表）。
///
/// **判同只用汉明距离**，阈值来自配置表（**不写死**，§8.2.3「阈值不写死」）。
///
/// **它只回答「一样不一样」，不回答「是什么」**（§8.2.3 末句）。
/// 任何「这个画面重不重要」的判断都不许放进来。
library;

import 'dart:typed_data';

/// 64 位感知哈希。
extension type const PerceptualHash(int value) {
  /// 十六进制串（16 位，小写）。
  ///
  /// **必须按 64 位无符号解释**：dHash 的 64 个位都可能置 1，
  /// 最高位置 1 时 Dart 的 `int`（64 位有符号）是负数，而
  /// `toRadixString(16)` 对负数输出 `-1` 这种形态——实测
  /// `(-1).toRadixString(16) == '-1'`，`padLeft(16, '0')` 会得到
  /// `00000000000000-1`，那是个**垃圾值**，存进库读回来永远错且不报错。
  ///
  /// 用 `BigInt` 映射到无符号域再转字符串。
  String get hex {
    final BigInt unsigned =
        BigInt.from(value) & BigInt.parse('ffffffffffffffff', radix: 16);
    return unsigned.toRadixString(16).padLeft(16, '0');
  }

  /// 与另一个哈希的汉明距离。
  int distanceTo(PerceptualHash other) =>
      _popCount((value ^ other.value) & _mask64);

  /// 是否能解析成 16 位十六进制。
  ///
  /// **必须经 `BigInt`**：Dart 的 `int` 是 64 位**有符号**的，最大值
  /// `0x7FFFFFFFFFFFFFFF`。16 位十六进制（64 位无符号）在最高位置 1 时
  /// `int.tryParse(..., radix: 16)` 会返回 null——实测
  /// `int.tryParse('ffffffffffffffff', radix: 16) == null`。
  /// 那会让「hex 往返」这条判据失败，而 hex 正是数据库里的存储形态。
  static PerceptualHash? tryParse(String? text) {
    if (text == null || text.length != 16) return null;
    try {
      final BigInt parsed = BigInt.parse(text, radix: 16) & _mask64Big;
      // **必须手工做「无符号 → 有符号」**：`BigInt.toInt()` 在值超出
      // 64 位有符号范围时会**封顶**而不是回绕——实测
      // `BigInt.parse('ffffffffffffffff', radix: 16).toInt()`
      // 返回 `0x7FFFFFFFFFFFFFFF`，不是 -1。那会让「hex 往返」失败，
      // 而 hex 正是数据库存储形态。
      final BigInt signed =
          parsed >= _signBitBig ? parsed - _twoTo64 : parsed;
      return PerceptualHash(signed.toInt());
    } catch (_) {
      return null;
    }
  }
}

const int _mask64 = 0xFFFFFFFFFFFFFFFF;

/// 64 位全 1（BigInt 形态）。
final BigInt _mask64Big = BigInt.parse('ffffffffffffffff', radix: 16);

/// 2^63（有符号 64 位的符号位）。
final BigInt _signBitBig = BigInt.one << 63;

/// 2^64。
final BigInt _twoTo64 = BigInt.one << 64;

/// 汉明重量（64 位内）。
int _popCount(int x) {
  int v = x & _mask64;
  int count = 0;
  while (v != 0) {
    v &= v - 1;
    count++;
  }
  return count;
}

/// 一帧的灰度缩略图（dHash 的输入）。
///
/// 只保留 9x8 的灰度网格——dHash 只需要比较相邻像素的亮度大小，
/// 不需要完整图像。
class GrayThumbnail {
  const GrayThumbnail(this.luma);

  /// 行优先的 9x8 灰度值（0–255），共 72 个。
  final Uint8List luma;

  static const int width = 9;
  static const int height = 8;

  /// 是否形状正确。
  bool get isValid => luma.length == width * height;

  /// 从任意 RGBA 像素数据降采样成灰度缩略图。
  ///
  /// [rgba] 是行优先的 RGBA 字节，[srcWidth] × [srcHeight]。
  /// 用**区域平均**而不是最近邻：最近邻会让单像素噪声（光标、通知点）
  /// 直接影响哈希，而区域平均把它摊薄。
  factory GrayThumbnail.fromRgba({
    required Uint8List rgba,
    required int srcWidth,
    required int srcHeight,
  }) {
    if (srcWidth <= 0 || srcHeight <= 0) {
      return GrayThumbnail(Uint8List(width * height));
    }
    final Uint8List out = Uint8List(width * height);
    for (int gy = 0; gy < height; gy++) {
      final int y0 = (gy * srcHeight) ~/ height;
      final int y1 = ((gy + 1) * srcHeight) ~/ height;
      for (int gx = 0; gx < width; gx++) {
        final int x0 = (gx * srcWidth) ~/ width;
        final int x1 = ((gx + 1) * srcWidth) ~/ width;
        int sum = 0;
        int n = 0;
        for (int y = y0; y < y1; y++) {
          for (int x = x0; x < x1; x++) {
            final int i = (y * srcWidth + x) * 4;
            if (i + 2 >= rgba.length) continue;
            // 亮度近似（ITU-R BT.601），整数权重避免浮点。
            final int r = rgba[i];
            final int g = rgba[i + 1];
            final int b = rgba[i + 2];
            sum += (299 * r + 587 * g + 114 * b) ~/ 1000;
            n++;
          }
        }
        out[gy * width + gx] = n == 0 ? 0 : (sum ~/ n);
      }
    }
    return GrayThumbnail(out);
  }
}

/// 差分哈希计算。
abstract final class DHash {
  /// 从灰度缩略图算 64 位 dHash。
  ///
  /// 每行比较相邻两个像素：左 < 右 置 1，否则置 0。8 行 × 8 对 = 64 位。
  static PerceptualHash compute(GrayThumbnail thumb) {
    if (!thumb.isValid) return const PerceptualHash(0);
    int hash = 0;
    int bit = 0;
    for (int y = 0; y < GrayThumbnail.height; y++) {
      for (int x = 0; x < GrayThumbnail.width - 1; x++) {
        final int left = thumb.luma[y * GrayThumbnail.width + x];
        final int right = thumb.luma[y * GrayThumbnail.width + x + 1];
        if (left < right) {
          hash |= (1 << bit);
        }
        bit++;
      }
    }
    return PerceptualHash(hash);
  }
}

/// 差分判定结果。
class DifferenceVerdict {
  const DifferenceVerdict({
    required this.isSamePicture,
    required this.distance,
    required this.threshold,
  });

  /// 是否判为「同一画面」。
  final bool isSamePicture;

  /// 汉明距离。
  final int distance;

  /// 使用的阈值（来自配置）。
  final int threshold;
}

/// 差分器。
///
/// **阈值必须由调用方从配置表读**，本类不提供默认值——
/// §8.2.3 明令「阈值不写死，初始值实机标定后写入配置表，代码只读配置」。
/// 若这里给默认值，就会有人不配置也能跑，那条纪律就失效了。
class PictureComparator {
  const PictureComparator({required this.threshold});

  /// 汉明距离 ≤ 此值视为「同一画面」。
  final int threshold;

  /// 比较两帧。
  ///
  /// **判同后果**（§8.2.3）：不入 `obs_frames`（只更新 `lastSeenAt`）、
  /// 不进拼图、不触发模型。本类只给结论，落库动作归调用方。
  DifferenceVerdict compare(PerceptualHash a, PerceptualHash b) {
    final int d = a.distanceTo(b);
    return DifferenceVerdict(
      isSamePicture: d <= threshold,
      distance: d,
      threshold: threshold,
    );
  }
}

/// 感知哈希差分的状态机（管「上一帧」）。
///
/// 单独一层的原因是：**「与上一帧比对」这件事有状态**，
/// 而 [PictureComparator] 是纯函数。把状态放一起会让纯函数不能再测。
class FrameDifferenceTracker {
  FrameDifferenceTracker({required this.comparator});

  final PictureComparator comparator;

  PerceptualHash? _last;

  /// 最近一帧的哈希（null = 还没收到任何帧）。
  PerceptualHash? get last => _last;

  /// 判同次数（供 V5「静止 10 分钟模型调用 0 次」的对账）。
  int sameCount = 0;

  /// 判异次数。
  int differentCount = 0;

  /// 提交一帧，返回判定结果。
  ///
  /// **第一帧永远判异**（没有可比对象）——它必须入 `obs_frames`，
  /// 否则时间轴会缺起点。
  DifferenceVerdict submit(PerceptualHash hash) {
    final PerceptualHash? previous = _last;
    _last = hash;
    if (previous == null) {
      differentCount++;
      return DifferenceVerdict(
        isSamePicture: false,
        distance: 64,
        threshold: comparator.threshold,
      );
    }
    final DifferenceVerdict verdict = comparator.compare(previous, hash);
    if (verdict.isSamePicture) {
      sameCount++;
    } else {
      differentCount++;
    }
    return verdict;
  }
}
