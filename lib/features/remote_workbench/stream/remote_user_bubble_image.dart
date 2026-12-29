/// 用户气泡里的一张图：先占位，再按需取回像素。
///
/// 历史消息里的 [ImageAttachment] 只有元数据，像素留在电脑上，必须经 [loader] 回取一次。
/// 取不到就退回文件胶囊，如实显示拿不到。
library;

import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_chat_metrics.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../widgets/common/app_pill.dart';

/// 用户气泡内按需加载的缩略图组件。
class RemoteUserBubbleImage extends StatefulWidget {
  const RemoteUserBubbleImage({
    super.key,
    required this.attachment,
    this.loader,
    this.initialBytes,
  });

  final ImageAttachment attachment;
  final Future<Uint8List?> Function(ImageAttachment image)? loader;
  final Uint8List? initialBytes;

  @override
  State<RemoteUserBubbleImage> createState() => _RemoteUserBubbleImageState();
}

class _RemoteUserBubbleImageState extends State<RemoteUserBubbleImage> {
  Uint8List? _bytes;
  bool _failed = false;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    final Uint8List? initial = widget.initialBytes;
    if (initial != null && initial.isNotEmpty) {
      _bytes = initial;
    } else {
      _load();
    }
  }

  @override
  void didUpdateWidget(RemoteUserBubbleImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.attachment != widget.attachment ||
        oldWidget.loader != widget.loader ||
        oldWidget.initialBytes != widget.initialBytes) {
      final Uint8List? initial = widget.initialBytes;
      if (initial != null && initial.isNotEmpty) {
        _bytes = initial;
        _failed = false;
        _loading = false;
        return;
      }
      _bytes = null;
      _failed = false;
      _load();
    }
  }

  Future<void> _load() async {
    final Future<Uint8List?> Function(ImageAttachment)? loader = widget.loader;
    if (loader == null) {
      if (mounted) setState(() => _failed = true);
      return;
    }
    setState(() => _loading = true);
    try {
      final Uint8List? bytes = await loader(widget.attachment);
      if (!mounted) return;
      setState(() {
        _bytes = bytes != null && bytes.isNotEmpty ? bytes : null;
        _failed = _bytes == null;
        _loading = false;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Uint8List? bytes = _bytes;
    if (bytes != null) {
      return ClipSmoothRect(
        borderRadius: BorderRadius.circular(context.shape.radiusSm),
        child: Image.memory(
          bytes,
          width: PartnerChatMetrics.bubbleImagePreviewSize,
          height: PartnerChatMetrics.bubbleImagePreviewSize,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          cacheWidth:
              (PartnerChatMetrics.bubbleImagePreviewSize * 3).round(),
          errorBuilder:
              (BuildContext context, Object error, StackTrace? stack) =>
                  AppPill(
                    label: widget.attachment.name ?? '图片附件',
                    icon: AppIcons.image,
                    tone: AppPillTone.primary,
                  ),
        ),
      );
    }
    if (_loading) {
      return Container(
        width: PartnerChatMetrics.bubbleImagePreviewSize,
        height: PartnerChatMetrics.bubbleImagePreviewSize,
        decoration: smoothDecoration(
          color: tokens.surfaceSunken,
          radius: context.shape.radiusSm,
        ),
        alignment: Alignment.center,
        child: SizedBox(
          width: AppIconSize.sm,
          height: AppIconSize.sm,
          child: CircularProgressIndicator(
            strokeWidth: AppSpacing.quarter,
            color: tokens.textTertiary,
          ),
        ),
      );
    }
    return Semantics(
      label: _failed ? '图片未能取回，仅显示文件名' : null,
      child: AppPill(
        label: widget.attachment.name ?? '图片附件',
        icon: AppIcons.image,
        tone: AppPillTone.primary,
      ),
    );
  }
}
