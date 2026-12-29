// 输入区：待确认入口条 + 暂存附件条 + 输入胶囊（P3 笔 3，方案 §3.4）。
//
// 三段的**顺序与归属**是契约：入口条必须与输入胶囊同处一个 Padding，因为
// 这一层的高度就是消息列表的底部留白（页面侧 `_bottomComposerClearance`），
// 入口条长在外面就会把最后一条气泡压在它底下。
//
// 附件选择（拍照 / 相册 / 文件 / 资料库）也在这里：它们只产出
// `ChatStagedAttachment`，暂存列表的真源仍在页面，本文件通过
// [PartnerComposerBar.onStagedChanged] 把新列表交回去。
//
// 多模态校验不在这里（属发送路径 `_send`）：本文件只负责「选中了什么」。

import 'dart:async';
import 'dart:typed_data' show Uint8List;

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/platform/document_picker_channel.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../data/db/databases.dart';
import '../../data/partner_data_layer.dart';
import '../../remote/partner_link/partner_chat_attachment.dart';
import '../../services/file_library/attachment_pick_service.dart';
import '../../services/file_library/chat_attachment_service.dart';
import '../../widgets/common/app_bottom_sheet.dart';
import '../../widgets/common/app_sheet_content.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_chat_composer_field.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/partner_model_manager.dart' show ModelCommand;
import '../../widgets/common/partner_model_picker.dart' show PartnerModelButton;
import '../../core/tts/tts_input_surface.dart';
import 'partner_composer_context_row.dart';
import 'partner_context_anchor.dart';
import 'partner_image_preview_page.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 对话页输入区（P3 笔 3 从 `partner_conversation_page.dart` 抽出）。
///
/// 正文控制器与焦点仍由外部持有：页面要在发送后清空、把轻量层带来的草稿
/// 填进来，还要把「输入框拿到焦点了」这个事实交给在场协调器。
class PartnerComposerBar extends StatefulWidget {
  const PartnerComposerBar({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.hasInput,
    required this.multiline,
    required this.staged,
    required this.pendingHostAskCount,
    required this.onSend,
    required this.onOpenHostAskInbox,
    required this.onStagedChanged,
    required this.onHeightChanged,
    this.contextAnchor,
    this.onClearContextAnchor,
    this.documentPicker,
    this.cameraImagePicker,
    this.pickService = const AttachmentPickService(),
    this.ownerIdentity,
    this.pendingSurfaceKey,
    this.referenceSurfaceKey,
    this.inputSurfaceKey,
    this.quickTight = false,
    this.maxVisibleLines = 4,
    this.contextSourceAction,
    this.desktopStatus,
    this.models,
    this.desktopConversation = false,
    this.desktopReadOnly = false,
  });

  final TextEditingController controller;
  final FocusNode focusNode;

  /// 正文非空或已有暂存附件（驱动发送钮的可用态）。
  final bool hasInput;

  /// 正文已进多行态（胶囊圆角从全圆收成多行档）。
  final bool multiline;

  /// 暂存附件（真源在页面，本文件只读）。
  final List<ChatStagedAttachment> staged;

  /// 待确认事项件数（页面按 [pendingHostAsks] 口径算好传入）。
  final int pendingHostAskCount;

  final VoidCallback onSend;
  final VoidCallback onOpenHostAskInbox;

  /// 暂存列表变化：把新列表整份交回页面（页面据此重建发送钮态）。
  final ValueChanged<List<ChatStagedAttachment>> onStagedChanged;

  /// 本层实测高度（页面拿它做列表底部留白）。
  final ValueChanged<double> onHeightChanged;

  /// 当前挂载在输入框正上方的纯事项引用锚点（无预设追问词）。
  final PartnerContextAnchor? contextAnchor;

  /// 点击右侧关闭钮清除当前引用锚点。
  final VoidCallback? onClearContextAnchor;

  /// Marks the first actual solid surface in this dock.
  final Key? pendingSurfaceKey;
  final Key? referenceSurfaceKey;
  final Key? inputSurfaceKey;
  final bool quickTight;
  final int maxVisibleLines;
  final Widget? contextSourceAction;
  final Widget? desktopStatus;
  final ModelCommand? models;
  final bool desktopConversation;
  final bool desktopReadOnly;

  /// 注入点（**仅测试用**）：生产路径为 null，走真实通道。
  final DocumentPickerChannel? documentPicker;

  /// 注入点（**仅测试用**）：生产路径为 null，走 [ImagePicker]。
  final Future<PickedDocument?> Function()? cameraImagePicker;

  /// 相册选图入口；测试注入替身，产品走共用默认实现。
  final AttachmentPickService pickService;

  /// 当前输入栏归属的会话与伙伴（切走后回来的选择不再落到新会话上）。
  ///
  /// 选附件要等系统相册/文件选择器，期间用户可能已经切走；输入栏又是整页
  /// 复用的，只查 mounted 会把旧会话选的东西追加进新会话的暂存里。
  final String Function()? ownerIdentity;

  @override
  State<PartnerComposerBar> createState() => PartnerComposerBarState();
}

class PartnerComposerBarState extends State<PartnerComposerBar> {
  /// 量输入区高度的锚点（post-frame 里读它自己的 render box）。
  final GlobalKey _composerKey = GlobalKey();

  int _attachmentSeq = 0;

  /// 记下发起时的归属，供异步选择回来时比对。
  ///
  /// 局部不可变值随这次调用走完，不落成字段：字段会被后一次选择覆盖，
  /// 先前那次的回调回来就拿到了别人的归属，等于没判。
  String? _captureOwner() => widget.ownerIdentity?.call();

  /// 选完回来还是不是发起时那个会话与伙伴。
  bool _stillOwned(String? owner) =>
      mounted && (owner == null || widget.ownerIdentity?.call() == owner);

  /// 上一次报给页面的高度（差值小于发丝线就不重复上报）。
  double _measuredHeight = 0;

  @override
  void initState() {
    super.initState();
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(covariant PartnerComposerBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 暂存条增减、正文换行都会改变本层高度：父层每次重建后补量一次。
    _scheduleMeasure();
  }

  /// 登记一次帧末量高：父层每次重建后、以及输入胶囊尺寸动画结束时各补一次。
  void _scheduleMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncComposerHeight();
    });
  }

  /// 量一次输入区高度（回底钮让位 + 列表底部留白的唯一真源）。
  ///
  /// 放在 post-frame：布局完成后才有尺寸。差值小于发丝线就不上报，
  /// 否则每次布局都会触发一次页面重建。
  void _syncComposerHeight() {
    final BuildContext? composerContext = _composerKey.currentContext;
    if (composerContext == null) return;
    final RenderObject? render = composerContext.findRenderObject();
    if (render is! RenderBox || !render.hasSize) return;
    final double height = render.size.height;
    if ((height - _measuredHeight).abs() < AppSpacing.hairline) return;
    _measuredHeight = height;
    widget.onHeightChanged(height);
  }

  void _stageAttachment(ChatStagedAttachment attachment) {
    widget.onStagedChanged(<ChatStagedAttachment>[
      ...widget.staged,
      attachment,
    ]);
  }

  void _removeStagedAttachment(String id) {
    widget.onStagedChanged(
      widget.staged
          .where((ChatStagedAttachment a) => a.id != id)
          .toList(growable: false),
    );
  }

  Future<void> _openAttachmentPicker() async {
    if (!mounted) return;
    final String? owner = _captureOwner();
    final String? action = await AppBottomSheet.show<String>(
      context,
      title: '添加附件',
      child: Column(
        key: const ValueKey<String>('partner_attach_sheet'),
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          AppSheetRow(
            key: const ValueKey<String>('partner_attach_camera'),
            icon: AppIcons.camera,
            title: const Text('拍照'),
            subtitle: Text(
              widget.desktopConversation ? '拍摄原图并发到电脑' : '拍摄照片发送给伙伴或传给电脑工作区',
            ),
            onTap: () => Navigator.of(context).pop('camera'),
          ),
          AppSheetRow(
            key: const ValueKey<String>('partner_attach_image'),
            icon: AppIcons.image,
            title: const Text('选择图片'),
            subtitle: Text(
              widget.desktopConversation
                  ? '发送 JPG 或 PNG 原图'
                  : '从相册挑选图片（多模态模型可直接识别）',
            ),
            onTap: () => Navigator.of(context).pop('image'),
          ),
          AppSheetRow(
            key: const ValueKey<String>('partner_attach_file'),
            icon: AppIcons.fileText,
            title: const Text('选择文件'),
            subtitle: Text(
              widget.desktopConversation
                  ? 'XLSX 首张表、CSV、TSV、UTF-8 文本或 Markdown'
                  : '发送文档或代码，并在派往电脑时同步进工作区',
            ),
            onTap: () => Navigator.of(context).pop('file'),
          ),
          AppSheetRow(
            key: const ValueKey<String>('partner_attach_library'),
            icon: AppIcons.folderOpen,
            title: const Text('从资料库选择文件'),
            subtitle: const Text('复用已收藏到资料库的文件与图片'),
            onTap: () => Navigator.of(context).pop('library'),
          ),
          if (widget.desktopConversation)
            Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Text(
                PartnerChatAttachment.limits,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: context.tokenColors.textSecondary),
              ),
            ),
        ],
      ),
    );
    if (!_stillOwned(owner) || action == null) return;
    switch (action) {
      case 'camera':
        await _pickFromCamera();
      case 'image':
        if (widget.desktopConversation || widget.documentPicker != null) {
          final PickedDocument picked =
              await (widget.documentPicker ?? const DocumentPickerChannel())
                  .pickImage();
          if (!_stillOwned(owner)) return;
          _stagePickedDocument(picked);
        } else {
          await _pickImagesFromGallery();
        }
      case 'file':
        final PickedDocument picked =
            await (widget.documentPicker ?? const DocumentPickerChannel())
                .pickFile();
        if (!_stillOwned(owner)) return;
        _stagePickedDocument(picked);
      case 'library':
        await _pickFromLibrary();
    }
  }

  /// 相册选图：上限（一次 9 张）、单张体积、画质与截断说明都走共用选图入口。
  Future<void> _pickImagesFromGallery() async {
    final String? owner = _captureOwner();
    final int stagedImages = widget.staged
        .where((ChatStagedAttachment a) => a.kind == ChatAttachmentKind.image)
        .length;
    final PickedImageBatch batch = await widget.pickService.pickImages(
      alreadyStaged: stagedImages,
    );
    if (!_stillOwned(owner)) return;
    if (batch.accepted.isNotEmpty) {
      final List<ChatStagedAttachment> next = List<ChatStagedAttachment>.of(
        widget.staged,
      );
      for (final PickedImage photo in batch.accepted) {
        final String mime = ChatAttachmentService.resolveImageMime(
          mime: '',
          name: photo.name,
        );
        next.add(
          ChatStagedAttachment(
            id: 'att-${++_attachmentSeq}-${DateTime.now().microsecondsSinceEpoch}',
            kind: ChatAttachmentKind.image,
            name: photo.name,
            mime: mime,
            bytes: photo.bytes,
          ),
        );
      }
      widget.onStagedChanged(next);
    }
    final String? notice = batch.notice;
    if (notice != null) {
      // 选图是异步的：回来时页面可能已经不在，这里显式再判一次。
      if (!mounted || !_stillOwned(owner)) return;
      AppToast.show(context, message: notice, type: ToastType.hint);
    }
  }

  int get _remainingOriginalBytes => widget.staged.fold<int>(
    PartnerChatAttachment.maxBatchBytes,
    (remaining, file) =>
        file.hasInMemoryBytes ? remaining - file.bytes.length : 0,
  );

  Future<void> _pickFromCamera() async {
    final String? owner = _captureOwner();
    if (widget.cameraImagePicker != null) {
      final PickedDocument? picked = await widget.cameraImagePicker!();
      if (picked != null && _stillOwned(owner)) _stagePickedDocument(picked);
      return;
    }
    try {
      final XFile? photo = await ImagePicker().pickImage(
        source: ImageSource.camera,
        imageQuality: widget.desktopConversation ? null : 88,
        maxWidth: widget.desktopConversation ? null : 2048,
      );
      if (!_stillOwned(owner) || photo == null) return;
      if (widget.desktopConversation &&
          await photo.length() > _remainingOriginalBytes) {
        if (mounted && _stillOwned(owner)) {
          AppToast.show(
            context,
            message: PartnerChatAttachment.limits,
            type: ToastType.warning,
          );
        }
        return;
      }
      final Uint8List bytes = await photo.readAsBytes();
      if (!_stillOwned(owner) || bytes.isEmpty) return;
      final String name = photo.name.trim().isNotEmpty
          ? photo.name.trim()
          : 'camera_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final String mime = ChatAttachmentService.resolveImageMime(
        mime: photo.mimeType ?? '',
        name: name,
      );
      if (!_stillOwned(owner)) return;
      _stagePickedDocument(
        PickedDocument(
          ok: true,
          code: 'ok',
          name: name,
          mime: mime,
          bytes: bytes,
        ),
      );
    } catch (_) {
      if (!mounted) return;
      AppToast.show(context, message: '无法打开相机或读取照片', type: ToastType.warning);
    }
  }

  // 同名原件不靠大小区分。序号放在开头，长文件名省略时仍能识别。
  String _librarySubtitle(List<FileLibraryEntryV2Row> entries, int index) {
    String name(FileLibraryEntryV2Row row) {
      final raw = row.originalFileName.trim();
      return raw.isEmpty ? row.title.trim() : raw;
    }

    final entry = entries[index];
    final original = name(entry);
    final matching = entries.where((row) => name(row) == original).toList();
    if (matching.length == 1) {
      return original.isNotEmpty
          ? original
          : entry.fileType == 'image'
          ? '图片'
          : '文件';
    }
    final source = switch (entry.source) {
      'desktop-note' => '电脑笔记',
      'user' => '个人收藏',
      _ => '资料库',
    };
    final time = entry.createdAt.toLocal().toString().substring(0, 16);
    final summary = entry.summary.trim().replaceAll(RegExp(r'\s+'), ' ');
    return [
      '第 ${matching.indexOf(entry) + 1} 份',
      source,
      time,
      if (summary.isNotEmpty)
        summary
      else if (original != entry.title)
        original,
    ].join(' · ');
  }

  Future<void> _pickFromLibrary() async {
    final String? owner = _captureOwner();
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) {
      AppToast.show(context, message: '资料库尚未就绪', type: ToastType.warning);
      return;
    }
    final List<FileLibraryEntryV2Row> entries =
        await ChatAttachmentService.listLibraryEntries(layer.recordsDatabase);
    // 显式判 mounted：分析器看不穿 _stillOwned 内部，下面的 context 要用它。
    if (!mounted || !_stillOwned(owner)) return;
    if (entries.isEmpty) {
      AppToast.show(context, message: '资料库里还没有可用文件', type: ToastType.info);
      return;
    }
    final FileLibraryEntryV2Row? chosen =
        await AppCenterDialog.showWithTitle<FileLibraryEntryV2Row>(
          context,
          title: '从资料库选择文件',
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxHeight: PartnerChatMetrics.attachmentLibraryDialogMaxHeight,
            ),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: entries.length,

              itemBuilder: (BuildContext ctx, int index) {
                final FileLibraryEntryV2Row entry = entries[index];
                final bool isImg = entry.fileType == 'image';
                final subtitle = _librarySubtitle(entries, index);
                return AppSheetRow(
                  leading: Icon(
                    isImg ? AppIcons.image : AppIcons.fileText,
                    size: AppIconSize.md,
                    color: ctx.tokenColors.textSecondary,
                  ),
                  title: Text(
                    entry.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () => Navigator.of(ctx).pop(entry),
                );
              },
            ),
          ),
        );
    if (!_stillOwned(owner) || chosen == null) return;
    final ChatStagedAttachment? staged =
        await ChatAttachmentService.loadFromLibraryEntry(
          chosen,
          originalLimit: widget.desktopConversation
              ? _remainingOriginalBytes
              : null,
        );
    if (!_stillOwned(owner)) return;
    if (staged == null) {
      if (!mounted || !_stillOwned(owner)) return;
      AppToast.show(
        context,
        message: widget.desktopConversation
            ? '请确认原件可读，附件合计不能超过 10 MiB'
            : '这个资料库条目缺少可用文件正文',
        type: ToastType.warning,
      );
      return;
    }
    _stageAttachment(staged);
  }

  void _stagePickedDocument(PickedDocument picked) {
    if (!mounted) return;
    if (!picked.ok) {
      if (!picked.isCancelled) {
        AppToast.show(
          context,
          message: widget.desktopConversation && picked.code == 'too_large'
              ? PartnerChatAttachment.limits
              : picked.message,
          type: ToastType.warning,
        );
      }
      return;
    }
    final Uint8List? bytes = picked.bytes;
    if (bytes == null || bytes.isEmpty) {
      AppToast.show(context, message: '这个文件是空的', type: ToastType.warning);
      return;
    }
    if (widget.desktopConversation && bytes.length > _remainingOriginalBytes) {
      AppToast.show(
        context,
        message: PartnerChatAttachment.limits,
        type: ToastType.warning,
      );
      return;
    }
    final bool isImg =
        picked.isImage ||
        ChatAttachmentService.looksLikeImage(
          mime: picked.mime,
          name: picked.name,
        );
    final String name = picked.name.trim().isNotEmpty
        ? picked.name.trim()
        : (isImg
              ? 'image_${++_attachmentSeq}.jpg'
              : 'file_${++_attachmentSeq}.bin');
    final String mime = isImg
        ? ChatAttachmentService.resolveImageMime(mime: picked.mime, name: name)
        : (picked.mime.trim().isNotEmpty
              ? picked.mime.trim()
              : 'application/octet-stream');
    final String? extracted = isImg || widget.desktopConversation
        ? null
        : ChatAttachmentService.extractReadableText(
            bytes: bytes,
            name: name,
            mime: mime,
          );
    _stageAttachment(
      ChatStagedAttachment(
        id: 'att-${++_attachmentSeq}-${DateTime.now().microsecondsSinceEpoch}',
        kind: isImg ? ChatAttachmentKind.image : ChatAttachmentKind.file,
        name: name,
        mime: widget.desktopConversation ? picked.mime : mime,
        bytes: bytes,
        extractedText: extracted,
      ),
    );
  }

  String _stagedFileLabel(int index) {
    final name = widget.staged[index].name;
    final sameName = widget.staged.where((file) => file.name == name);
    if (sameName.length == 1) return name;
    final earlier = widget.staged
        .take(index)
        .where((file) => file.name == name);
    return '第 ${earlier.length + 1} 份 · $name';
  }

  Widget _buildStagedAttachmentsBar(PartnerTokenColors tokens) {
    final List<PartnerPreviewImage> previewImages = <PartnerPreviewImage>[
      for (final ChatStagedAttachment att in widget.staged)
        if (att.isImage) PartnerPreviewImage(bytes: att.bytes, name: att.name),
    ];
    return SizedBox(
      height: PartnerChatMetrics.stagedAttachmentsBarHeight,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: widget.staged.length,
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.xs),
        itemBuilder: (BuildContext itemContext, int index) {
          final ChatStagedAttachment att = widget.staged[index];
          final int imageIndex = att.isImage
              ? widget.staged
                    .take(index)
                    .where((ChatStagedAttachment a) => a.isImage)
                    .length
              : -1;
          return Stack(
            key: ValueKey<String>('staged_attachment_${att.id}'),
            clipBehavior: Clip.none,
            children: <Widget>[
              if (att.isImage)
                GestureDetector(
                  onTap: () => PartnerImagePreviewPage.open(
                    itemContext,
                    images: previewImages,
                    initialIndex: imageIndex,
                  ),
                  child: ClipSmoothRect(
                    borderRadius: BorderRadius.circular(context.shape.card),
                    child: Image.memory(
                      att.bytes,
                      width: PartnerChatMetrics.stagedImageThumbSize,
                      height: PartnerChatMetrics.stagedImageThumbSize,
                      fit: BoxFit.cover,
                      cacheWidth: (PartnerChatMetrics.stagedImageThumbSize * 3)
                          .round(),
                    ),
                  ),
                )
              else
                Container(
                  height: PartnerChatMetrics.stagedFileChipHeight,
                  margin: const EdgeInsets.only(top: AppSpacing.xs),
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                  ),
                  decoration: smoothDecoration(
                    color: tokens.surfaceCard,
                    radius: context.shape.listItemRadius,
                    borderColor: context.isDarkMode
                        ? tokens.glassOverlayBorder
                        : tokens.dividerLine,
                    borderWidth: AppSpacing.dividerWidth,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(
                        AppIcons.fileText,
                        size: AppIconSize.sm,
                        color: tokens.textSecondary,
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      ConstrainedBox(
                        constraints: const BoxConstraints(
                          maxWidth: PartnerChatMetrics.stagedFileNameMaxWidth,
                        ),
                        child: Text(
                          _stagedFileLabel(index),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: tokens.textPrimary),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.md),
                    ],
                  ),
                ),
              Positioned(
                right: AppSpacing.half,
                top: att.isImage ? AppSpacing.half : AppSpacing.s1_5,
                child: GestureDetector(
                  key: ValueKey<String>('remove_staged_${att.id}'),
                  onTap: () => _removeStagedAttachment(att.id),
                  child: Container(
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
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 纯事项引用条（仅展示引用主题与关闭钮，不渲染任何预设追问词）。
  /// 输入区：**贴底悬浮的输入胶囊**（2026-11-22 W2，方案 §3.5）。
  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      // 供 `_syncComposerHeight` 量高给列表让位（层 1 的底部留白等于本层高度）。
      key: _composerKey,
      padding: EdgeInsets.fromLTRB(
        PartnerChatMetrics.pageMargin,
        widget.quickTight ? AppSpacing.xs : PartnerChatMetrics.composerGapTop,
        PartnerChatMetrics.pageMargin,
        widget.quickTight
            ? AppSpacing.xs
            : PartnerChatMetrics.composerGapBottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (widget.desktopStatus case final status?)
            // Inline suggestions can change height independently of the field
            // (e.g. a one-character edit with no change in line count).
            NotificationListener<SizeChangedLayoutNotification>(
              onNotification: (_) {
                _scheduleMeasure();
                return false;
              },
              child: SizeChangedLayoutNotifier(
                key: widget.pendingSurfaceKey,
                child: status,
              ),
            ),
          buildPartnerComposerContextRow(
            context,
            tokens,
            anchor: widget.contextAnchor,
            referenceSurfaceKey: widget.referenceSurfaceKey,
            onClear: widget.onClearContextAnchor,
            sourceAction: widget.contextSourceAction,
          ),
          // 与手机远控工作台共用同一颗输入胶囊（几何与样式的唯一真源）。
          if (!widget.desktopReadOnly)
            AppChatComposerField(
              key: widget.inputSurfaceKey,
              actionRowContent: switch (widget.models) {
                final models? => Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: PartnerModelButton(
                    key: ValueKey(models),
                    command: models,
                    desktop: false,
                  ),
                ),
                null => null,
              },
              controller: widget.controller,
              focusNode: widget.focusNode,
              hintText: '说点什么',
              hasInput: widget.hasInput,
              onSend: widget.onSend,
              fieldKey: const ValueKey<String>('partner_conversation_input'),
              attachKey: const ValueKey<String>('partner_conversation_attach'),
              attachIcon: AppIcons.paperclip,
              tooltipAttach: widget.desktopConversation ? '添加电脑对话附件' : '添加附件',
              sendKey: const ValueKey<String>('partner_conversation_send'),
              onAttach: () => unawaited(_openAttachmentPicker()),
              maxLines: widget.maxVisibleLines,
              multiline: widget.multiline,
              // 2026-12-01 用户裁定：回车不直接发送，只换行。
              submitOnEnter: false,
              header: widget.staged.isNotEmpty
                  ? _buildStagedAttachmentsBar(tokens)
                  : null,
              // 发送清空后胶囊经尺寸动画收拢：重建帧末量到的是动画起点的高度，
              // 动画结束时补量一次，列表底部留白与羽化遮罩才落回真实高度。
              onSizeAnimationEnd: _scheduleMeasure,
              // 伙伴侧完整页与快聊浮层共用这一面：同一份草稿、同一个焦点，
              // 分开登记只会让「一边收起把另一边的抑制清掉」。
              inputSurfaceId: kPartnerInputSurfaceId,
            ),
        ],
      ),
    );
  }
}
