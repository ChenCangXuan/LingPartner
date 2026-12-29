import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../business/file_library_item.dart';
import '../business/file_library_type_icon.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';
import '../devtest/automation_keys.dart';
import '../services/file_library/file_open_channel.dart';
import '../services/file_library/file_storage_service.dart';
import '../ui/partner/partner_context_anchor.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../widgets/common/app_overflow_menu.dart';
import 'on_demand_view_page.dart';
import 'runtime/app_runtime_container.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'file_library_picture_viewer.dart';

/// 资料库详情页（契约 `12` §12.6.3）。
///
/// ## 为什么必须做这一屏
///
/// 列表页此前点击条目的反馈是 `SnackBar('${file.title}（详情页待做）')`——
/// 那正是用户明令禁止的「砍功能」形态：界面看着能点，点了没有去处。
/// 用户原话：「我就不相信，我只要求保留界面交互和保留功能。」
///
/// ## 这一屏要回答的问题
///
/// 用户点进来最想知道三件事，按这个顺序排：
///
/// 1. **这是什么**（标题、类型、大小、什么时候进来）
/// 2. **里面写了什么**（抽取文本 / 摘要）——资料库的价值在内容，不在文件名
/// 3. **原件在哪、能不能打开**（原路径、冷热层状态）
///
/// ## 刻意不做
///
/// - **不做编辑**：资料库的写入路径归写链（`06` 章），页面里直接改会绕过
///   提案与确认。要做的是「看」和「打开」，不是「改」。
/// - **不重算摘要**：`summary` 是入库时定的，页面展示它。重算是 AI 写入，
///   属于写链。
/// - **不做标签**：「tags 不回归记录域」（§12.6.1b #1）。
///
/// ## 「打开原件」是真打开（2026-11-04 补）
///
/// 首版这里只弹一句 `SnackBar('原件：<path>')`——**按钮名承诺了一个动作，
/// 点了什么都没发生**。那正是用户明令禁止的「砍功能」形态。
/// 现在经 [FileOpenChannel] 走原生 `ACTION_VIEW`（FileProvider 换
/// `content://`），真的交给系统里能打开它的应用。
class FileLibraryDetailPage extends StatelessWidget {
  const FileLibraryDetailPage({
    super.key,
    required this.item,
    this.opener,
    this.storage,
  });

  final FileLibraryItem item;

  /// 打开原件的通道（注入是为了单测能拿到假实现，不碰平台通道）。
  final FileOpenChannel? opener;

  /// 热层文件存储（仅供「按需渲染视图」读原件字节）。
  ///
  /// **可选且有兜底**：生产路径由列表页把同一个实例传下来（见
  /// `file_library_list_page.dart` 的 `_storage`）。兜底实例存在只是为了让
  /// 「有人忘了注入」表现成一条**可见的读取失败**，而不是一个点了打不开的
  /// 入口——静默无效比报错更难查。
  final FileStorageService? storage;

  FileOpenChannel get _opener => opener ?? FileOpenChannel();

  /// 兜底存储实例（只在没注入时新建；**只在点开按需视图那一刻求值一次**）。
  ///
  /// 不缓存成字段：本页是 `StatelessWidget` 且构造函数是 `const`，
  /// 加一个 `late final` 字段会让 `const` 构造失效（analyzer 直接报两条）。
  FileStorageService get _storage => storage ?? FileStorageService();

  /// 这条能不能进「按需渲染视图」（`09` §9.6.2 后备路径）。
  ///
  /// 三个条件缺一不可，且**必须在详情页就判**：让用户点进去再看一句
  /// 「这不是网页」，是把入口条件当成了页面错误。
  bool get _canRenderOnDemand =>
      item.fileType == 'html' &&
      !item.isCold &&
      item.originalFileUri.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      key: AutomationKeys.libraryDetail,
      // 契约 08 §8.17.3：右槽只有一个「更多」，把「打开原件」收进去。
      body: Column(
        children: <Widget>[
          AppTopBar(
            // 标题给两行、折行优先于省略：文件名是用户认这份资料的主要依据，
            // 截成「交互树样张 · 界面排版与对比度检…」等于这页没有标题
            // （契约 §8.12f.3）。`AppTopBar` 的 `title` 固定单行省略，
            // 所以这里走 `titleWidget` 在用法层解决，组件本身不动。
            titleWidget: Text(
              item.title,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: context.textTheme.titleMedium?.copyWith(
                fontSize: PartnerTypography.titleLarge,
                color: context.tokenColors.textPrimary,
              ),
            ),
            leading: AppTopBarButton.back(context, liftSurface: true),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.copy,
                label: '复制正文',
                onTap: () => _copyBody(context),
              ),
              AppOverflowMenuItem(
                icon: AppIcons.aiSpark,
                label: '就此事问伙伴',
                onTap: _askPartner,
              ),
              AppOverflowMenuItem(
                icon: AppIcons.externalLink,
                label: '打开原件',
                onTap: () => _openOriginal(context),
              ),
            ],
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              children: <Widget>[
                // ---- 1. 这是什么 ----
                _MetaCard(item: item),
                const SizedBox(height: AppSpacing.lg),

                if (item.fileType == 'image' &&
                    !item.isCold &&
                    item.originalFileUri.trim().isNotEmpty)
                  _ImagePreviewSection(
                    uri: item.originalFileUri,
                    title: item.title,
                    storage: _storage,
                  ),

                // ---- 1.5 看：html 条目可以按需渲染（W6-2C）----
                //
                // 「按需视图」的主路径是 `dsh-ui` 代码块（`09` §9.3.5）；这里是
                // §9.6.2 的**后备渲染路径**。资料库里的 html 条目是文件形态的
                // 自包含网页，正是这条后备路径的产品消费方。
                //
                // 条件不符时**整块不出现**（不是置灰）：非 html 条目给它一个
                // 永远点不了的入口，比没有入口更让人困惑。
                if (_canRenderOnDemand) ...<Widget>[
                  _SectionLabel(text: '视图'),
                  const SizedBox(height: AppSpacing.sm),
                  AppCard(
                    key: const ValueKey<String>(
                      'library.detail.onDemandViewEntry',
                    ),
                    inset: AppCardInset.compact,
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (BuildContext _) =>
                            OnDemandViewPage(item: item, storage: _storage),
                      ),
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          AppIcons.code,
                          size: AppIconSize.xl,
                          color: context.tokenColors.primaryText,
                        ),
                        const SizedBox(width: AppSpacing.md),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                '按需渲染视图',
                                style: PartnerTypography.cardTitle(
                                  context.tokenColors,
                                ),
                              ),
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                '用内置渲染器打开这个网页原件，只读、不联网',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Icon(
                          AppIcons.chevronRight,
                          size: AppIconSize.sm,
                          color: context.tokenColors.textTertiary,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.lg),
                ],

                // ---- 2. 里面写了什么 ----
                if (item.summary.trim().isNotEmpty) ...<Widget>[
                  _SectionLabel(text: '摘要'),
                  const SizedBox(height: AppSpacing.sm),
                  partnerRichMarkdownText(
                    context,
                    item.summary,
                    selectable: true,
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: AppSpacing.lg),
                ],
                if (item.extractedText.trim().isNotEmpty) ...<Widget>[
                  _SectionLabel(text: '抽取文本'),
                  const SizedBox(height: AppSpacing.sm),
                  AppCard(
                    inset: AppCardInset.compact,
                    child: partnerRichMarkdownText(
                      context,
                      item.extractedText,
                      selectable: true,
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.lg),
                ],
                // 两类内容都没有：如实说「没抽到」，不显示空白区块。
                if (item.summary.trim().isEmpty &&
                    item.extractedText.trim().isEmpty)
                  _Notice(
                    text: item.fileType == 'image'
                        ? '这是一张图片，没有可抽取的文本。'
                        : '这份文件还没有抽取文本。可以打开原件查看。',
                  ),

                // ---- 3. 原件在哪 ----
                const SizedBox(height: AppSpacing.md),
                _SectionLabel(text: '原件'),
                const SizedBox(height: AppSpacing.sm),
                _KeyValue(label: '文件名', value: item.originalFileName),
                _KeyValue(
                  label: '大小',
                  value: _formatSize(item.originalFileSize),
                  monoValue: true,
                ),
                _KeyValue(label: '存放位置', value: item.isCold ? '已归档' : '当前存储'),
                _KeyValue(
                  label: '内容指纹',
                  value:
                      '${item.contentSha256.substring(0, item.contentSha256.length.clamp(0, 12))}…',
                  monoValue: true,
                  // 显示截断但复制完整值（契约 §8.12f.4）。
                  copyValue: item.contentSha256,
                ),
                const SizedBox(height: AppSpacing.lg),
                AppButton(
                  variant: AppButtonVariant.secondary,
                  width: AppButtonWidth.fill,
                  icon: AppIcons.externalLink,
                  label: '用其它应用打开',
                  onPressed: () => _openOriginal(context),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _copyBody(BuildContext context) async {
    final String text = item.extractedText.trim().isNotEmpty
        ? item.extractedText
        : item.summary.trim();
    if (text.isEmpty) {
      AppToast.show(context, message: '暂无可复制的正文内容', type: ToastType.warning);
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    AppToast.show(context, message: '已复制正文', type: ToastType.success);
  }

  void _askPartner() {
    final String title = item.title.trim().isEmpty
        ? item.originalFileName.trim()
        : item.title.trim();
    final String snippet = item.summary.trim().isNotEmpty
        ? item.summary.trim()
        : item.extractedText.trim();
    AppRuntimeContainer.instance.openPartnerWithContext(
      PartnerContextAnchor(
        kind: PartnerContextAnchorKind.record,
        targetId: item.id,
        badgeLabel: '资料',
        title: title.isEmpty ? '未命名资料' : title,
        subtitle:
            '${_MetaCard._labelFor(item.fileType)} · ${_formatSize(item.originalFileSize)}',
        fallbackSnapshot: snippet.isEmpty
            ? null
            : (snippet.length > 240
                  ? '${snippet.substring(0, 240)}…'
                  : snippet),
      ),
    );
  }

  /// 打开原件（**真的交给系统应用，不是弹一句路径**）。
  ///
  /// 三件必须分清的事：
  ///
  /// 1. **冷层**：原件已被移出热层，打开必然失败。这里先说清楚，而不是让
  ///    用户点了等一个「打不开」——用户需要知道的是「去还原」，不是「坏了」。
  /// 2. **文件不在**：`originalFileUri` 指向的文件可能被清理掉了（缓存清理、
  ///    手工删除）。原件不存在这件事由原生侧统一判（`E_FILE_INVALID`），
  ///    本页不 `dart:io` 再探一次——两处判定会给出两套说法。
  /// 3. **真打开**走 [FileOpenChannel]：`ACTION_VIEW` + FileProvider，
  ///    系统里能打开这个类型的应用会接手。
  Future<void> _openOriginal(BuildContext context) async {
    if (item.isCold) {
      AppToast.show(
        context,
        message: '这份已经归档，原件可能不在了。',
        type: ToastType.warning,
      );
      return;
    }
    final FileOpenResult result = await _opener.openFile(
      item.originalFileUri,
      title: item.title,
    );
    if (!context.mounted) return;
    // 成功也给一句：用户需要知道「交给谁了」，否则点了看不到跳转时会以为没反应
    // （有些 ROM 的查看器是全屏覆盖自身应用的）。
    AppToast.show(
      context,
      message: result.message,
      type: result.ok ? ToastType.success : ToastType.error,
    );
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
}

/// 顶部元信息卡：类型、来源、时间。
class _MetaCard extends StatelessWidget {
  const _MetaCard({required this.item});

  final FileLibraryItem item;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCard(
      inset: AppCardInset.standard,
      child: Row(
        children: <Widget>[
          Icon(
            _iconFor(item.fileType),
            size: AppIconSize.xxl,
            color: tokens.primaryText,
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  _labelFor(item.fileType),
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.titleMedium,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '${_formatDate(item.createdAt)} 进来 · 来源 ${item.source}',
                  style: PartnerTypography.monoNum(
                    tokens.textSecondary,
                    size: PartnerTypography.bodySmall,
                    weight: FontWeight.w400,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 类型图标走全应用唯一映射（契约 §8.12f.1），本页不再自持一份。
  static IconData _iconFor(String fileType) => fileLibraryTypeIcon(fileType);

  /// 类型用中文说，不把 wire 值（`pdf` / `image`）直接给用户看。
  ///
  /// **闭集必须覆盖表的 CHECK 全集**：`file_library_entries_v2` 的 `file_type`
  /// 被 CHECK 约束成 `('pdf','image','html','other')` 四值。首版只写了
  /// image/pdf/text/audio/video，于是 `html` 落到 `_` 分支显示成「文件」——
  /// 详情页上「这是网页」变成了「这是文件」，用户无法判断导出的是不是原件。
  /// 2026-11-04 设备实测抓到（截图 `C:\Projects\temp\lib_detail_html.png`）。
  static String _labelFor(String fileType) => switch (fileType) {
    'image' => '图片',
    'pdf' => 'PDF',
    'html' => '网页',
    'text' => '文本',
    'audio' => '音频',
    'video' => '视频',
    'other' => '其它文件',
    _ => '文件',
  };

  static String _formatDate(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}';
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: PartnerTypography.sectionTitleOf(context.tokenColors));
}

/// 复制完整值并给一条提示。
Future<void> _copyToClipboard(
  BuildContext context,
  String value,
  String message,
) async {
  await Clipboard.setData(ClipboardData(text: value));
  if (!context.mounted) return;
  AppToast.show(context, message: message, type: ToastType.success);
}

class _KeyValue extends StatelessWidget {
  const _KeyValue({
    required this.label,
    required this.value,
    this.monoValue = false,
    this.copyValue,
  });

  static const double _labelWidth = 96;

  final String label;
  final String value;
  final bool monoValue;

  /// 给了就显示复制入口，复制的是**完整值**（`value` 是给排版用的截断态）。
  ///
  /// 只截断不复制等于这个值对用户不存在（契约 §8.12f.4）。
  final String? copyValue;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: _labelWidth,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              contextMenuBuilder: AppTextSelectionMenu.editable,
              style: monoValue
                  ? PartnerTypography.monoNum(
                      tokens.textPrimary,
                      size: PartnerTypography.bodySmall,
                      weight: FontWeight.w400,
                    )
                  : theme.textTheme.bodySmall?.copyWith(
                      color: tokens.textPrimary,
                    ),
            ),
          ),
          if (copyValue != null) ...<Widget>[
            const SizedBox(width: AppSpacing.xs),
            AppButton(
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              icon: AppIcons.copy,
              label: '复制',
              onPressed: () =>
                  _copyToClipboard(context, copyValue!, '$label已复制'),
            ),
          ],
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AppCard(
      inset: AppCardInset.compact,
      child: Text(
        text,
        style: theme.textTheme.bodySmall?.copyWith(
          color: context.tokenColors.textSecondary,
        ),
      ),
    );
  }
}

class _ImagePreviewSection extends StatefulWidget {
  const _ImagePreviewSection({
    required this.uri,
    required this.title,
    required this.storage,
  });

  final String uri;
  final String title;
  final FileStorageService storage;

  @override
  State<_ImagePreviewSection> createState() => _ImagePreviewSectionState();
}

class _ImagePreviewSectionState extends State<_ImagePreviewSection> {
  static const double _previewMaxHeight = 280;

  late Future<Uint8List?> _bytesFuture = _readBytes();
  bool _viewerOpen = false;

  Future<void> _openViewer(Uint8List bytes) async {
    if (_viewerOpen) return;
    _viewerOpen = true;
    try {
      await _LibraryPictureViewer.open(context, bytes, widget.title);
    } finally {
      _viewerOpen = false;
    }
  }

  @override
  void didUpdateWidget(covariant _ImagePreviewSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.uri != widget.uri || oldWidget.storage != widget.storage) {
      _bytesFuture = _readBytes();
    }
  }

  Future<Uint8List?> _readBytes() async {
    try {
      final Uint8List bytes = await widget.storage.readHotFile(widget.uri);
      return bytes.isEmpty ? null : bytes;
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: _bytesFuture,
      builder: (BuildContext context, AsyncSnapshot<Uint8List?> snap) {
        final Uint8List? bytes = snap.data;
        if (bytes == null || bytes.isEmpty) {
          if (snap.connectionState != ConnectionState.done) {
            return const SizedBox.shrink();
          }
          return const Padding(
            padding: EdgeInsets.only(bottom: AppSpacing.md),
            child: _Notice(text: '图片文件不在本机，暂时无法预览'),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const _SectionLabel(text: '预览'),
            const SizedBox(height: AppSpacing.sm),
            AppCard(
              key: const ValueKey<String>('library.detail.imagePreview'),
              inset: AppCardInset.none,
              semanticsLabel: '${widget.title} 图片预览，点击全屏查看',
              onTap: () => _openViewer(bytes),
              child: ClipSmoothRect(
                borderRadius: BorderRadius.circular(context.shape.card),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxHeight: _previewMaxHeight,
                  ),
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    width: double.infinity,
                    errorBuilder: (_, _, _) =>
                        const _Notice(text: '图片已损坏，无法加载缩略图'),
                  ),
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
          ],
        );
      },
    );
  }
}
