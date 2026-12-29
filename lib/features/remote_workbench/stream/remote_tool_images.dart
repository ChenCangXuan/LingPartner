/// 入口 #2：工具读图内联原比例缩略图 + 折叠工具组右侧迷你缩略图条 `RemoteToolImageStrip`
/// + 全屏左右滑动图片画廊 `RemoteToolImageGalleryPage`。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/smooth_corner.dart';
import '../models/remote_diff_models.dart';
import '../models/remote_file_preview_request.dart';
import '../models/remote_turn_artifacts.dart';
import 'remote_tool_image_gallery_page.dart';

export 'remote_tool_image_gallery_page.dart' show RemoteToolImageGalleryPage;

const Set<String> _kImageExts = <String>{
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'heic',
  'heif',
  'svg',
};

bool _isImagePath(String path) {
  final int dot = path.lastIndexOf('.');
  if (dot < 0 || dot + 1 >= path.length) return false;
  return _kImageExts.contains(path.substring(dot + 1).toLowerCase());
}

/// 成功工具步携带的一张权威图片引用：优先 `resultParts` 中的 [ImageAttachment]，
/// 其次兼容仅传路径的 `read_image` / 图片读取工具。
@immutable
class RemoteToolImageRef {
  const RemoteToolImageRef.attachment(
    ImageAttachment this.attachment, {
    required this.label,
  }) : workspacePath = null;

  const RemoteToolImageRef.workspacePath(
    String this.workspacePath, {
    required this.label,
  }) : attachment = null;

  final ImageAttachment? attachment;
  final String? workspacePath;
  final String label;

  String get dedupeKey =>
      attachment != null ? 'a:${attachment!.attachmentId}' : 'p:$workspacePath';
}

/// 穿透工具列表提取全部成功工具携带的图片引用（去重保序）。
List<RemoteToolImageRef> collectRemoteToolImageRefs(
  Iterable<ToolChatItem> tools, {
  String? cwd,
}) {
  final List<RemoteToolImageRef> refs = <RemoteToolImageRef>[];
  final Set<String> seen = <String>{};
  for (final ToolChatItem tool in tools) {
    if (tool.status != ToolStatus.succeeded) continue;
    bool foundAttachment = false;
    for (final Part part in tool.resultParts) {
      if (part is! ImagePart) continue;
      final ImageAttachment att = part.attachment;
      if (att.attachmentId.isEmpty) continue;
      foundAttachment = true;
      final RemoteToolImageRef ref = RemoteToolImageRef.attachment(
        att,
        label: att.name?.trim().isNotEmpty == true ? att.name!.trim() : '图片',
      );
      if (seen.add(ref.dedupeKey)) refs.add(ref);
    }
    if (!foundAttachment) {
      final String lowerName = tool.name.toLowerCase();
      final bool isReadImage =
          lowerName == 'read_image' ||
          lowerName == 'view_image' ||
          lowerName == 'read_file' ||
          lowerName == 'read';
      if (isReadImage) {
        final String? targetPath = extractRemoteToolTargetPath(
          arguments: tool.arguments,
          meta: tool.meta,
          cwd: cwd,
        );
        if (targetPath != null &&
            (lowerName == 'read_image' ||
                lowerName == 'view_image' ||
                _isImagePath(targetPath))) {
          final RemoteToolImageRef ref = RemoteToolImageRef.workspacePath(
            targetPath,
            label: remoteArtifactBaseName(targetPath),
          );
          if (seen.add(ref.dedupeKey)) refs.add(ref);
        }
      }
    }
  }
  return refs;
}

/// 判断某工具项是否为读图工具（应在行下内联呈现原比例缩略图）。
bool isRemoteReadImageTool(ToolChatItem item) {
  final String lower = item.name.toLowerCase();
  if (lower == 'read_image' || lower == 'view_image') return true;
  if (item.resultParts.any((Part p) => p is ImagePart)) return true;
  return false;
}

/// 打开工具图片画廊：优先复用共享 [RemoteOpenFilePreview]（传 `galleryPaths` + `initialGalleryIndex`），
/// 含内存附件或未注入外部预览器时直接打开内置全屏左右滑画廊 [RemoteToolImageGalleryPage]。
void openRemoteToolImageGallery(
  BuildContext context, {
  required String sessionId,
  required List<RemoteToolImageRef> images,
  required int initialIndex,
  String hostId = '',
  int turn = 0,
  Future<Uint8List?> Function(ImageAttachment image)? imageLoader,
  RemoteOpenFilePreview? onOpenFilePreview,
}) {
  if (images.isEmpty) return;
  final int safeIndex = initialIndex.clamp(0, images.length - 1);
  final RemoteOpenFilePreview? opener =
      onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
  final List<String> workspacePaths = <String>[
    for (final RemoteToolImageRef ref in images)
      if (ref.workspacePath != null && ref.workspacePath!.isNotEmpty)
        ref.workspacePath!,
  ];
  if (opener != null && workspacePaths.length == images.length) {
    final String primary = workspacePaths[safeIndex];
    unawaited(
      opener(
        context,
        RemoteFilePreviewRequest(
          sessionId: sessionId,
          hostId: hostId,
          path: primary,
          displayName: images[safeIndex].label,
          label: images[safeIndex].label,
          mimeType: remoteArtifactMimeOf(primary),
          turn: turn,
          galleryPaths: workspacePaths,
          initialGalleryIndex: safeIndex,
        ),
      ),
    );
    return;
  }
  unawaited(
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => RemoteToolImageGalleryPage(
          images: images,
          initialIndex: safeIndex,
          imageLoader: imageLoader,
          onOpenWorkspacePath: opener == null
              ? null
              : (BuildContext ctx, String path, String label) => opener(
                  ctx,
                  RemoteFilePreviewRequest(
                    sessionId: sessionId,
                    hostId: hostId,
                    path: path,
                    displayName: label,
                    label: label,
                    mimeType: remoteArtifactMimeOf(path),
                    turn: turn,
                    galleryPaths: workspacePaths,
                    initialGalleryIndex: workspacePaths.indexOf(path).clamp(
                      0,
                      math.max(0, workspacePaths.length - 1),
                    ),
                  ),
                ),
        ),
      ),
    ),
  );
}

/// `read_image` 工具行下方的原比例内联缩略图（高度上限 240dp，不加灰底信箱留白）。
class RemoteInlineToolImage extends StatefulWidget {
  const RemoteInlineToolImage({
    super.key,
    required this.sessionId,
    required this.images,
    this.hostId = '',
    this.turn = 0,
    this.imageLoader,
    this.onOpenFilePreview,
  });

  static const double maxInlineHeight = 240;
  static const double defaultTileSize = 140;

  final String sessionId;
  final String hostId;
  final int turn;
  final List<RemoteToolImageRef> images;
  final Future<Uint8List?> Function(ImageAttachment image)? imageLoader;
  final RemoteOpenFilePreview? onOpenFilePreview;

  @override
  State<RemoteInlineToolImage> createState() => _RemoteInlineToolImageState();
}

class _RemoteInlineToolImageState extends State<RemoteInlineToolImage> {
  final Map<String, Uint8List?> _loaded = <String, Uint8List?>{};

  @override
  void initState() {
    super.initState();
    _fetchAll();
  }

  @override
  void didUpdateWidget(RemoteInlineToolImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.images != widget.images ||
        oldWidget.imageLoader != widget.imageLoader) {
      _fetchAll();
    }
  }

  void _fetchAll() {
    final Future<Uint8List?> Function(ImageAttachment)? loader =
        widget.imageLoader;
    if (loader == null) return;
    for (final RemoteToolImageRef ref in widget.images) {
      final ImageAttachment? att = ref.attachment;
      if (att == null || _loaded.containsKey(ref.dedupeKey)) continue;
      unawaited(
        loader(att).then((Uint8List? bytes) {
          if (!mounted) return;
          setState(() => _loaded[ref.dedupeKey] = bytes);
        }).catchError((Object _) {
          if (!mounted) return;
          setState(() => _loaded[ref.dedupeKey] = null);
        }),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.images.isEmpty) return const SizedBox.shrink();
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteToolImageRef primary = widget.images.first;
    final Uint8List? bytes = _loaded[primary.dedupeKey];
    final int? wHint = primary.attachment?.width;
    final int? hHint = primary.attachment?.height;
    final double? aspect =
        (wHint != null && hHint != null && wHint > 0 && hHint > 0)
            ? wHint / hHint
            : null;

    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final double maxW = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : 280;
          double targetW = RemoteInlineToolImage.defaultTileSize;
          double targetH = RemoteInlineToolImage.defaultTileSize;
          if (aspect != null) {
            targetH = math.min(
              RemoteInlineToolImage.maxInlineHeight,
              maxW / aspect,
            );
            targetW = math.min(maxW, targetH * aspect);
          }
          return Align(
            alignment: AlignmentDirectional.centerStart,
            child: Semantics(
              button: true,
              label: '预览图片 ${primary.label}',
              child: GestureDetector(
                key: ValueKey<String>('remote.tool.inline_image.${primary.dedupeKey}'),
                onTap: () => openRemoteToolImageGallery(
                  context,
                  sessionId: widget.sessionId,
                  hostId: widget.hostId,
                  turn: widget.turn,
                  images: widget.images,
                  initialIndex: 0,
                  imageLoader: widget.imageLoader,
                  onOpenFilePreview: widget.onOpenFilePreview,
                ),
                child: ClipSmoothRect(
                  borderRadius: BorderRadius.circular(context.shape.radiusSm),
                  child: bytes != null && bytes.isNotEmpty
                      ? ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: maxW,
                            maxHeight: RemoteInlineToolImage.maxInlineHeight,
                          ),
                          child: aspect != null
                              ? SizedBox(
                                  width: targetW,
                                  height: targetH,
                                  child: Image.memory(
                                    bytes,
                                    fit: BoxFit.contain,
                                    gaplessPlayback: true,
                                  ),
                                )
                              : Image.memory(
                                  bytes,
                                  fit: BoxFit.contain,
                                  gaplessPlayback: true,
                                ),
                        )
                      : Container(
                          width: targetW,
                          height: math.min(targetH, 96),
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.sm,
                            vertical: AppSpacing.xs,
                          ),
                          decoration: smoothDecoration(
                            color: tokens.surfaceSunken,
                            radius: context.shape.radiusSm,
                            borderColor: tokens.dividerSubtle,
                            borderWidth: AppSpacing.hairline,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(
                                AppIcons.image,
                                size: AppIconSize.sm,
                                color: tokens.primaryText,
                              ),
                              const SizedBox(width: AppSpacing.xs),
                              Flexible(
                                child: Text(
                                  primary.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: PartnerTypography.caption,
                                    color: tokens.textPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 折叠态「已执行 N 步」右侧迷你缩略图条（最多 3 张 + 溢出 `+N` 徽标），
/// 点击小图直接进入全屏左右滑相册，不展开折叠组。
class RemoteToolImageStrip extends StatefulWidget {
  const RemoteToolImageStrip({
    super.key,
    required this.sessionId,
    required this.images,
    this.hostId = '',
    this.turn = 0,
    this.imageLoader,
    this.onOpenFilePreview,
  });

  static const int maxVisible = 3;
  static const double tileSize = 22;
  static const double tileGap = 4;

  final String sessionId;
  final String hostId;
  final int turn;
  final List<RemoteToolImageRef> images;
  final Future<Uint8List?> Function(ImageAttachment image)? imageLoader;
  final RemoteOpenFilePreview? onOpenFilePreview;

  @override
  State<RemoteToolImageStrip> createState() => _RemoteToolImageStripState();
}

class _RemoteToolImageStripState extends State<RemoteToolImageStrip> {
  final Map<String, Uint8List?> _thumbs = <String, Uint8List?>{};

  @override
  void initState() {
    super.initState();
    _loadVisibleThumbs();
  }

  @override
  void didUpdateWidget(RemoteToolImageStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.images != widget.images ||
        oldWidget.imageLoader != widget.imageLoader) {
      _loadVisibleThumbs();
    }
  }

  void _loadVisibleThumbs() {
    final Future<Uint8List?> Function(ImageAttachment)? loader =
        widget.imageLoader;
    if (loader == null) return;
    final int count = math.min(
      widget.images.length,
      RemoteToolImageStrip.maxVisible,
    );
    for (int i = 0; i < count; i += 1) {
      final RemoteToolImageRef ref = widget.images[i];
      final ImageAttachment? att = ref.attachment;
      if (att == null || _thumbs.containsKey(ref.dedupeKey)) continue;
      unawaited(
        loader(att).then((Uint8List? bytes) {
          if (!mounted) return;
          setState(() => _thumbs[ref.dedupeKey] = bytes);
        }).catchError((Object _) {
          if (!mounted) return;
          setState(() => _thumbs[ref.dedupeKey] = null);
        }),
      );
    }
  }

  void _openAt(int index) {
    openRemoteToolImageGallery(
      context,
      sessionId: widget.sessionId,
      hostId: widget.hostId,
      turn: widget.turn,
      images: widget.images,
      initialIndex: index,
      imageLoader: widget.imageLoader,
      onOpenFilePreview: widget.onOpenFilePreview,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.images.isEmpty) return const SizedBox.shrink();
    final PartnerTokenColors tokens = context.tokenColors;
    final int visibleCount = math.min(
      widget.images.length,
      RemoteToolImageStrip.maxVisible,
    );
    final int overflow = widget.images.length - visibleCount;

    return Row(
      key: const ValueKey<String>('remote.tool.image_strip'),
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < visibleCount; i += 1) ...<Widget>[
          if (i > 0) const SizedBox(width: RemoteToolImageStrip.tileGap),
          GestureDetector(
            key: ValueKey<String>('remote.tool.image_strip.tile.$i'),
            behavior: HitTestBehavior.opaque,
            onTap: () => _openAt(i),
            child: Semantics(
              button: true,
              label: '预览 ${widget.images[i].label}',
              child: Container(
                width: RemoteToolImageStrip.tileSize,
                height: RemoteToolImageStrip.tileSize,
                decoration: smoothDecoration(
                  color: tokens.surfaceSunken,
                  radius: 5,
                  borderColor: tokens.dividerLine,
                  borderWidth: AppSpacing.hairline,
                ),
                clipBehavior: Clip.antiAlias,
                child: _buildMiniContent(tokens, widget.images[i]),
              ),
            ),
          ),
        ],
        if (overflow > 0) ...<Widget>[
          const SizedBox(width: RemoteToolImageStrip.tileGap),
          GestureDetector(
            key: const ValueKey<String>('remote.tool.image_strip.overflow'),
            behavior: HitTestBehavior.opaque,
            onTap: () => _openAt(visibleCount),
            child: Container(
              height: RemoteToolImageStrip.tileSize,
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
              decoration: smoothDecoration(
                color: tokens.surfaceSunken,
                radius: 5,
                borderColor: tokens.dividerLine,
                borderWidth: AppSpacing.hairline,
              ),
              alignment: Alignment.center,
              child: Text(
                '+$overflow',
                style: PartnerTypography.monoNum(
                  tokens.textTertiary,
                  size: PartnerTypography.micro,
                  weight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildMiniContent(
    PartnerTokenColors tokens,
    RemoteToolImageRef ref,
  ) {
    final Uint8List? bytes = _thumbs[ref.dedupeKey];
    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        gaplessPlayback: true,
      );
    }
    return Center(
      child: ExcludeSemantics(
        child: Icon(
          AppIcons.image,
          size: AppIconSize.xxs,
          color: tokens.textTertiary,
        ),
      ),
    );
  }
}
