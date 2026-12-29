/// 输入栏上方的已选附件缩略条（图片方形缩略图 / 文件胶囊 + 点击直览 + 删除角标）。
part of 'remote_composer_parts.dart';

/// 把远控草稿适配成托盘协议：远控自己的模型不变，只在这里做一次只读投影。
///
/// [previewBytes] 由调用方在挂附件时解好码传进来；为空时按草稿现有字段判断
/// 能不能预览，不在渲染期解码。
ComposerAttachmentTrayItem remoteTrayItemOf(
  RemoteAttachmentDraft att, {
  Uint8List? previewBytes,
}) {
  final bool isImage = att.kind == RemoteComposerAttachmentKind.image;
  final bool previewable = isImage
      ? (previewBytes != null ||
          att.bytes != null ||
          att.image != null ||
          (att.workspacePath != null && att.workspacePath!.isNotEmpty))
      : (att.workspacePath != null && att.workspacePath!.isNotEmpty);
  return ComposerAttachmentTrayItem(
    id: att.id,
    name: att.name,
    kind: isImage
        ? ComposerAttachmentTrayKind.image
        : ComposerAttachmentTrayKind.file,
    previewBytes: previewBytes,
    previewable: previewable,
    state: switch (att.state) {
      RemoteAttachmentUploadState.uploading =>
        ComposerAttachmentTrayState.uploading,
      RemoteAttachmentUploadState.failed => ComposerAttachmentTrayState.failed,
      RemoteAttachmentUploadState.ready => ComposerAttachmentTrayState.ready,
    },
    errorText: att.errorText,
    instant: att.instant,
  );
}

/// 输入栏上方的已选附件缩略条（图片方形缩略图 / 文件胶囊 + 点击直览 + 删除角标）。
class RemoteStagedAttachmentsBar extends StatelessWidget {
  const RemoteStagedAttachmentsBar({
    super.key,
    required this.attachments,
    required this.onRemove,
    required this.onRetry,
    this.onPreview,
    this.previewBytesOf,
  });

  final List<RemoteAttachmentDraft> attachments;
  final ValueChanged<String> onRemove;
  final ValueChanged<String> onRetry;
  final ValueChanged<RemoteAttachmentDraft>? onPreview;

  /// 已解码的缩略图字节（调用方按附件缓存一次）。
  ///
  /// 缩略条在击键期间会随输入区反复重建，解码必须发生在挂载附件那一刻、
  /// 结果挂在草稿旁，渲染只做读取；这里不再自己 base64 解码。
  final Uint8List? Function(RemoteAttachmentDraft attachment)? previewBytesOf;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return SizedBox(
      height: PartnerChatMetrics.stagedAttachmentsBarHeight,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: attachments.length,
        separatorBuilder: (BuildContext context, int index) =>
            const SizedBox(width: AppSpacing.xs),
        itemBuilder: (BuildContext context, int index) {
          final RemoteAttachmentDraft att = attachments[index];
          // 缩略条只认托盘协议这一份只读快照，不直接读草稿模型。
          return _StagedAttachmentTile(
            item: remoteTrayItemOf(
              att,
              previewBytes: previewBytesOf?.call(att),
            ),
            tokens: tokens,
            onRemove: () => onRemove(att.id),
            onRetry: () => onRetry(att.id),
            onPreview: onPreview == null ? null : () => onPreview!(att),
          );
        },
      ),
    );
  }
}

class _StagedAttachmentTile extends StatelessWidget {
  const _StagedAttachmentTile({
    required this.item,
    required this.tokens,
    required this.onRemove,
    required this.onRetry,
    this.onPreview,
  });

  /// 托盘协议里的只读快照：字节已解码好、能不能预览也判好了。
  final ComposerAttachmentTrayItem item;
  final PartnerTokenColors tokens;
  final VoidCallback onRemove;
  final VoidCallback onRetry;
  final VoidCallback? onPreview;

  /// 角标补到 48dp 触摸目标时四周各要补的宽度。
  double get _removeInset =>
      (PartnerTheme.sizeTouchTarget -
          PartnerChatMetrics.stagedRemoveBadgeSize) /
      2;

  @override
  Widget build(BuildContext context) {
    final bool failed = item.failed;
    final bool uploading = item.uploading;
    final Color borderColor = failed
        ? SemanticColors.errorOf(context)
        : tokens.dividerLine;

    Widget body;
    if (item.isImage) {
      final Uint8List? raw = item.previewBytes;
      final Widget thumb = ClipSmoothRect(
        borderRadius: BorderRadius.circular(context.shape.radiusSm),
        child: raw == null
            ? _placeholder(tokens)
            : Image.memory(
                raw,
                // 稳定 key：同一枚附件在重建时沿用同一张解码图，不重新解码。
                key: ValueKey<String>(
                  'remote.composer.attachment.thumb.${item.id}',
                ),
                width: PartnerChatMetrics.stagedImageThumbSize,
                height: PartnerChatMetrics.stagedImageThumbSize,
                // 52dp 缩略图按 3 倍屏预解码，避免整张原图进缓存。
                cacheWidth: (PartnerChatMetrics.stagedImageThumbSize * 3)
                    .round(),
                cacheHeight: (PartnerChatMetrics.stagedImageThumbSize * 3)
                    .round(),
                gaplessPlayback: true,
                fit: BoxFit.cover,
                errorBuilder: (
                  BuildContext context,
                  Object error,
                  StackTrace? stackTrace,
                ) => _placeholder(tokens),
              ),
      );
      body = Stack(
        children: <Widget>[
          thumb,
          if (uploading)
            Positioned.fill(
              child: DecoratedBox(
                decoration: smoothDecoration(
                  color: tokens.inverseSurface.withValues(alpha: 0.45),
                  radius: context.shape.radiusSm,
                ),
                child: Center(
                  child: Icon(
                    AppIcons.loader,
                    size: AppIconSize.sm,
                    color: tokens.onInverseSurface,
                  ),
                ),
              ),
            )
          else if (failed)
            Positioned.fill(
              child: Tooltip(
                message: item.errorText ?? '上传失败，点按重试',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onRetry,
                  child: DecoratedBox(
                    decoration: smoothDecoration(
                      color: SemanticColors.errorOf(
                        context,
                      ).withValues(alpha: 0.78),
                      radius: context.shape.radiusSm,
                    ),
                    child: Center(
                      child: Text(
                        '重试',
                        style: PartnerTypography.chatBody(tokens).copyWith(
                          fontSize: PartnerTypography.label,
                          color: tokens.onInverseSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            )
          else if (item.instant)
            Positioned(
              left: AppSpacing.half,
              bottom: AppSpacing.half,
              child: _instantBadge(context, tokens),
            ),
        ],
      );
    } else {
      body = Container(
        height: PartnerChatMetrics.stagedFileChipHeight,
        margin: const EdgeInsets.only(top: AppSpacing.xs),
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        decoration: smoothDecoration(
          color: tokens.composerSurface,
          radius: context.shape.radiusSm,
          borderColor: borderColor,
          borderWidth: AppSpacing.hairline,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ExcludeSemantics(
              child: Icon(
                uploading ? AppIcons.loader : AppIcons.fileText,
                size: AppIconSize.sm,
                color: failed
                    ? SemanticColors.errorOf(context)
                    : tokens.textSecondary,
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: PartnerChatMetrics.stagedFileNameMaxWidth,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PartnerTypography.chatBody(tokens).copyWith(
                      fontSize: PartnerTypography.bodySmall,
                      color: failed
                          ? SemanticColors.errorOf(context)
                          : tokens.textPrimary,
                    ),
                  ),
                  if (failed &&
                      item.errorText != null &&
                      item.errorText!.trim().isNotEmpty)
                    Text(
                      item.errorText!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PartnerTypography.chatBody(tokens).copyWith(
                        fontSize: PartnerTypography.micro,
                        color: SemanticColors.errorOf(context),
                      ),
                    ),
                ],
              ),
            ),
            if (!failed && !uploading && item.instant) ...<Widget>[
              const SizedBox(width: AppSpacing.xs),
              _instantBadge(context, tokens),
            ],
            if (failed) ...<Widget>[
              const SizedBox(width: AppSpacing.xs),
              MinTouchTarget(
                tooltip: '重新上传这个附件',
                child: InkWell(
                  onTap: onRetry,
                  customBorder: SmoothRectangleBorder(
                    borderRadius: BorderRadius.circular(
                      context.shape.listItemRadius,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.xs,
                      vertical: AppSpacing.half,
                    ),
                    child: Text(
                      '重试',
                      style: PartnerTypography.chatBody(tokens).copyWith(
                        fontSize: PartnerTypography.label,
                        color: SemanticColors.errorOf(context),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(width: AppSpacing.md),
          ],
        ),
      );
    }

    final bool canPreview =
        onPreview != null && !uploading && !failed && item.previewable;

    final Widget tappableBody = canPreview
        ? Semantics(
            button: true,
            label: '预览附件 ${item.name}',
            child: GestureDetector(
              key: ValueKey<String>(
                'remote.composer.attachment.preview.${item.id}',
              ),
              behavior: HitTestBehavior.opaque,
              onTap: onPreview,
              child: body,
            ),
          )
        : body;

    final Widget removeBadge = Container(
      width: PartnerChatMetrics.stagedRemoveBadgeSize,
      height: PartnerChatMetrics.stagedRemoveBadgeSize,
      decoration: BoxDecoration(
        color: tokens.inverseSurface.withValues(alpha: 0.78),
        shape: BoxShape.circle,
      ),
      child: Icon(
        AppIcons.close,
        size: PartnerChatMetrics.stagedRemoveIconSize,
        color: tokens.onInverseSurface,
      ),
    );

    final bool isImage = item.isImage;

    return Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        tappableBody,
        if (isImage)
          Positioned(
            // 52dp 图片缩略图把右上角删除区限定在角标附近（24x24），避免遮住缩略图中心导致点图预览误删。
            right: 0,
            top: 0,
            child: Tooltip(
              message: '移除附件',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onRemove,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.xs,
                    AppSpacing.half,
                    AppSpacing.half,
                    AppSpacing.xs,
                  ),
                  child: removeBadge,
                ),
              ),
            ),
          )
        else
          Positioned(
            // 负偏移把 48dp 命中盒往外顶，角标的视觉位置保持不变。
            right: AppSpacing.half - _removeInset,
            top: AppSpacing.s1_5 - _removeInset,
            child: MinTouchTarget(
              tooltip: '移除附件',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onRemove,
                // 角标只有 18dp，外面补足到 48dp 再交给 MinTouchTarget：
                // 命中区因此是完整方形，落在正中的点击也能命中（MinTouchTarget
                // 对小于 48dp 的子件会按自身尺寸扩展，配 18dp 子件时中心点会偏）。
                child: Padding(
                  padding: EdgeInsets.all(_removeInset),
                  child: removeBadge,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _instantBadge(BuildContext context, PartnerTokenColors tokens) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: AppSpacing.hairline,
      ),
      decoration: smoothDecoration(
        color: tokens.statusSuccessTint,
        radius: context.shape.radiusXs,
      ),
      child: Text(
        '已秒传',
        style: PartnerTypography.chatBody(tokens).copyWith(
          fontSize: PartnerTypography.micro,
          color: SemanticColors.successOf(context),
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _placeholder(PartnerTokenColors tokens) {
    return Container(
      width: PartnerChatMetrics.stagedImageThumbSize,
      height: PartnerChatMetrics.stagedImageThumbSize,
      color: tokens.surfaceSunken,
      child: ExcludeSemantics(
        child: Icon(
          AppIcons.image,
          size: AppIconSize.sm,
          color: tokens.textTertiary,
        ),
      ),
    );
  }
}
