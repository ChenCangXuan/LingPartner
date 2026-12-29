/// 全屏左右滑动工具图片画廊（深底暗房，支持双指缩放与左右翻页）。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_tap_target.dart';
import 'remote_tool_images.dart';

/// 全屏左右滑动工具图片画廊。
class RemoteToolImageGalleryPage extends StatefulWidget {
  const RemoteToolImageGalleryPage({
    super.key,
    required this.images,
    this.initialIndex = 0,
    this.imageLoader,
    this.onOpenWorkspacePath,
  });

  final List<RemoteToolImageRef> images;
  final int initialIndex;
  final Future<Uint8List?> Function(ImageAttachment image)? imageLoader;
  final Future<void> Function(BuildContext context, String path, String label)?
  onOpenWorkspacePath;

  @override
  State<RemoteToolImageGalleryPage> createState() =>
      _RemoteToolImageGalleryPageState();
}

class _RemoteToolImageGalleryPageState
    extends State<RemoteToolImageGalleryPage> {
  late final PageController _pageController = PageController(
    initialPage: widget.initialIndex.clamp(0, widget.images.length - 1),
  );
  late int _index = widget.initialIndex.clamp(0, widget.images.length - 1);
  final Map<String, Uint8List?> _cache = <String, Uint8List?>{};
  final Set<String> _loading = <String>{};

  @override
  void initState() {
    super.initState();
    _ensureLoaded(_index);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _ensureLoaded(int index) {
    if (index < 0 || index >= widget.images.length) return;
    final RemoteToolImageRef ref = widget.images[index];
    final ImageAttachment? att = ref.attachment;
    final Future<Uint8List?> Function(ImageAttachment)? loader =
        widget.imageLoader;
    if (att == null ||
        loader == null ||
        _cache.containsKey(ref.dedupeKey) ||
        _loading.contains(ref.dedupeKey)) {
      return;
    }
    _loading.add(ref.dedupeKey);
    unawaited(
      loader(att)
          .then((Uint8List? bytes) {
            _loading.remove(ref.dedupeKey);
            if (!mounted) return;
            setState(() => _cache[ref.dedupeKey] = bytes);
          })
          .catchError((Object _) {
            _loading.remove(ref.dedupeKey);
            if (!mounted) return;
            setState(() => _cache[ref.dedupeKey] = null);
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteToolImageRef current = widget.images[_index];
    return Scaffold(
      backgroundColor: tokens.inverseSurface,
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.xs,
              ),
              child: Row(
                children: <Widget>[
                  Tooltip(
                    message: '关闭',
                    child: AppTapTarget(
                      borderRadius: BorderRadius.circular(context.shape.button),
                      onTap: () => Navigator.of(context).maybePop(),
                      child: SizedBox.square(
                        dimension: AppSpacing.space12,
                        child: Icon(
                          AppIcons.close,
                          size: AppIconSize.xl,
                          color: tokens.onInverseSurface,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      current.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodyMedium,
                        color: tokens.onInverseSurface,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  Text(
                    '${_index + 1} / ${widget.images.length}',
                    style: PartnerTypography.monoNum(
                      tokens.onInverseSurface,
                      size: PartnerTypography.caption,
                      weight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: PageView.builder(
                key: const ValueKey<String>('remote.tool.image_gallery.pager'),
                controller: _pageController,
                itemCount: widget.images.length,
                onPageChanged: (int next) {
                  setState(() => _index = next);
                  _ensureLoaded(next);
                },
                itemBuilder: (BuildContext context, int i) {
                  final RemoteToolImageRef ref = widget.images[i];
                  final Uint8List? bytes = _cache[ref.dedupeKey];
                  if (bytes != null && bytes.isNotEmpty) {
                    return InteractiveViewer(
                      minScale: 0.5,
                      maxScale: 5.0,
                      child: Center(
                        child: Image.memory(
                          bytes,
                          fit: BoxFit.contain,
                          gaplessPlayback: true,
                        ),
                      ),
                    );
                  }
                  if (_loading.contains(ref.dedupeKey)) {
                    return Center(
                      child: CircularProgressIndicator(
                        color: tokens.onInverseSurface,
                      ),
                    );
                  }
                  return Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          AppIcons.image,
                          size: AppIconSize.xxl,
                          color: tokens.onInverseSurface,
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        Text(
                          ref.label,
                          maxLines: 2,
                          textAlign: TextAlign.center,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: PartnerTypography.bodySmall,
                            color: tokens.onInverseSurface,
                          ),
                        ),
                        if (ref.workspacePath != null &&
                            widget.onOpenWorkspacePath != null) ...<Widget>[
                          const SizedBox(height: AppSpacing.md),
                          AppButton(
                            label: '在文件预览中打开',
                            variant: AppButtonVariant.primary,
                            onPressed: () => unawaited(
                              widget.onOpenWorkspacePath!(
                                context,
                                ref.workspacePath!,
                                ref.label,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
