/// 入口 #3 + #4：多文件横滑双列行号代码改动页 `RemoteChangeDiffPage`。
///
/// 顶部展示文件横向切换胶囊，支持左右滑动切换文件；每个文件头提供一键「预览」按钮
/// 直调共享 [RemoteOpenFilePreview] 回调，正文以旧/新双列行号对齐渲染统一 Diff。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_choice_field.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../models/remote_diff_models.dart';
import '../models/remote_file_preview_request.dart';
import '../models/remote_turn_artifacts.dart';
import '../remote_detail_widgets.dart';
import 'remote_change_card.dart';

/// 多文件横滑双列行号 Diff 页。
class RemoteChangeDiffPage extends StatefulWidget {
  const RemoteChangeDiffPage({
    super.key,
    required this.sessionId,
    required this.files,
    this.hostId = '',
    this.turn = 0,
    this.initialIndex = 0,
    this.title,
    this.onOpenFilePreview,
  });

  final String sessionId;
  final String hostId;
  final int turn;
  final List<RemoteChangedFile> files;
  final int initialIndex;
  final String? title;
  final RemoteOpenFilePreview? onOpenFilePreview;

  static Route<void> route({
    required String sessionId,
    required List<RemoteChangedFile> files,
    String hostId = '',
    int turn = 0,
    int initialIndex = 0,
    String? title,
    RemoteOpenFilePreview? onOpenFilePreview,
  }) => MaterialPageRoute<void>(
    builder: (BuildContext _) => RemoteChangeDiffPage(
      sessionId: sessionId,
      hostId: hostId,
      turn: turn,
      files: files,
      initialIndex: initialIndex,
      title: title,
      onOpenFilePreview: onOpenFilePreview,
    ),
  );

  @override
  State<RemoteChangeDiffPage> createState() => _RemoteChangeDiffPageState();
}

class _RemoteChangeDiffPageState extends State<RemoteChangeDiffPage> {
  late final PageController _pageController = PageController(
    initialPage: widget.initialIndex.clamp(0, widget.files.length - 1),
  );
  late int _index = widget.initialIndex.clamp(0, widget.files.length - 1);
  bool _wrap = true;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _selectFile(int index) {
    if (index == _index) return;
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _copyPatch() async {
    await Clipboard.setData(ClipboardData(text: widget.files[_index].patch));
    if (!mounted) return;
    AppToast.show(context, message: '已复制当前改动补丁', type: ToastType.success);
  }

  void _previewFile(RemoteChangedFile file) {
    if (file.filePath.startsWith('改动片段')) return;
    final RemoteOpenFilePreview? opener =
        widget.onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    if (opener == null) return;
    unawaited(
      opener(
        context,
        RemoteFilePreviewRequest(
          sessionId: widget.sessionId,
          hostId: widget.hostId,
          path: file.filePath,
          displayName: file.fileName,
          label: file.fileName,
          mimeType: remoteArtifactMimeOf(file.filePath),
          turn: widget.turn,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<RemoteChangedFile> files = widget.files;
    final int totalAdded = files.fold<int>(
      0,
      (int s, RemoteChangedFile f) => s + f.addedLines,
    );
    final int totalRemoved = files.fold<int>(
      0,
      (int s, RemoteChangedFile f) => s + f.removedLines,
    );

    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: widget.title ?? '代码改动',
            leading: AppTopBarButton.back(context, liftSurface: true),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.alignJustify,
                label: _wrap ? '关闭自动换行' : '开启自动换行',
                onTap: () => setState(() => _wrap = !_wrap),
              ),
              AppOverflowMenuItem(
                icon: AppIcons.copy,
                label: '复制补丁',
                onTap: () => unawaited(_copyPatch()),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.xs,
              AppSpacing.pageMargin,
              AppSpacing.xs,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.sm,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '${files.length} 个文件',
                        style: TextStyle(
                          fontSize: PartnerTypography.caption,
                          color: tokens.textSecondary,
                        ),
                      ),
                      RemoteDiffCountsBadge(
                        added: totalAdded,
                        removed: totalRemoved,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  '${_index + 1} / ${files.length}',
                  style: PartnerTypography.monoNum(
                    tokens.textTertiary,
                    size: PartnerTypography.caption,
                    weight: FontWeight.w500,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                RemoteIconAction(
                  label: _wrap ? '关闭自动换行' : '开启自动换行',
                  icon: AppIcons.alignJustify,
                  isSelected: _wrap,
                  onPressed: () => setState(() => _wrap = !_wrap),
                ),
                RemoteIconAction(
                  label: '复制补丁',
                  icon: AppIcons.copy,
                  onPressed: () => unawaited(_copyPatch()),
                ),
              ],
            ),
          ),
          if (files.length > 1)
            SizedBox(
              height: AppSpacing.space12,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.pageMargin,
                ),
                itemCount: files.length,
                separatorBuilder: (_, _) =>
                    const SizedBox(width: AppSpacing.xs),
                itemBuilder: (BuildContext context, int i) {
                  final RemoteChangedFile f = files[i];
                  final bool selected = i == _index;
                  return AppChoicePill(
                    key: ValueKey<String>('remote.diff.chip.$i'),
                    label: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(f.fileName),
                        const SizedBox(width: AppSpacing.xs),
                        RemoteDiffCountsBadge(
                          added: f.addedLines,
                          removed: f.removedLines,
                        ),
                      ],
                    ),
                    selected: selected,
                    onSelected: (_) => _selectFile(i),
                  );
                },
              ),
            ),
          const SizedBox(height: AppSpacing.xs),
          Expanded(
            child: PageView.builder(
              key: const ValueKey<String>('remote.diff.pageview'),
              controller: _pageController,
              itemCount: files.length,
              onPageChanged: (int next) => setState(() => _index = next),
              itemBuilder: (BuildContext context, int i) => _FileDualDiffPane(
                key: ValueKey<String>('remote.diff.pane.${files[i].filePath}'),
                file: files[i],
                wrap: _wrap,
                onPreview: files[i].filePath.startsWith('改动片段')
                    ? null
                    : () => _previewFile(files[i]),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FileDualDiffPane extends StatelessWidget {
  const _FileDualDiffPane({
    super.key,
    required this.file,
    required this.wrap,
    this.onPreview,
  });

  final RemoteChangedFile file;
  final bool wrap;
  final VoidCallback? onPreview;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<RemoteNumberedDiffRow> rows = buildRemoteNumberedDiffRows(file);
    int maxNo = 1;
    for (final RemoteNumberedDiffRow r in rows) {
      if (r.oldLine != null) maxNo = math.max(maxNo, r.oldLine!);
      if (r.newLine != null) maxNo = math.max(maxNo, r.newLine!);
    }
    final double colWidth = math.max(28.0, '$maxNo'.length * 8.0 + 10.0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.xs,
            AppSpacing.pageMargin,
            AppSpacing.xs,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            decoration: smoothDecoration(
              color: tokens.surfaceCard,
              radius: context.shape.listItemRadius,
              borderColor: tokens.dividerSubtle,
              borderWidth: AppSpacing.hairline,
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    file.filePath,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PartnerTypography.monoLabel(tokens.textPrimary),
                  ),
                ),
                if (onPreview != null) ...<Widget>[
                  const SizedBox(width: AppSpacing.xs),
                  AppButton(
                    key: ValueKey<String>(
                      'remote.diff.header.preview.${file.filePath}',
                    ),
                    label: '预览',
                    icon: AppIcons.observation,
                    variant: AppButtonVariant.text,
                    size: AppButtonSize.small,
                    onPressed: onPreview,
                  ),
                ],
              ],
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.xs,
              AppSpacing.pageMargin,
              AppSpacing.xl,
            ),
            itemCount: rows.length,
            itemBuilder: (BuildContext context, int i) {
              final RemoteNumberedDiffRow row = rows[i];
              if (row.kind == RemoteDiffLineKind.hunk) {
                return Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                    vertical: AppSpacing.xs,
                  ),
                  color: tokens.surfaceSunken,
                  child: Text(
                    row.text,
                    style: PartnerTypography.monoLabel(tokens.primaryText),
                  ),
                );
              }
              final Color? bg = switch (row.kind) {
                RemoteDiffLineKind.added => SemanticColors.successOf(
                  context,
                ).withValues(alpha: 0.1),
                RemoteDiffLineKind.removed => SemanticColors.errorOf(
                  context,
                ).withValues(alpha: 0.1),
                _ => null,
              };
              final Color fg = switch (row.kind) {
                RemoteDiffLineKind.added => SemanticColors.successOf(context),
                RemoteDiffLineKind.removed => SemanticColors.errorOf(context),
                _ => tokens.textPrimary,
              };
              final String sign = switch (row.kind) {
                RemoteDiffLineKind.added => '+',
                RemoteDiffLineKind.removed => '-',
                _ => ' ',
              };
              final Widget codeText = Text(
                '$sign ${row.text}',
                softWrap: wrap,
                overflow: wrap ? TextOverflow.visible : TextOverflow.clip,
                style: PartnerTypography.monoLabel(fg),
              );
              return Container(
                color: bg,
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.half),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: colWidth,
                      child: Text(
                        row.oldLine?.toString() ?? '',
                        textAlign: TextAlign.right,
                        style: PartnerTypography.monoNum(
                          tokens.textTertiary,
                          size: PartnerTypography.micro,
                          weight: FontWeight.w400,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    SizedBox(
                      width: colWidth,
                      child: Text(
                        row.newLine?.toString() ?? '',
                        textAlign: TextAlign.right,
                        style: PartnerTypography.monoNum(
                          tokens.textTertiary,
                          size: PartnerTypography.micro,
                          weight: FontWeight.w400,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: wrap
                          ? codeText
                          : SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: codeText,
                            ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
