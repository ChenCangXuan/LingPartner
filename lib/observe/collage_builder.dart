/// 时间序列拼图器（契约 `08` §8.3.1–§8.3.5.1；V11、V12、V14）。
///
/// ## 三件必须做到的事
///
/// 1. **网格形态**（§8.3.1）：3×2 六帧默认、2×2 四帧备选。
/// 2. **每格烧 ASCII 序号与时间**（§8.3.2）：格式 `<序号> <HH:MM:SS>`，
///    例 `#3 21:07:35`。**只能烧 ASCII**——`image` 4.8.0 的内置位图字体
///    只有 `arial_14/24/48`，中文码点会被 `drawString` 直接跳过。
/// 3. **图与时间元数据成对**（§8.3.3）：拼图必须与 `windowStart` /
///    `windowEnd` / `frameTimestamps[]` / 格序号一起发，
///    **不得只发图不带元数据**——没有时间元数据，模型只能编时间。
///
/// ## 分辨率几何（§8.3.5、§8.3.5.1）
///
/// 旧契约的「每格 720×1600」在 2048 上限下**交付不了**（几何约束）。
/// 本工程按实测结论：**3×2 @2048 宽，每格 682×1499，W_min = 400**。
/// 低于 400 宽的组合不得作为默认配置。
library;

import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// 网格形态（§8.3.1）。
enum CollageGrid {
  /// 3 列 × 2 行 = 6 帧。**默认形态**。
  threeByTwo(columns: 3, rows: 2),

  /// 2 列 × 2 行 = 4 帧。变化少、需要更多每格细节时用。
  twoByTwo(columns: 2, rows: 2);

  const CollageGrid({required this.columns, required this.rows});

  final int columns;
  final int rows;

  /// 帧数。
  int get frameCount => columns * rows;

  /// wire 值（`3x2` / `2x2`）。
  String get wire => '${columns}x$rows';

  static CollageGrid? tryParse(String? value) {
    for (final CollageGrid g in values) {
      if (g.wire == value) return g;
    }
    return null;
  }
}

/// 一帧的输入。
class CollageFrame {
  const CollageFrame({
    required this.bytes,
    required this.capturedAt,
    this.width = 0,
    this.height = 0,
  });

  /// 原始图像字节（PNG/JPEG）。
  final Uint8List bytes;

  /// **系统时间戳**（`ScreenshotResult.getTimestamp()` 换算）。
  ///
  /// **不是 `DateTime.now()`**（§8.3.2）：系统时间戳是合成那一刻打的，
  /// `now()` 是回调被调度到的时间，两者可能差几十到几百毫秒；
  /// 审计要求时间点能对上帧。
  final DateTime capturedAt;

  final int width;
  final int height;
}

/// 一次重活的执行位置（验收 V3 的可观测判据）。
///
/// 契约 `08` §8.1.3 第 2 条：「**编码不得跑在主线程**」。Dart 侧没有
/// 「主线程」这个概念，最近的那件事是**主 isolate**——UI 与所有 Dart 代码
/// 默认都跑在它上面，重活留在那里就是掉帧。
enum CollageExecutionSite {
  /// 主 isolate（**判据不成立**）。
  mainIsolate('main-isolate'),

  /// 另起的后台 isolate（判据成立）。
  backgroundIsolate('background-isolate');

  const CollageExecutionSite(this.wire);

  final String wire;
}

/// 一次重活执行的观测记录。
///
/// 它存在的唯一理由：让「编码不在主 isolate」这件事**可断言**，
/// 而不是靠读代码相信。`isolateHash` 由**执行侧**（isolate 里）采样，
/// 与父侧采样的 `parentIsolateHash` 不同即证明真的换了 isolate。
class CollageExecution {
  const CollageExecution({
    required this.action,
    required this.site,
    required this.isolateHash,
    required this.parentIsolateHash,
    required this.elapsedMicros,
  });

  /// 哪一次重活（`CollageBuilder.build` / `CollageBuilder.encodeForModel`）。
  final String action;

  final CollageExecutionSite site;

  /// 执行侧 `Isolate.current.hashCode`。
  final int isolateHash;

  /// 发起侧 `Isolate.current.hashCode`。
  final int parentIsolateHash;

  final int elapsedMicros;

  /// 判据的可执行形式：**换过 isolate**，不是「我说我在后台跑」。
  bool get offMainIsolate =>
      site == CollageExecutionSite.backgroundIsolate &&
      isolateHash != parentIsolateHash;

  Map<String, Object?> toJson() => <String, Object?>{
    'action': action,
    'site': site.wire,
    'isolateHash': isolateHash,
    'parentIsolateHash': parentIsolateHash,
    'elapsedMicros': elapsedMicros,
    'offMainIsolate': offMainIsolate,
  };
}

/// 拼图结果。
class CollageResult {
  const CollageResult({
    required this.pngBytes,
    required this.grid,
    required this.cellWidth,
    required this.cellHeight,
    required this.totalWidth,
    required this.totalHeight,
    required this.windowStart,
    required this.windowEnd,
    required this.frameTimestamps,
    required this.ordinals,
    this.execution,
    this.modelInputBytes,
    this.encodeExecution,
  });

  /// 合成后的 PNG。
  final Uint8List pngBytes;

  final CollageGrid grid;

  /// 每格实际像素（**送模时模型看到的**）。
  final int cellWidth;
  final int cellHeight;

  final int totalWidth;
  final int totalHeight;

  /// 时间窗口（§8.3.3）：第一帧时间戳或窗口开始（取早者）。
  final DateTime windowStart;

  /// 最后一帧时间戳。
  final DateTime windowEnd;

  /// 与格数同长的时间戳数组。
  final List<DateTime> frameTimestamps;

  /// 格序号 `1..N`（与烧字一致）。
  final List<int> ordinals;

  /// 合成这一次的执行位置（V3 的证据；构造方不给时为 null）。
  ///
  /// **不在主 isolate 跑的合成会把这里填成 background**——判据不靠注释自证。
  final CollageExecution? execution;

  /// 送模 JPEG 的实际字节（合成时一并编码；未要求编码时为 null）。
  ///
  /// 与 [pngBytes] 是**两种字节**（§8.9.2）：审计要的是这一份，
  /// 因为它是真发出去的；重建 PNG 再压缩会得到不同字节。
  final Uint8List? modelInputBytes;

  /// 编码那一步的执行位置（未编码时为 null）。
  ///
  /// 与 [execution] 分开两个字段而不是合成一个布尔：合成与编码是两步，
  /// 未来可能拆成两个 isolate；一个布尔会让「只有一步搬走了」看起来像全对。
  final CollageExecution? encodeExecution;

  /// **元数据块**（§8.3.3）：图与它必须在同一条 user 消息里。
  ///
  /// 这就是「不得只发图不带时间元数据」的可执行形式：
  /// 拼图器不产出「只有图」的形态，元数据是返回值的必填字段。
  String metadataBlock() {
    final String ts = frameTimestamps
        .map((DateTime t) => _hhmmss(t))
        .join(', ');
    return '时间窗口：windowStart=${windowStart.toIso8601String()}, '
        'windowEnd=${windowEnd.toIso8601String()}\n'
        '帧时间戳：frameTimestamps=[$ts]\n'
        '格序号：#1..#${ordinals.length} 按左上到右下顺序';
  }

  static String _hhmmss(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}:'
      '${t.second.toString().padLeft(2, '0')}';
}

/// 拼图配置。
class CollageConfig {
  const CollageConfig({
    this.grid = CollageGrid.threeByTwo,
    this.targetWidth = 2048,
    this.jpegQuality = 85,
  });

  final CollageGrid grid;

  /// 整图目标宽度。
  ///
  /// **2048 是实测后的默认**（§8.3.5.1）：
  /// 3×2 @2048 宽 → 整图 2046×2998 → 每格 682×1499，实读「全部读清」。
  final int targetWidth;

  /// 送模时的 JPEG 质量（合成用无损 PNG，编码送模时才压缩）。
  final int jpegQuality;

  /// **可读性下限 W_min = 400**（§8.3.5.1 第 3 条）。
  ///
  /// > 低于 400 宽的组合不得作为默认配置。
  ///
  /// 它是 `static const` 而不是可配项：契约给的是下限，不是建议值。
  static const int minCellWidth = 400;
}

/// 重活的执行器（V3 的可注入点）。
///
/// ## 为什么要有这一层，而不是直接写 `Isolate.run(...)`
///
/// 判据原文是「**编码不在主线程**」。若代码里只有一句 `Isolate.run`，
/// 测试只能读源码相信它；而「相信」不是证据。把执行位置做成可注入的，
/// 才能让测试**同时**跑出两个结果：
///
/// - 默认执行器（[CollageExecutor]）→ `offMainIsolate == true`；
/// - 注入一个同 isolate 执行器（负例）→ `offMainIsolate == false`。
///
/// 只测前者等于没测：一个恒返回 true 的实现也能全绿。负例证明这个布尔
/// 真的来自观测，不是常量。
///
/// ## 为什么默认是 `Isolate.run` 而不是 `compute`
///
/// `compute` 来自 `package:flutter/foundation.dart`，会把 `lib/observe/`
/// 绑到 Flutter 层——而观察链路的纯逻辑部分（拼图、哈希、过滤）刻意保持
/// 纯 Dart，这样它们可以在没有 Flutter 引擎的测试里跑。
/// `Isolate.run` 是 `dart:isolate` 的原生等价物（它就是 `compute` 的底座）。
class CollageExecutor {
  const CollageExecutor();

  /// 在**另一个 isolate** 里执行 [work]，返回它的结果。
  ///
  /// 结果对象必须可跨 isolate 传递（本文件的作业只带 `Uint8List`、`int`、
  /// `bool` 与 `DateTime` 的毫秒值，全部可传）。
  Future<R> execute<R>(R Function() work) => Isolate.run(work);
}

/// 拼图器。
abstract final class CollageBuilder {
  /// 合成一张拼图。
  ///
  /// [frames] 的数量必须等于 [config.grid] 的帧数——**多给少给都抛**，
  /// 不截断也不补齐。截断会丢掉用户想看的那一帧；补齐会凭空造一帧
  /// （那是伪造证据）。
  ///
  /// **解码 → 缩放 → 合成 → PNG 编码（+ 可选 JPEG）全部在后台 isolate 里跑**
  /// （§8.1.3 第 2 条；V3）。主 isolate 只做两件廉价的事：帧数校验、结果装箱。
  ///
  /// [jpegQuality] 非空时**同一批作业里**顺带产出送模用的 JPEG：
  /// 合成完的位图还在 isolate 的内存里，就地编码省掉一次整图 PNG 的
  /// 跨 isolate 拷贝（2048×2998 的一份是 24 MB 级）。这是 V3 关心的
  /// 「别把重活搬回主 isolate」的反面：**别为了分层把重活搬两遍**。
  static Future<CollageResult> build({
    required List<CollageFrame> frames,
    required CollageConfig config,
    int? jpegQuality,
    CollageExecutor executor = const CollageExecutor(),
  }) async {
    if (frames.length != config.grid.frameCount) {
      throw ArgumentError(
        '帧数与网格不符：需要 ${config.grid.frameCount} 帧（${config.grid.wire}），'
        '实际 ${frames.length} 帧',
      );
    }

    final int parentIsolateHash = Isolate.current.hashCode;
    final Stopwatch watch = Stopwatch()..start();
    final _CollageJob job = _CollageJob(
      frameBytes: <Uint8List>[for (final CollageFrame f in frames) f.bytes],
      capturedAtMillis: <int>[
        for (final CollageFrame f in frames) f.capturedAt.millisecondsSinceEpoch,
      ],
      columns: config.grid.columns,
      rows: config.grid.rows,
      targetWidth: config.targetWidth,
      jpegQuality: jpegQuality,
    );
    final _RenderedCollage rendered = await executor.execute<_RenderedCollage>(
      () => _renderCollage(job),
    );
    watch.stop();

    // **执行位置由观测得出，不由调用方声明**：比较执行侧与发起侧的
    // isolate 身份。注入一个同 isolate 的执行器时这里必然得到 main——
    // 那正是负例要证明的事。
    final CollageExecutionSite site =
        rendered.isolateHash == parentIsolateHash
        ? CollageExecutionSite.mainIsolate
        : CollageExecutionSite.backgroundIsolate;

    final List<DateTime> timestamps = <DateTime>[
      for (final CollageFrame f in frames) f.capturedAt,
    ]..sort();

    final CollageExecution execution = CollageExecution(
      action: 'CollageBuilder.build',
      site: site,
      isolateHash: rendered.isolateHash,
      parentIsolateHash: parentIsolateHash,
      elapsedMicros: watch.elapsedMicroseconds,
    );

    return CollageResult(
      pngBytes: rendered.pngBytes,
      modelInputBytes: rendered.jpegBytes,
      grid: config.grid,
      cellWidth: rendered.cellWidth,
      cellHeight: rendered.cellHeight,
      totalWidth: rendered.totalWidth,
      totalHeight: rendered.totalHeight,
      windowStart: timestamps.first,
      windowEnd: timestamps.last,
      frameTimestamps: <DateTime>[
        for (final CollageFrame f in frames) f.capturedAt,
      ],
      ordinals: <int>[for (int i = 1; i <= frames.length; i++) i],
      execution: execution,
      encodeExecution: jpegQuality == null ? null : execution,
    );
  }

  /// 烧序号与时间（§8.3.2）。
  ///
  /// **只用 ASCII**：`#` + 数字 + `:`。中文码点会被位图字体跳过。
  ///
  /// ## 样式按实测选定（2026-11-03）
  ///
  /// 用 `deepseek-v4.1-flash`（最终要用的模型）实测同一张 3×2 拼图：
  ///
  /// | 样式 | 参数 | 准确率 |
  /// |---|---|---|
  /// | 首版 | 22px 黄字 / 黑底 | **4/6** |
  /// | **本实现** | **34px 黑字 / 白底 + 描边** | **6/6** |
  /// | 备选 | 36px 白字 / 顶部黑带 | 6/6 |
  ///
  /// 首版的误差全在**秒位**（`:00` 读成 `:01`/`:04`/`:06`）——
  /// 字号太小导致的 OCR 级误读。
  ///
  /// **为什么不用「顶部黑带」那种**：它会遮住截图顶部（状态栏、标题栏），
  /// 而那些正是理解「在用什么 App」的关键信息。本样式只覆盖左上角一小块。
  ///
  /// 可见性是 `public` 而非私有：合成已经搬进另一个 isolate 里的顶层函数
  /// （[_renderCollage]），私有成员在那里不可达。它仍只服务本文件。
  static void burnLabel(
    img.Image canvas, {
    required int ordinal,
    required DateTime at,
    required int x,
    required int y,
  }) {
    final String text =
        '#$ordinal '
        '${at.hour.toString().padLeft(2, '0')}:'
        '${at.minute.toString().padLeft(2, '0')}:'
        '${at.second.toString().padLeft(2, '0')}';

    // 白底 + 黑字 + 3px 黑框。
    //
    // ## 这些参数是逐项对出来的（2026-11-03，`deepseek-v4.1-flash`）
    //
    // 初版用「黄字 + 黑底 + 22px 字」→ 4/6；
    // 改成「白底 + 黑字 + 贴边」→ 3/6（秒位一律归一化成 `:00`）；
    // 本版（与一次 6/6 的对照实现逐像素对齐）→ **6/6**。
    //
    // **关键不是颜色也不是字号，而是「盒子相对图像边缘的偏移」**：
    // 贴边（-4）时模型把边框读成数字的一部分。这里从 `(x, y)` 起画，
    // 配合调用点传入的 `+8` 偏移，确保盒子距边缘 ≥8px。
    const int charW = 15;
    final int boxW = text.length * charW + 16;
    const int boxH = 36;

    img.fillRect(
      canvas,
      x1: x,
      y1: y,
      x2: x + boxW,
      y2: y + boxH,
      color: img.ColorRgb8(255, 255, 255),
    );
    img.drawRect(
      canvas,
      x1: x,
      y1: y,
      x2: x + boxW,
      y2: y + boxH,
      color: img.ColorRgb8(0, 0, 0),
      thickness: 3,
    );
    img.drawString(
      canvas,
      text,
      font: img.arial24,
      x: x + 6,
      y: y + 6,
      color: img.ColorRgb8(0, 0, 0),
    );
  }


  /// 校验网格几何是否满足可读性下限（§8.3.5.1；V14）。
  ///
  /// **低于 [CollageConfig.minCellWidth] 的组合不得作默认**。
  static bool meetsReadabilityFloor(CollageConfig config, {int? frameAspectWidth, int? frameAspectHeight}) {
    final int cellWidth = config.targetWidth ~/ config.grid.columns;
    return cellWidth >= CollageConfig.minCellWidth;
  }

  /// 同 isolate 的同步编码（**只为参照与纯函数测试保留**）。
  ///
  /// 生产路径**不得**用它：它是「编码在主 isolate」的形态，正是 V3 要否定的。
  /// 保留它的理由只有一个——给 `build(jpegQuality:)` 的产出做一份
  /// 不依赖 isolate 的对照，用来证明「换 isolate 不改变字节」。
  static Uint8List encodeForModel(
    CollageResult collage, {
    required int jpegQuality,
  }) {
    final img.Image? im = img.decodePng(collage.pngBytes);
    if (im == null) {
      throw StateError('拼图 PNG 解码失败');
    }
    return Uint8List.fromList(img.encodeJpg(im, quality: jpegQuality));
  }
}

/// 后台 isolate 里的一次渲染结果（**可跨 isolate 传递**）。
///
/// 不用 `img.Image` 跨界：那是带大量内部缓冲的可变对象，
/// 跨 isolate 复制它的收益为零、成本极高。只回字节与几何。
class _RenderedCollage {
  const _RenderedCollage({
    required this.pngBytes,
    required this.cellWidth,
    required this.cellHeight,
    required this.totalWidth,
    required this.totalHeight,
    required this.isolateHash,
    this.jpegBytes,
  });

  final Uint8List pngBytes;
  final int cellWidth;
  final int cellHeight;
  final int totalWidth;
  final int totalHeight;

  /// 送模 JPEG（合成作业里一并产出；未要求时为 null）。
  final Uint8List? jpegBytes;

  /// **执行侧**采样的 isolate 身份（判据本体）。
  final int isolateHash;
}

/// 拼图的作业参数（可跨 isolate 传递）。
class _CollageJob {
  const _CollageJob({
    required this.frameBytes,
    required this.capturedAtMillis,
    required this.columns,
    required this.rows,
    required this.targetWidth,
    this.jpegQuality,
  });

  final List<Uint8List> frameBytes;
  final List<int> capturedAtMillis;
  final int columns;
  final int rows;
  final int targetWidth;

  /// 非空时同批产出 JPEG（省一次整图跨 isolate 拷贝）。
  final int? jpegQuality;
}

/// 在**当前 isolate** 里执行一次完整合成（解码 → 缩放 → 合成 → PNG）。
///
/// 顶层函数：`Isolate.run` 的闭包会在新 isolate 里重新解析它引用的符号，
/// 所以这里不捕获任何实例状态，一切经 [_CollageJob] 传入。
_RenderedCollage _renderCollage(_CollageJob job) {
  // 解码全部帧。
  final List<img.Image> decoded = <img.Image>[];
  for (int i = 0; i < job.frameBytes.length; i++) {
    final img.Image? im = img.decodeImage(job.frameBytes[i]);
    if (im == null) {
      throw ArgumentError('无法解码帧（index=$i）');
    }
    decoded.add(im);
  }

  // 几何计算（§8.3.5：每格高度 = 整图高度 / 行数；整图高度由目标宽与
  // 单帧长宽比决定）。这里按「统一缩放到同一格尺寸」处理——
  // 各帧分辨率可能不同（旋转、不同 App），统一后网格才对齐。
  final int columns = job.columns;
  final int rows = job.rows;
  final int cellTargetWidth = job.targetWidth ~/ columns;

  // 用第一帧的长宽比定格子高度。
  final double aspect = decoded.first.height / decoded.first.width;
  final int cellTargetHeight = (cellTargetWidth * aspect).round();

  // 缩放每帧到格子尺寸。
  final List<img.Image> cells = <img.Image>[
    for (final img.Image im in decoded)
      img.copyResize(
        im,
        width: cellTargetWidth,
        height: cellTargetHeight,
        interpolation: img.Interpolation.average,
      ),
  ];

  final int totalWidth = cellTargetWidth * columns;
  final int totalHeight = cellTargetHeight * rows;

  final img.Image canvas = img.Image(
    width: totalWidth,
    height: totalHeight,
    numChannels: 3,
  );
  img.fill(canvas, color: img.ColorRgb8(0, 0, 0));

  for (int i = 0; i < cells.length; i++) {
    final int col = i % columns;
    final int row = i ~/ columns;
    img.compositeImage(
      canvas,
      cells[i],
      dstX: col * cellTargetWidth,
      dstY: row * cellTargetHeight,
    );
    // §8.3.2：每格左上角烧 `<序号> <HH:MM:SS>`。
    CollageBuilder.burnLabel(
      canvas,
      ordinal: i + 1,
      at: DateTime.fromMillisecondsSinceEpoch(job.capturedAtMillis[i]),
      x: col * cellTargetWidth + 8,
      y: row * cellTargetHeight + 8,
    );
  }

  final Uint8List png = Uint8List.fromList(img.encodePng(canvas));

  return _RenderedCollage(
    pngBytes: png,
    jpegBytes: job.jpegQuality == null
        ? null
        : Uint8List.fromList(img.encodeJpg(canvas, quality: job.jpegQuality!)),
    cellWidth: cellTargetWidth,
    cellHeight: cellTargetHeight,
    totalWidth: totalWidth,
    totalHeight: totalHeight,
    isolateHash: Isolate.current.hashCode,
  );
}

/// 分辨率几何计算（§8.3.5 的推理链）。
///
/// 单独抽出来是因为它是**可复算的事实**，不是实现细节：
/// 契约表里 2160/3200/2048/1382/461/1296 六个数字都能用它验算。
abstract final class CollageGeometry {
  /// 给定单帧尺寸与网格，算整图与每格的实际像素。
  ///
  /// [modelHeightLimit] 是模型侧的高度上限（2048）。
  /// 返回 `(总宽, 总高, 每格宽, 每格高)`，已按上限缩放。
  static ({int totalWidth, int totalHeight, int cellWidth, int cellHeight})
      compute({
        required int frameWidth,
        required int frameHeight,
        required CollageGrid grid,
        required int modelHeightLimit,
      }) {
    final int rawTotalWidth = frameWidth * grid.columns;
    final int rawTotalHeight = frameHeight * grid.rows;

    // 长宽比 < 1（竖屏帧横排）时**高度是约束边**（§8.3.5）。
    final bool heightConstrained = rawTotalHeight > modelHeightLimit;
    final double scale = heightConstrained
        ? modelHeightLimit / rawTotalHeight
        : 1.0;

    final int totalWidth = (rawTotalWidth * scale).round();
    final int totalHeight = (rawTotalHeight * scale).round();
    // 每格高度只由「模型上限 / 行数」决定，与列数无关。
    final int cellHeight = totalHeight ~/ grid.rows;
    final int cellWidth = (cellHeight * (frameWidth / frameHeight)).round();

    return (
      totalWidth: totalWidth,
      totalHeight: totalHeight,
      cellWidth: cellWidth,
      cellHeight: cellHeight,
    );
  }
}
