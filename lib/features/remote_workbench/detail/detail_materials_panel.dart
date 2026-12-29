/// 会话传入素材只读抽屉与详情页可折叠分组（契约 `08-界面与在场.md` §8.21）。
///
/// 严格只读边界：
/// - 仅展示当前会话未退租（`state == 'mounted'`）的传入素材，按会话桶分组；
/// - 展示文件名、大小、来源会话与入库时间；
/// - 支持点击预览与「插入引用」（纯文本 `@path`）；
/// - 无能力或列表为空时完全不渲染，绝不出现空抽屉；
/// - 绝对不含任何编辑、删除、重命名、跨会话浏览或整盘浏览按钮。
library;

import 'package:dsh_client/dsh_client.dart'
    show SessionAttachmentItem, SessionAttachmentsResult, formatFileMention;
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_card.dart';
import '../../../widgets/common/app_pill.dart';
import '../../../widgets/common/min_touch_target.dart';
import '../models/remote_diff_models.dart' show isOfficePreviewablePath;

/// 详情页「本会话传入素材」分组组件的定位键。
const Key kDetailMaterialsSectionKey = ValueKey<String>(
  'remote.detail.materials.section',
);

/// 会话列表弹出素材抽屉的定位键。
const Key kSessionMaterialsSheetKey = ValueKey<String>(
  'remote.drawer.materials.sheet',
);

/// 过滤出当前仍有效（未退租、`state == 'mounted'`）的素材条目。
List<SessionAttachmentItem> filterMountedSessionAttachments(
  SessionAttachmentsResult? result,
) {
  if (result == null || result.items.isEmpty) {
    return const <SessionAttachmentItem>[];
  }
  return List<SessionAttachmentItem>.unmodifiable(<SessionAttachmentItem>[
    for (final SessionAttachmentItem item in result.items)
      if (item.state == 'mounted') item,
  ]);
}

/// 将未退租素材按会话桶分组（保留出现顺序）。
Map<String, List<SessionAttachmentItem>> groupMountedAttachmentsByBucket(
  SessionAttachmentsResult? result,
) {
  final List<SessionAttachmentItem> mounted = filterMountedSessionAttachments(
    result,
  );
  if (mounted.isEmpty) {
    return const <String, List<SessionAttachmentItem>>{};
  }
  final Map<String, List<SessionAttachmentItem>> grouped =
      <String, List<SessionAttachmentItem>>{};
  for (final SessionAttachmentItem item in mounted) {
    grouped.putIfAbsent(item.bucket, () => <SessionAttachmentItem>[]).add(item);
  }
  return Map<String, List<SessionAttachmentItem>>.unmodifiable(
    <String, List<SessionAttachmentItem>>{
      for (final MapEntry<String, List<SessionAttachmentItem>> entry
          in grouped.entries)
        entry.key: List<SessionAttachmentItem>.unmodifiable(entry.value),
    },
  );
}

/// 格式化素材文件大小。
String formatMaterialBytes(int bytes) {
  if (bytes < 0) return '0 B';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// 格式化素材入库时间（本地 `MM-dd HH:mm`）；无效时间戳返回空串。
String formatMaterialTime(int uploadedAtMs) {
  if (uploadedAtMs <= 0) return '';
  final DateTime dt = DateTime.fromMillisecondsSinceEpoch(uploadedAtMs);
  String two(int n) => n < 10 ? '0$n' : '$n';
  return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
}

/// 格式化素材来源会话短标识。
String formatMaterialSourceSession(SessionAttachmentItem item) {
  final String raw =
      (item.sourceSessionId != null && item.sourceSessionId!.trim().isNotEmpty)
      ? item.sourceSessionId!.trim()
      : item.sessionId.trim();
  if (raw.isEmpty) return '';
  return raw.length > 16 ? '${raw.substring(0, 16)}…' : raw;
}

/// 生成供输入框使用的纯文本引用（`@"<path>"` 或 `@<path>`）。
String formatMaterialMention(SessionAttachmentItem item) =>
    formatFileMention(item.path, directory: false) ?? '@${item.path}';

/// 会话详情页顶部的可折叠只读「本会话传入素材」分区。
///
/// 无能力或未退租素材为空时直接返回 [SizedBox.shrink]，绝不渲染空抽屉。
class DetailMaterialsSection extends StatefulWidget {
  const DetailMaterialsSection({
    super.key,
    required this.supported,
    required this.result,
    required this.onPreviewItem,
    this.onInsertReference,
    this.initiallyExpanded = true,
    this.readableFilesTabRows = false,
  });

  final bool supported;
  final SessionAttachmentsResult? result;
  final ValueChanged<SessionAttachmentItem> onPreviewItem;
  final ValueChanged<SessionAttachmentItem>? onInsertReference;
  final bool initiallyExpanded;

  /// The Files tab uses the same paper rows as the drawer's materials gallery.
  /// Other holders keep the compact default.
  final bool readableFilesTabRows;

  @override
  State<DetailMaterialsSection> createState() => _DetailMaterialsSectionState();
}

class _DetailMaterialsSectionState extends State<DetailMaterialsSection> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    if (!widget.supported) return const SizedBox.shrink();
    final Map<String, List<SessionAttachmentItem>> grouped =
        groupMountedAttachmentsByBucket(widget.result);
    if (grouped.isEmpty) return const SizedBox.shrink();
    final int totalCount = grouped.values.fold<int>(
      0,
      (int sum, List<SessionAttachmentItem> list) => sum + list.length,
    );
    final PartnerTokenColors tokens = context.tokenColors;

    return KeyedSubtree(
      key: kDetailMaterialsSectionKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          MinTouchTarget(
            tooltip: _expanded ? '收起本会话传入素材' : '展开本会话传入素材',
            centerAlign: false,
            child: InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
              customBorder: SmoothRectangleBorder(
                borderRadius: BorderRadius.circular(
                  context.shape.listItemRadius,
                ),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: PartnerTheme.sizeTouchTarget,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.md,
                    vertical: AppSpacing.xs,
                  ),
                  child: Row(
                    children: <Widget>[
                      ExcludeSemantics(
                        child: Icon(
                          AppIcons.layers,
                          size: AppIconSize.xs,
                          color: tokens.textSecondary,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      Expanded(
                        // Only the labels flow. The arrow keeps its own slot
                        // and the entire header remains a single tap target.
                        child: Wrap(
                          spacing: AppSpacing.xs,
                          runSpacing: AppSpacing.xs,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            Text(
                              '本会话传入素材',
                              style: TextStyle(
                                fontSize: PartnerTypography.caption,
                                fontWeight: FontWeight.w600,
                                color: tokens.textSecondary,
                              ),
                            ),
                            AppPill(
                              label: '$totalCount',
                              tone: AppPillTone.filterIdle,
                            ),
                            Text(
                              '只读',
                              style: TextStyle(
                                fontSize: PartnerTypography.label,
                                color: tokens.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      ExcludeSemantics(
                        child: Icon(
                          _expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                          size: AppIconSize.xs,
                          color: tokens.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_expanded) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            _MaterialsBucketList(
              grouped: grouped,
              onPreviewItem: widget.onPreviewItem,
              onInsertReference: widget.onInsertReference,
              readableFilesTabRows: widget.readableFilesTabRows,
            ),
          ],
          const SizedBox(height: AppSpacing.md),
        ],
      ),
    );
  }
}

/// 会话列表侧的只读弹出素材面板（空态绝不弹出）。
Future<void> showSessionMaterialsSheet(
  BuildContext context, {
  required String sessionTitle,
  required SessionAttachmentsResult result,
  required ValueChanged<SessionAttachmentItem>? onPreviewItem,
  ValueChanged<SessionAttachmentItem>? onInsertReference,
  Listenable? sourceChanges,
  bool Function()? isSourceCurrent,
}) async {
  final Map<String, List<SessionAttachmentItem>> grouped =
      groupMountedAttachmentsByBucket(result);
  if (grouped.isEmpty) return;
  final String cleanTitle = sessionTitle.trim();
  final int count = grouped.values.fold(
    0,
    (total, bucket) => total + bucket.length,
  );
  bool canUseSource() => isSourceCurrent?.call() != false;
  if (!canUseSource()) return;
  final ModalRoute<Object?>? ownerRoute = ModalRoute.of(context);
  ModalRoute<SessionAttachmentItem>? gallery;
  final previewItem = onPreviewItem;

  void closeInvalidGallery() {
    if (canUseSource()) return;
    // A preview may be above this route; only remove the gallery we own.
    Future<void>.microtask(() {
      final route = gallery;
      if (route != null && route.isActive) {
        route.navigator?.removeRoute(route);
      }
    });
  }

  final SessionAttachmentItem? quote =
      await AppCenterDialog.showBuilder<SessionAttachmentItem>(
        context,
        builder: (BuildContext galleryContext) {
          gallery ??= ModalRoute.of<SessionAttachmentItem>(galleryContext);
          return ListenableBuilder(
            listenable: Listenable.merge(<Listenable?>[sourceChanges]),
            builder: (BuildContext context, Widget? child) {
              if (canUseSource()) return child!;
              closeInvalidGallery();
              return const SizedBox.shrink();
            },
            child: AppCenterDialog(
              title: '本会话传入素材',
              subtitle: '$count 项 · 只读',
              child: KeyedSubtree(
                key: kSessionMaterialsSheetKey,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(galleryContext).height * 0.55,
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        _MaterialsBucketList(
                          grouped: grouped,
                          readableFilesTabRows: true,
                          wrapBucketLabel: true,
                          onPreviewItem: previewItem == null
                              ? null
                              : (SessionAttachmentItem item) {
                                  // Keep the same gallery under preview.
                                  if (gallery?.isCurrent == true &&
                                      canUseSource()) {
                                    previewItem(item);
                                  }
                                },
                          onInsertReference: onInsertReference == null
                              ? null
                              : (SessionAttachmentItem item) {
                                  final route = gallery;
                                  if (route?.isCurrent != true ||
                                      !canUseSource()) {
                                    return;
                                  }
                                  route?.navigator?.pop<SessionAttachmentItem>(
                                    item,
                                  );
                                },
                        ),
                        if (cleanTitle.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(
                              AppSpacing.md,
                              AppSpacing.md,
                              AppSpacing.md,
                              AppSpacing.xs,
                            ),
                            child: Text(
                              '会话 · $cleanTitle',
                              style: TextStyle(
                                fontSize: PartnerTypography.label,
                                color: galleryContext.tokenColors.textTertiary,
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
      );
  await gallery?.completed;
  if (context.mounted &&
      ownerRoute?.isCurrent != false &&
      canUseSource() &&
      quote != null &&
      onInsertReference != null) {
    onInsertReference(quote);
  }
}

class _MaterialsBucketList extends StatelessWidget {
  const _MaterialsBucketList({
    required this.grouped,
    required this.onPreviewItem,
    this.onInsertReference,
    this.readableFilesTabRows = false,
    this.wrapBucketLabel = false,
  });

  final bool readableFilesTabRows;
  final bool wrapBucketLabel;
  final Map<String, List<SessionAttachmentItem>> grouped;
  final ValueChanged<SessionAttachmentItem>? onPreviewItem;
  final ValueChanged<SessionAttachmentItem>? onInsertReference;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final previewItem = onPreviewItem;
    final List<MapEntry<String, List<SessionAttachmentItem>>> entries = grouped
        .entries
        .toList(growable: false);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int b = 0; b < entries.length; b++) ...<Widget>[
          if (b > 0) const SizedBox(height: AppSpacing.sm),
          if (entries[b].key.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(
                left: AppSpacing.md,
                bottom: AppSpacing.xs,
              ),
              child: Text(
                '会话分组 · ${entries[b].key}',
                maxLines: wrapBucketLabel ? null : 1,
                overflow: wrapBucketLabel ? null : TextOverflow.ellipsis,
                style: PartnerTypography.monoLabel(tokens.textTertiary)
                    .copyWith(fontSize: PartnerTypography.label),
              ),
            ),
          for (int i = 0; i < entries[b].value.length; i++) ...<Widget>[
            if (i > 0)
              if (readableFilesTabRows)
                Divider(
                  height: AppSpacing.dividerWidth,
                  thickness: AppSpacing.dividerWidth,
                  indent: AppSpacing.md + AppIconSize.sm + AppSpacing.sm,
                  endIndent: AppSpacing.md,
                  color: tokens.dividerLine,
                )
              else
                const SizedBox(height: AppSpacing.sm),
            _MaterialItemCard(
              item: entries[b].value[i],
              readableFilesTabRows: readableFilesTabRows,
              onPreview: previewItem == null
                  ? null
                  : () => previewItem(entries[b].value[i]),
              onInsertReference: onInsertReference == null
                  ? null
                  : () => onInsertReference!(entries[b].value[i]),
            ),
          ],
        ],
      ],
    );
  }
}

class _MaterialItemCard extends StatelessWidget {
  const _MaterialItemCard({
    required this.item,
    required this.onPreview,
    this.onInsertReference,
    required this.readableFilesTabRows,
  });

  final SessionAttachmentItem item;
  final bool readableFilesTabRows;
  final VoidCallback? onPreview;
  final VoidCallback? onInsertReference;

  IconData _iconForName(String name) {
    final String lower = name.toLowerCase();
    for (final String ext in const <String>[
      '.png',
      '.jpg',
      '.jpeg',
      '.webp',
      '.gif',
      '.bmp',
    ]) {
      if (lower.endsWith(ext)) return AppIcons.image;
    }
    if (isOfficePreviewablePath(name)) return AppIcons.fileSheet;
    return AppIcons.fileText;
  }

  String _metaLine() {
    final List<String> parts = <String>[formatMaterialBytes(item.bytes)];
    final String source = formatMaterialSourceSession(item);
    if (source.isNotEmpty) {
      parts.add('来源 $source');
    }
    final String time = formatMaterialTime(item.uploadedAtMs);
    if (time.isNotEmpty) {
      parts.add(time);
    }
    return parts.join(' · ');
  }

  Widget _materialLabels(PartnerTokenColors tokens) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          item.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: PartnerTypography.monoLabel(tokens.textPrimary)
              .copyWith(fontSize: PartnerTypography.bodySmall),
        ),
        const SizedBox(height: AppSpacing.hairline),
        Text(
          _metaLine(),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: PartnerTypography.label,
            color: tokens.textTertiary,
          ),
        ),
      ],
    );
  }

  Widget _referenceButton() => AppButton(
    label: '插入引用',
    icon: AppIcons.quote,
    variant: AppButtonVariant.neutralText,
    size: AppButtonSize.small,
    onPressed: onInsertReference,
  );

  Widget _buildReadableFileRow(
    BuildContext context,
    PartnerTokenColors tokens,
  ) {
    final preview = onPreview;
    final fileName = ConstrainedBox(
      constraints: const BoxConstraints(
        minHeight: PartnerTheme.sizeTouchTarget,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.xs,
        ),
        child: Row(
          children: <Widget>[
            ExcludeSemantics(
              child: Icon(
                _iconForName(item.name),
                size: AppIconSize.sm,
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                item.name,
                style: PartnerTypography.monoLabel(tokens.textPrimary)
                    .copyWith(fontSize: PartnerTypography.bodyMedium),
              ),
            ),
            if (preview != null) ...<Widget>[
              const SizedBox(width: AppSpacing.xs),
              ExcludeSemantics(
                child: Icon(
                  AppIcons.chevronRight,
                  size: AppIconSize.xs,
                  color: tokens.textTertiary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    return AppCard(
      nesting: AppCardNesting.leaf,
      inset: AppCardInset.none,
      selection: AppCardSelection.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (preview == null)
            fileName
          else
            MinTouchTarget(
              child: InkWell(
                onTap: preview,
                customBorder: SmoothRectangleBorder(
                  borderRadius: BorderRadius.circular(
                    context.shape.listItemRadius,
                  ),
                ),
                child: fileName,
              ),
            ),
          Padding(
            padding: EdgeInsetsDirectional.only(
              start: AppSpacing.md + AppIconSize.sm + AppSpacing.sm,
              end: AppSpacing.md,
              bottom: onInsertReference == null ? AppSpacing.sm : AppSpacing.none,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    _metaLine(),
                    style: TextStyle(
                      fontSize: PartnerTypography.label,
                      color: tokens.textSecondary,
                    ),
                  ),
                ),
                if (onInsertReference != null) ...<Widget>[
                  const SizedBox(width: AppSpacing.sm),
                  AppButton(
                    label: '插入引用',
                    variant: AppButtonVariant.ghost,
                    size: AppButtonSize.small,
                    onPressed: onInsertReference,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    if (readableFilesTabRows) return _buildReadableFileRow(context, tokens);
    return AppCard(
      inset: AppCardInset.compact,
      onTap: onPreview,
      child: Row(
        children: <Widget>[
          ExcludeSemantics(
            child: Icon(
              _iconForName(item.name),
              size: AppIconSize.sm,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(child: _materialLabels(tokens)),
          if (onInsertReference != null) _referenceButton(),
          if (onPreview != null)
            ExcludeSemantics(
              child: Icon(
                AppIcons.chevronRight,
                size: AppIconSize.xs,
                color: tokens.textTertiary,
              ),
            ),
        ],
      ),
    );
  }
}
