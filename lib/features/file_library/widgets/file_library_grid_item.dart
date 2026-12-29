import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../business/file_library_item.dart';
import '../../../business/file_library_type_icon.dart';

import 'package:dshpartner/core/theme/partner_token_colors.dart';
import 'package:dshpartner/core/extensions/context_extension.dart';
import 'package:dshpartner/core/theme/file_library_card_tokens.dart';
import 'package:dshpartner/core/theme/semantic_colors.dart';
import 'package:dshpartner/core/theme/partner_theme.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';
import 'package:dshpartner/services/file_library/file_storage_service.dart';
import 'package:dshpartner/services/file_library/image_edge_trimmer.dart';
import 'package:dshpartner/services/file_library/original_image_cache.dart';
import 'package:dshpartner/core/logging/app_logger.dart';

import 'package:dshpartner/core/theme/app_icon_size.dart';
import 'package:dshpartner/core/theme/folio_tokens.dart';
import 'package:dshpartner/core/theme/app_spacing.dart';

enum _ThumbOutcome { preview, unavailable, invalid }

/// 缩略图内容区信息（裁剪黑边后的实际比例与内容矩形）。
class _ThumbInfo {
  final _ThumbOutcome outcome;
  final double aspect;
  final ui.Rect? contentRect;
  final int imageWidth;
  final int imageHeight;
  final Uint8List? bytes;

  const _ThumbInfo.preview({
    required this.aspect,
    this.contentRect,
    required this.imageWidth,
    required this.imageHeight,
    required Uint8List this.bytes,
  }) : outcome = _ThumbOutcome.preview;

  const _ThumbInfo.fallback(this.outcome)
    : aspect = FileLibraryCardTokens.thumbAspectFallback,
      contentRect = null,
      imageWidth = 0,
      imageHeight = 0,
      bytes = null;
}

class FileLibraryGridItem extends StatefulWidget {
  final FileLibraryItem data;

  /// 原图磁盘缓存（**由页面注入**：本工程不引 riverpod，服务实例由持有者给）。
  final OriginalImageCache cache;

  /// 热层文件存储（同上）。
  final FileStorageService storage;

  const FileLibraryGridItem({
    super.key,
    required this.data,
    required this.cache,
    required this.storage,
  });

  @override
  State<FileLibraryGridItem> createState() => _FileLibraryGridItemState();
}

class _FileLibraryGridItemState extends State<FileLibraryGridItem> {
  static const double _badgeLineHeight = 1.2;
  Future<_ThumbInfo>? _thumbFuture;
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      _thumbFuture = _decodeThumbInfo(context, widget.data);
    }
  }

  @override
  void didUpdateWidget(FileLibraryGridItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    final blobChanged = !listEquals(
      oldWidget.data.thumbnailBlob,
      widget.data.thumbnailBlob,
    );
    if (oldWidget.data.archiveStatus != widget.data.archiveStatus ||
        blobChanged ||
        oldWidget.data.originalFileUri != widget.data.originalFileUri ||
        oldWidget.data.fileType != widget.data.fileType) {
      _thumbFuture = _decodeThumbInfo(context, widget.data);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tags = _parseTags(widget.data.aiTags);
    final moduleColor = SemanticColors.categoryColor(7, context.isDarkMode);

    final caption = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: FileLibraryCardTokens.cardPaddingV,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildTitle(context),
          if (tags.isNotEmpty) ...[
            const SizedBox(height: FileLibraryCardTokens.titlePillGap),
            _buildTagPills(context, tags, moduleColor),
          ],
          const SizedBox(height: FileLibraryCardTokens.pillMetaGap),
          _buildMetaRow(context),
        ],
      ),
    );
    return Semantics(
      label:
          '${widget.data.title}，${_formatFileType(widget.data.fileType)}，${tags.join('，')}',
      child: LayoutBuilder(
        builder: (context, box) {
          final cover = _buildThumb(context, moduleColor);
          // 单栏与宽幅格采用左图右文，不让单个 A4 缩略图挤满整个小屏。
          if (box.maxWidth >= FolioTokens.folioWidth * 5) {
            return Row(
              children: [
                SizedBox(width: box.maxWidth * .36, child: cover),
                const SizedBox(width: AppSpacing.sm),
                Expanded(child: caption),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [cover, caption],
          );
        },
      ),
    );
  }

  Widget _buildThumb(BuildContext context, Color moduleColor) {
    return FutureBuilder<_ThumbInfo>(
      future: _thumbFuture,
      builder: (context, snap) {
        final info = snap.data;
        // FutureBuilder 在新一次读取期间可能带着上一次结果。只有本次确认无法
        // 预览才收小，不提前把尚在读取或解码的图片/PDF 当作无预览。
        final compact =
            snap.connectionState == ConnectionState.done &&
            info != null &&
            info.outcome != _ThumbOutcome.preview;
        final alignment = info == null
            ? Alignment.center
            : _contentAlignment(info);
        final archived = widget.data.archiveStatus == 'cold';
        final pdf = widget.data.fileType == 'pdf';
        final media = _buildThumbContent(
          context,
          moduleColor,
          alignment,
          info?.bytes,
          compact: compact,
        );
        final aspect = compact
            ? FileLibraryCardTokens.thumbAspectMax
            : info?.aspect ?? FileLibraryCardTokens.thumbAspectFallback;
        return Stack(
          fit: StackFit.passthrough,
          children: [
            ClipSmoothRect(
              borderRadius: BorderRadius.circular(context.shape.listItemRadius),
              child: compact && (archived || pdf)
                  ? _compactBadgedMedia(context, media)
                  : AspectRatio(aspectRatio: aspect, child: media),
            ),
            if (archived)
              Positioned(
                top: AppSpacing.s1_5,
                left: AppSpacing.s1_5,
                child: _buildBadge(
                  context,
                  label: '已归档',
                  color: SemanticColors.warningOf(context),
                ),
              ),
            if (pdf)
              Positioned(
                bottom: AppSpacing.s1_5,
                right: AppSpacing.s1_5,
                child: _buildBadge(
                  context,
                  label: 'PDF',
                  color: context.tokenColors.textPrimary,
                ),
              ),
          ],
        );
      },
    );
  }

  /// 两个角标各在一端。只在紧凑占位不够高时撑开，留出实际字号的一行、
  /// 角标内外距，以及中心图标与角标之间一档细距。
  Widget _compactBadgedMedia(BuildContext context, Widget media) {
    final scaledLine =
        MediaQuery.textScalerOf(context)
            .scale(FileLibraryCardTokens.badgeFontSize) *
        _badgeLineHeight;
    final badgeReserve =
        AppSpacing.s1_5 +
        2 * FileLibraryCardTokens.badgePaddingV +
        scaledLine +
        AppSpacing.hairline;
    final minHeight = AppIconSize.xxl + 2 * badgeReserve;
    return LayoutBuilder(
      builder: (_, constraints) {
        const normalAspect = FileLibraryCardTokens.thumbAspectMax;
        final width = constraints.maxWidth;
        final aspect = width.isFinite && width > 0
            ? math.min(normalAspect, width / minHeight)
            : normalAspect;
        return AspectRatio(aspectRatio: aspect, child: media);
      },
    );
  }

  Alignment _contentAlignment(_ThumbInfo info) {
    final rect = info.contentRect;
    if (rect == null || info.imageWidth == 0 || info.imageHeight == 0) {
      return Alignment.center;
    }
    // 根据内容矩形中心调整图片对齐，把黑边推出可视区。
    return Alignment(
      ((rect.center.dx / info.imageWidth - 0.5) * 2).clamp(-1.0, 1.0),
      ((rect.center.dy / info.imageHeight - 0.5) * 2).clamp(-1.0, 1.0),
    );
  }

  Widget _buildThumbContent(
    BuildContext context,
    Color moduleColor,
    Alignment alignment,
    Uint8List? bytes, {
    required bool compact,
  }) {
    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(
        bytes,
        width: double.infinity,
        alignment: alignment,
        fit: BoxFit.cover,
        cacheWidth: 400,
        errorBuilder: (_, _, _) => _buildPlaceholder(context, moduleColor),
      );
    }
    return _buildPlaceholder(context, moduleColor, compact: compact);
  }

  /// 没有真实缩略图时的占位块。
  ///
  /// 图标走全应用唯一映射（契约 §8.12f.1），不再用 Material 实心图标；
  /// 颜色用强调色而不是分类色（契约 §8.12f.2）——同一个文件在列表页与详情页
  /// 必须是同一个颜色，分类色属于「资料库」这个模块，不属于文件本身。
  /// 底色用 `surfaceSunken`，让图标自己承载类型语义，不靠底色区分类型。
  Widget _buildPlaceholder(
    BuildContext context,
    Color moduleColor, {
    bool compact = false,
  }) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Container(
      color: tokens.surfaceSunken,
      child: Center(
        child: Icon(
          fileLibraryTypeIcon(widget.data.fileType),
          size: compact ? AppIconSize.xxl : PartnerTheme.sizeEmptyIcon,
          color: tokens.primaryText,
        ),
      ),
    );
  }

  Widget _buildTitle(BuildContext context) {
    return Text(
      widget.data.title,
      maxLines: FileLibraryCardTokens.titleMaxLines,
      overflow: TextOverflow.ellipsis,
      style: context.textTheme.titleSmall?.copyWith(
        color: context.tokenColors.textPrimary,
        fontSize: FileLibraryCardTokens.titleFontSize,
        height: FileLibraryCardTokens.titleLineHeight,
        fontWeight: FontWeight.w600,
      ),
    );
  }

  Widget _buildTagPills(
    BuildContext context,
    List<String> tags,
    Color moduleColor,
  ) {
    return _SingleRowTagPills(
      tags: tags,
      moduleColor: moduleColor,
      spacing: FileLibraryCardTokens.pillSpacing,
      runSpacing: FileLibraryCardTokens.pillRunSpacing,
    );
  }

  Widget _buildMetaRow(BuildContext context) {
    final metaStyle = FolioTokens.caption(context.tokenColors);
    return Wrap(
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.half,
      children: [
        Text(_formatFileType(widget.data.fileType), style: metaStyle),
        Text(_formatSize(widget.data.originalFileSize), style: metaStyle),
        Text(_mmdd(widget.data.createdAt), style: metaStyle),
      ],
    );
  }

  Widget _buildBadge(
    BuildContext context, {
    required String label,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: FileLibraryCardTokens.badgePaddingH,
        vertical: FileLibraryCardTokens.badgePaddingV,
      ),
      decoration: smoothDecoration(
        color: context.tokenColors.surfaceBase,
        borderRadius: BorderRadius.circular(context.shape.radiusSm),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: FileLibraryCardTokens.badgeFontSize,
          height: _badgeLineHeight,
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  static List<String> _parseTags(String aiTags) {
    if (aiTags.isEmpty) return const <String>[];
    try {
      final decoded = jsonDecode(aiTags);
      if (decoded is List) return decoded.map((e) => e.toString()).toList();
    } catch (_) {}
    return const <String>[];
  }

  static String _formatFileType(String type) {
    switch (type.toLowerCase()) {
      case 'pdf':
        return '文档';
      case 'image':
        return '图片';
      case 'html':
        return '网页';
      // **`other` 是表 CHECK 的第四值**（`file_library_entries_v2` 的
      // `file_type IN ('pdf','image','html','other')`）。迁入的旧实现让它落到
      // `default` 分支、把 wire 值原样印在卡片元信息行上——用户看到的是
      // 英文 `other`。这是源码级迁移带过来的一处**事实陈述错误**（不是配色
      // 或排版的风格差异），已在此修正；其余分支与旧实现逐字一致。
      // 2026-11-04 设备实测抓到（截图 `C:\Projects\temp\lib_list3.png`）。
      case 'other':
        return '文件';
      default:
        return type;
    }
  }

  static String _formatSize(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  Future<_ThumbInfo> _decodeThumbInfo(
    BuildContext context,
    FileLibraryItem d,
  ) async {
    Uint8List? imageBytes;
    bool skipEdgeTrim = false;

    // 优先读 thumbnailBlob（PDF录入生成 / 冷层归档生成），不区分热层冷层
    if (d.thumbnailBlob != null && d.thumbnailBlob!.isNotEmpty) {
      imageBytes = d.thumbnailBlob; // 不拷贝，只读场景
      skipEdgeTrim = (d.fileType == 'pdf'); // PDF BLOB 已裁剪过
    } else if (d.fileType == 'image') {
      // 热层图片：走 OriginalImageCache + ImageProcessor(trim:true) 单次处理
      // ImageProcessor 在 isolate 内 decode → trim → resize → encode，根治黑边
      // 失败时 getOrLoad 回退返回原字节（skipEdgeTrim 仍 true，黑边可接受）
      final processed = await _loadOriginalWithCache(
        context,
        d.originalFileUri,
        400,
        trim: true,
      );
      if (processed != null) {
        imageBytes = processed;
        skipEdgeTrim = true;
      }
    }

    if (imageBytes == null) {
      return const _ThumbInfo.fallback(_ThumbOutcome.unavailable);
    }

    ui.Image? image;
    try {
      image = await decodeImageFromList(imageBytes);
      final fullAspect = image.width / image.height;
      // 仅对热层图片做黑边检测；PDF BLOB 已裁剪
      final contentRect = skipEdgeTrim
          ? null
          : await ImageEdgeTrimmer.detectContentRect(image);
      final contentAspect =
          (contentRect != null &&
              contentRect.width > 0 &&
              contentRect.height > 0)
          ? contentRect.width / contentRect.height
          : fullAspect;
      final a = contentAspect.isFinite && contentAspect > 0
          ? contentAspect.clamp(
              FileLibraryCardTokens.thumbAspectMin,
              FileLibraryCardTokens.thumbAspectMax,
            )
          : FileLibraryCardTokens.thumbAspectFallback;
      return _ThumbInfo.preview(
        aspect: a,
        contentRect: contentRect,
        imageWidth: image.width,
        imageHeight: image.height,
        bytes: imageBytes,
      );
    } catch (e) {
      AppLogger.instance.w(
        '[FileLibraryGridItem] 缩略图解码失败 id=${d.id}: $e',
        tag: LogTag.ui,
      );
      return const _ThumbInfo.fallback(_ThumbOutcome.invalid);
    } finally {
      image?.dispose();
    }
  }

  /// 通过 OriginalImageCache 加载原图降采样字节（可选 trim）。
  /// 无 ProviderScope（测试环境）时返回 null。
  /// 等待 FutureProvider 就绪后再加载（修复冷启动时 provider 未就绪导致缩略图不显示）。
  Future<Uint8List?> _loadOriginalWithCache(
    BuildContext context,
    String uri,
    int targetWidth, {
    bool trim = false,
  }) async {
    // **服务实例由 widget 注入**（本工程不引 riverpod）。
    //
    // 旧实现在这里 ProviderScope.containerOf 拿两个 FutureProvider，还专门处理
    // 「测试环境没有 ProviderScope」——那是 riverpod 特有的生命周期问题。
    // 改成注入后这个分支自然消失：拿不到服务就不该构造这个 widget。
    try {
      return await widget.cache.getOrLoad(
        uri,
        loader: (u) async {
          try {
            return await widget.storage.readHotFile(u);
          } catch (e) {
            AppLogger.instance.w(
              '[FileLibraryGridItem] readHotFile 失败 uri=$u: $e',
              tag: LogTag.file,
            );
            return null;
          }
        },
        targetWidth: targetWidth,
        trim: trim,
      );
    } on StateError catch (e) {
      if (e.message.contains('No ProviderScope found')) {
        return null;
      }
      AppLogger.instance.w(
        '[FileLibraryGridItem] _loadOriginalWithCache 失败 uri=$uri: $e',
        tag: LogTag.ui,
      );
      return null;
    } catch (e) {
      AppLogger.instance.w(
        '[FileLibraryGridItem] _loadOriginalWithCache 失败 uri=$uri: $e',
        tag: LogTag.ui,
      );
      return null;
    }
  }
}

/// 单行自适应标签药丸：先按可用宽度量算能容纳多少个标签，
/// 一行放得下则全部展示；放不下则显示前若干个 + "+N" 折叠药丸。
class _SingleRowTagPills extends StatelessWidget {
  final List<String> tags;
  final Color moduleColor;
  final double spacing;
  final double runSpacing;

  const _SingleRowTagPills({
    required this.tags,
    required this.moduleColor,
    required this.spacing,
    required this.runSpacing,
  });

  static final Map<String, double> _widthCache = {};

  @override
  Widget build(BuildContext context) {
    if (tags.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScaler = MediaQuery.textScalerOf(context);
        final pillWidths = tags
            .map((t) => _measurePillWidth(t, textScaler))
            .toList();

        double used = 0;
        int fitCount = 0;
        for (int i = 0; i < tags.length; i++) {
          final w = pillWidths[i] + (i > 0 ? spacing : 0);
          if (used + w > constraints.maxWidth) break;
          used += w;
          fitCount++;
        }

        if (fitCount == tags.length) {
          return Wrap(
            spacing: spacing,
            runSpacing: runSpacing,
            children: tags.map((t) => _pill(context, t, moduleColor)).toList(),
          );
        }

        int remaining = tags.length - fitCount;
        while (fitCount > 0) {
          final plusW = _measurePillWidth('+$remaining', textScaler) + spacing;
          final lastW = pillWidths[fitCount - 1] + spacing;
          if (used - lastW + plusW <= constraints.maxWidth) break;
          used -= lastW;
          fitCount--;
          remaining = tags.length - fitCount;
        }

        return Wrap(
          spacing: spacing,
          runSpacing: runSpacing,
          children: [
            ...tags.take(fitCount).map((t) => _pill(context, t, moduleColor)),
            _pill(
              context,
              '+$remaining',
              SemanticColors.textTertiaryOf(context),
            ),
          ],
        );
      },
    );
  }

  /// 卡片角标/标签的字号下限。
  ///
  /// 令牌本体 `FileLibraryCardTokens.pillFontSize` 是 9sp：那是按卡片缩略图
  /// 里的装饰性小标签定的，中文在这个字号下笔画糊成一团，只能靠对比度猜。
  /// 令牌是共享的、不在本波白名单内，所以下限只在本文件的调用点抬，令牌
  /// 本体一字节不动。测量宽度的 TextPainter 必须用同一字号，否则算出的
  /// 宽度装不下实际渲染的文字。
  static const double _kPillMinFontSize = 11;

  static double get _pillFontSize =>
      math.max(FileLibraryCardTokens.pillFontSize, _kPillMinFontSize);

  static Widget _pill(BuildContext context, String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: FileLibraryCardTokens.pillPaddingH,
        vertical: FileLibraryCardTokens.pillPaddingV,
      ),
      decoration: smoothDecoration(
        color: color.withValues(alpha: PartnerTheme.opacityTint),
        borderRadius: BorderRadius.circular(context.shape.radiusSm),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: _pillFontSize,
          color: color,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
      ),
    );
  }

  double _measurePillWidth(String text, TextScaler textScaler) {
    final cacheKey = '$text@$_pillFontSize@${textScaler.scale(1.0)}';
    return _widthCache.putIfAbsent(cacheKey, () {
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: _pillFontSize,
            fontWeight: FontWeight.w600,
            height: 1.2,
          ),
        ),
        textScaler: textScaler,
        textDirection: ui.TextDirection.ltr,
      )..layout();
      final width = painter.width + FileLibraryCardTokens.pillPaddingH * 2;
      painter.dispose();
      return width;
    });
  }
}

/// 日期短格式（`MM-dd`）。**不引 intl**：本工程只用到这一种格式，
/// 为一个 `DateFormat` 拖一个国际化库不值得。
String _mmdd(DateTime t) =>
    '${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
