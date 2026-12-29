/// 全场景 12 格式应用内文件直览统一页面（总方案 §2.1）。
library;

import '../../../widgets/common/app_choice_field.dart';

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart'
    show
        DshWorkspaceWatchChange,
        DshWorkspaceWatchFrame,
        DshWorkspaceWatchReady;
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../remote/remote_file_preview_client.dart';
import '../../../services/file_library/file_open_channel.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../models/remote_file_preview_request.dart' show PreviewEntryRequest;
import 'html_svg_mermaid_preview.dart';
import 'image_media_preview_pane.dart';
import 'image_snapshots.dart';
import 'pdf_pages_client.dart';
import 'pdf_preview_pane.dart';
import 'preview_format_classifier.dart';
import 'remote_file_preview_error.dart';
import 'sheet_table_pane.dart';
import 'text_markdown_preview_pane.dart';
import 'zip_archive_pane.dart';
import 'zip_archive_reader.dart';

/// 统一启动入口：供远控聊天流、附件卡片、文件树与工作台驾驶舱一键拉起全格式应用内直览。
abstract final class RemoteFilePreviewLauncher {
  /// 拉起统一 12 格式应用内文件预览页。
  static Future<void> openRemoteFilePreview(
    BuildContext context, {
    required RemoteFilePreviewClient client,
    required PreviewEntryRequest request,
    ImageSnapshots? imageSnapshots,
    PdfPagesClient? pdfClient,
    PreviewFileActionsChannel? actionsChannel,
  }) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => RemoteFilePreviewPage(
          client: client,
          request: request,
          imageSnapshots: imageSnapshots,
          pdfClient: pdfClient,
          actionsChannel: actionsChannel,
        ),
      ),
    );
  }

  /// 一键打开独立的 Mermaid 渲染图表页。
  static Future<void> openMermaidPreview(
    BuildContext context, {
    required String source,
    String title = '图表预览',
  }) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => MermaidPreviewPage(source: source, title: title),
      ),
    );
  }
}

/// 统一 12 格式远控文件预览页。
class RemoteFilePreviewPage extends StatefulWidget {
  const RemoteFilePreviewPage({
    super.key,
    required this.client,
    required this.request,
    this.imageSnapshots,
    this.pdfClient,
    this.actionsChannel,
    this.reloadDebounce = const Duration(milliseconds: 350),
    this.onWebReloadedForTesting,
    this.webViewBuilderForTesting,
  });

  final RemoteFilePreviewClient client;
  final PreviewEntryRequest request;
  final ImageSnapshots? imageSnapshots;
  final PdfPagesClient? pdfClient;
  final PreviewFileActionsChannel? actionsChannel;
  final Duration reloadDebounce;
  final ValueChanged<int>? onWebReloadedForTesting;
  final Widget Function(
    BuildContext context,
    int generation,
    VoidCallback simulateRendererGone,
  )?
  webViewBuilderForTesting;

  @override
  State<RemoteFilePreviewPage> createState() => _RemoteFilePreviewPageState();
}

class _RemoteFilePreviewPageState extends State<RemoteFilePreviewPage> {
  late final PreviewFileActionsChannel _actions =
      widget.actionsChannel ?? PreviewFileActionsChannel();

  File? _materializedFile;
  bool _extractingArchiveEntry = false;
  String? _extractError;

  /// HTML 渲染效果 / 源码视图切换。
  bool _htmlShowSource = false;

  /// SVG 三态底色切换（浅色底 / 深色底 / 透明棋盘格）。
  SvgPreviewBackdrop _svgBackdrop = SvgPreviewBackdrop.light;

  /// Excel 遇加密/异常时自动切为电脑端 PDF 降级。
  bool _spreadsheetFallbackPdf = false;

  /// 文件保存自动刷新递增版本号（监听 `workspaceFiles/changes` 触发原地重刷）。
  late int _liveRevision = widget.request.revision;
  StreamSubscription<DshWorkspaceWatchFrame>? _fileWatchSub;
  Timer? _reloadDebounceTimer;
  bool _fileWatchReady = false;

  PreviewFormat get _effectiveFormat {
    if (widget.request.mermaidSource != null) return PreviewFormat.mermaid;
    if (_spreadsheetFallbackPdf) return PreviewFormat.office;
    final String targetPath =
        widget.request.archiveEntryPath ?? widget.request.path;
    return classifyPreviewFormat(targetPath, mimeType: widget.request.mimeType);
  }

  /// 顶栏标题：优先用上层给的可读名，其次用文件名。
  ///
  /// 上层给的 `displayName` 可能是一整条路径（Worker 上报交付物时
  /// `value` 允许写成路径），这里统一收成末段文件名，避免顶栏出现
  /// `AgentTasks/2026-12-11-xxx.md` 这种串。
  String get _effectiveTitle {
    final String? display = widget.request.displayName?.trim();
    if (display != null && display.isNotEmpty) return previewBaseName(display);
    final String? label = widget.request.label?.trim();
    if (label != null && label.isNotEmpty) return previewBaseName(label);
    final String target =
        widget.request.archiveEntryPath ?? widget.request.path;
    return previewBaseName(target);
  }

  @override
  void initState() {
    super.initState();
    _materializedFile = widget.request.initialLocalFile;
    if (widget.request.archivePath != null &&
        widget.request.archiveEntryPath != null &&
        _materializedFile == null) {
      unawaited(_extractArchiveEntry());
    }
    _subscribeFileChangesIfApplicable();
  }

  @override
  void dispose() {
    _reloadDebounceTimer?.cancel();
    _reloadDebounceTimer = null;
    unawaited(_fileWatchSub?.cancel());
    _fileWatchSub = null;
    super.dispose();
  }

  void _subscribeFileChangesIfApplicable() {
    if (widget.request.archivePath != null ||
        widget.request.mermaidSource != null) {
      return;
    }
    final PreviewFormat format = _effectiveFormat;
    if (format != PreviewFormat.html &&
        format != PreviewFormat.svg &&
        format != PreviewFormat.code &&
        format != PreviewFormat.markdown) {
      return;
    }
    final String watchPath = widget.request.path.trim();
    if (watchPath.isEmpty || widget.request.sessionId.trim().isEmpty) {
      return;
    }
    _fileWatchSub = widget.client
        .watchFileChanges(widget.request.sessionId, watchPath)
        .listen(
          (DshWorkspaceWatchFrame frame) {
            if (!mounted) return;
            switch (frame) {
              case DshWorkspaceWatchReady():
                if (_fileWatchReady) _scheduleAutoReload();
                _fileWatchReady = true;
              case DshWorkspaceWatchChange(absent: false):
                _scheduleAutoReload();
              case DshWorkspaceWatchChange(absent: true):
                break;
            }
          },
          onError: (Object _) {},
          cancelOnError: true,
        );
  }

  void _scheduleAutoReload() {
    _reloadDebounceTimer?.cancel();
    if (widget.reloadDebounce <= Duration.zero) {
      _bumpLiveRevision();
      return;
    }
    _reloadDebounceTimer = Timer(widget.reloadDebounce, _bumpLiveRevision);
  }

  void _bumpLiveRevision() {
    if (!mounted) return;
    setState(() {
      _materializedFile = null;
      _liveRevision++;
    });
  }

  Future<void> _extractArchiveEntry() async {
    setState(() {
      _extractingArchiveEntry = true;
      _extractError = null;
    });
    try {
      final Uint8List bytes = await widget.client.readArchiveEntry(
        widget.request.sessionId,
        archivePath: widget.request.archivePath!,
        entryPath: widget.request.archiveEntryPath!,
      );
      final Directory base = await getTemporaryDirectory();
      final Directory dir = Directory('${base.path}/dshpartner_preview_zip');
      await dir.create(recursive: true);
      final String name = previewBaseName(widget.request.archiveEntryPath!)
          .replaceAll(RegExp(r'[^A-Za-z0-9._\-\u4e00-\u9fff]'), '_');
      final File out = File(
        '${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$name',
      );
      await out.writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      setState(() {
        _materializedFile = out;
        _extractingArchiveEntry = false;
      });
    } on RemoteFilePreviewException catch (error) {
      if (!mounted) return;
      setState(() {
        _extractingArchiveEntry = false;
        _extractError = error.message;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _extractingArchiveEntry = false;
        _extractError = '压缩包内的文件读取失败，请检查电脑连接后重试。';
      });
    }
  }

  Future<File?> _ensureLocalFileForAction() async {
    if (_materializedFile != null && await _materializedFile!.exists()) {
      return _materializedFile;
    }
    try {
      final Directory base = await getTemporaryDirectory();
      final Directory dir = Directory(
        '${base.path}/dshpartner_preview_actions',
      );
      final File file = await widget.client.materializeToFile(
        widget.request.sessionId,
        widget.request.path,
        cacheDir: dir,
      );
      _materializedFile = file;
      return file;
    } on Object catch (error) {
      if (mounted) {
        AppToast.show(
          context,
          message: describeRemotePreviewError(error, fallback: '文件尚未准备好，请稍后重试'),
          type: ToastType.error,
        );
      }
      return null;
    }
  }

  Future<void> _handleSaveToDownloads() async {
    final File? file = await _ensureLocalFileForAction();
    if (file == null || !mounted) return;
    final String fileName = previewBaseName(
      widget.request.archiveEntryPath ?? widget.request.path,
    );
    final FileOpenResult res = await _actions.saveToDownloads(
      file.path,
      fileName: fileName,
      mime: previewMimeTypeOf(fileName),
    );
    if (!mounted) return;
    if (res.ok) {
      AppToast.show(context, message: '已保存到手机下载目录');
    } else {
      AppToast.show(context, message: '保存失败，请检查存储权限', type: ToastType.error);
    }
  }

  Future<void> _handleShareFile() async {
    final File? file = await _ensureLocalFileForAction();
    if (file == null || !mounted) return;
    final String fileName = previewBaseName(
      widget.request.archiveEntryPath ?? widget.request.path,
    );
    final FileOpenResult res = await _actions.shareFile(
      file.path,
      title: _effectiveTitle,
      mime: previewMimeTypeOf(fileName),
    );
    if (!mounted) return;
    if (!res.ok) {
      AppToast.show(context, message: '暂时无法唤起分享面板', type: ToastType.error);
    }
  }

  Future<void> _handleOpenExternal() async {
    final File? file = await _ensureLocalFileForAction();
    if (file == null || !mounted) return;
    if (widget.request.onOpenExternalPath != null) {
      await widget.request.onOpenExternalPath!(file.path);
      return;
    }
    final FileOpenResult res = await _actions.openExternal(
      file.path,
      title: _effectiveTitle,
    );
    if (!mounted) return;
    if (!res.ok) {
      AppToast.show(
        context,
        message: res.code == FileOpenCode.noHandler
            ? '手机上没有能打开此类文件的应用'
            : '暂时无法用其他应用打开',
        type: ToastType.warning,
      );
    }
  }

  List<AppOverflowMenuItem> _buildMenuItems(PreviewFormat format) {
    final List<AppOverflowMenuItem> items = <AppOverflowMenuItem>[];
    if (format == PreviewFormat.html) {
      items.add(
        AppOverflowMenuItem(
          icon: _htmlShowSource ? AppIcons.globe : AppIcons.code,
          label: _htmlShowSource ? '切换为渲染效果' : '查看页面源码',
          onTap: () => setState(() => _htmlShowSource = !_htmlShowSource),
        ),
      );
    } else if (format == PreviewFormat.svg) {
      items.add(
        AppOverflowMenuItem(
          icon: AppIcons.appearance,
          label: '切换背景底色',
          onTap: _cycleSvgBackdrop,
        ),
      );
    }
    if (widget.request.mermaidSource == null) {
      items.addAll(<AppOverflowMenuItem>[
        AppOverflowMenuItem(
          icon: AppIcons.download,
          label: '保存到下载',
          dividerBefore: items.isNotEmpty,
          onTap: () => unawaited(_handleSaveToDownloads()),
        ),
        AppOverflowMenuItem(
          icon: AppIcons.share,
          label: '分享文件',
          onTap: () => unawaited(_handleShareFile()),
        ),
        AppOverflowMenuItem(
          icon: AppIcons.externalLink,
          label: '用其他应用打开',
          onTap: () => unawaited(_handleOpenExternal()),
        ),
      ]);
    }
    return items;
  }

  void _cycleSvgBackdrop() {
    setState(() {
      _svgBackdrop = switch (_svgBackdrop) {
        SvgPreviewBackdrop.light => SvgPreviewBackdrop.dark,
        SvgPreviewBackdrop.dark => SvgPreviewBackdrop.checker,
        SvgPreviewBackdrop.checker => SvgPreviewBackdrop.light,
      };
    });
  }

  Widget? _buildFormatBar(PreviewFormat format, PartnerTokenColors tokens) {
    if (format == PreviewFormat.html) {
      return Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: tokens.surfaceRaised,
          border: Border(bottom: BorderSide(color: tokens.dividerSubtle)),
        ),
        child: Row(
          children: <Widget>[
            AppChoicePill(
              label: const Text('渲染效果'),
              selected: !_htmlShowSource,
              onSelected: (_) => setState(() => _htmlShowSource = false),
            ),
            const SizedBox(width: AppSpacing.sm),
            AppChoicePill(
              label: const Text('源码'),
              selected: _htmlShowSource,
              onSelected: (_) => setState(() => _htmlShowSource = true),
            ),
          ],
        ),
      );
    }
    if (format == PreviewFormat.svg) {
      return Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: tokens.surfaceRaised,
          border: Border(bottom: BorderSide(color: tokens.dividerSubtle)),
        ),
        child: Row(
          children: <Widget>[
            AppChoicePill(
              label: const Text('浅色底'),
              selected: _svgBackdrop == SvgPreviewBackdrop.light,
              onSelected: (_) =>
                  setState(() => _svgBackdrop = SvgPreviewBackdrop.light),
            ),
            const SizedBox(width: AppSpacing.xs),
            AppChoicePill(
              label: const Text('深色底'),
              selected: _svgBackdrop == SvgPreviewBackdrop.dark,
              onSelected: (_) =>
                  setState(() => _svgBackdrop = SvgPreviewBackdrop.dark),
            ),
            const SizedBox(width: AppSpacing.xs),
            AppChoicePill(
              label: const Text('透明棋盘格'),
              selected: _svgBackdrop == SvgPreviewBackdrop.checker,
              onSelected: (_) =>
                  setState(() => _svgBackdrop = SvgPreviewBackdrop.checker),
            ),
          ],
        ),
      );
    }
    return null;
  }

  /// 打开文档正文里点到的文件：叠一层同款预览页，返回即回到原文档。
  ///
  /// 裸文件名（正文里只写了 `code_block.dart`）先向电脑确认确实存在，
  /// 不存在就提示一句，不把用户带进一个打不开的页面。
  Future<void> _openLinkedFile(
    String resolvedPath, {
    required bool isBare,
  }) async {
    if (isBare) {
      try {
        await widget.client.stat(widget.request.sessionId, resolvedPath);
      } on Object {
        if (!mounted) return;
        AppToast.show(context, message: '没在电脑上找到这个文件');
        return;
      }
      if (!mounted) return;
    }
    await RemoteFilePreviewLauncher.openRemoteFilePreview(
      context,
      client: widget.client,
      request: PreviewEntryRequest(
        sessionId: widget.request.sessionId,
        path: resolvedPath,
        hostId: widget.request.hostId.isNotEmpty
            ? widget.request.hostId
            : widget.client.hostId,
        turn: widget.request.turn,
        revision: _liveRevision,
        mimeType: previewMimeTypeOf(resolvedPath),
      ),
      imageSnapshots: widget.imageSnapshots,
      pdfClient: widget.pdfClient,
      actionsChannel: widget.actionsChannel,
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final PreviewFormat format = _effectiveFormat;

    if (format == PreviewFormat.mermaid &&
        widget.request.mermaidSource != null) {
      return MermaidPreviewPage(
        source: widget.request.mermaidSource!,
        title: _effectiveTitle,
      );
    }

    final Widget? formatBar = _buildFormatBar(format, tokens);

    return Scaffold(
      backgroundColor: format == PreviewFormat.image
          ? DarkroomImagePreviewPane.kDarkroomBackground
          : tokens.surfaceBase,
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: _effectiveTitle,
            leading: AppTopBarButton.back(context, liftSurface: true),
            liftMenuSurface: true,
            menuItems: _buildMenuItems(format),
            showDivider: format != PreviewFormat.image,
          ),
          ?formatBar,
          Expanded(child: _buildBody(format)),
        ],
      ),
    );
  }

  Widget _buildBody(PreviewFormat format) {
    if (_extractingArchiveEntry) {
      return const AppLoadingState(message: '正在从压缩包取出文件...');
    }
    if (_extractError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: AppEmptyState(
            icon: AppIcons.archive,
            title: '压缩包条目读取失败',
            description: _extractError!,
            primaryActionLabel: '重新读取',
            onPrimaryAction: _extractArchiveEntry,
          ),
        ),
      );
    }

    final String effectivePath =
        widget.request.archiveEntryPath ?? widget.request.path;
    final String hostId = widget.request.hostId.isNotEmpty
        ? widget.request.hostId
        : widget.client.hostId;

    switch (format) {
      case PreviewFormat.html:
      case PreviewFormat.svg:
        return WebPreviewPane(
          client: widget.client,
          sessionId: widget.request.sessionId,
          hostPath: effectivePath,
          isSvg: format == PreviewFormat.svg,
          revision: _liveRevision,
          showSource: _htmlShowSource,
          svgBackdrop: _svgBackdrop,
          initialLocalFile: _materializedFile,
          onFileMaterialized: (File f) => _materializedFile = f,
          onReloadedForTesting: widget.onWebReloadedForTesting,
          webViewBuilderForTesting: widget.webViewBuilderForTesting,
        );
      case PreviewFormat.mermaid:
        return RemoteMermaidLoader(
          client: widget.client,
          sessionId: widget.request.sessionId,
          path: effectivePath,
          initialLocalFile: _materializedFile,
        );
      case PreviewFormat.zip:
        return ZipArchivePane(
          client: widget.client,
          sessionId: widget.request.sessionId,
          archivePath: effectivePath,
          initialLocalFile: _materializedFile,
          onOpenEntry: (ZipArchiveEntry entry) {
            unawaited(
              RemoteFilePreviewLauncher.openRemoteFilePreview(
                context,
                client: widget.client,
                request: PreviewEntryRequest(
                  sessionId: widget.request.sessionId,
                  hostId: hostId,
                  path: effectivePath,
                  archivePath: effectivePath,
                  archiveEntryPath: entry.path,
                  displayName: entry.name,
                  turn: widget.request.turn,
                ),
                imageSnapshots: widget.imageSnapshots,
                pdfClient: widget.pdfClient,
                actionsChannel: _actions,
              ),
            );
          },
        );
      case PreviewFormat.pdf:
      case PreviewFormat.office:
        return PdfPreviewPane(
          client: widget.client,
          sessionId: widget.request.sessionId,
          path: effectivePath,
          isOfficeSource: format == PreviewFormat.office,
          initialLocalFile: _materializedFile,
          pdfClient: widget.pdfClient,
          onLocalFileReady: (File f) => _materializedFile = f,
          onSaveToDownloads: () => unawaited(_handleSaveToDownloads()),
          onOpenExternal: () => unawaited(_handleOpenExternal()),
        );
      case PreviewFormat.spreadsheet:
      case PreviewFormat.csv:
        return SheetTablePane(
          client: widget.client,
          sessionId: widget.request.sessionId,
          path: effectivePath,
          isSpreadsheet: format == PreviewFormat.spreadsheet,
          initialLocalFile: _materializedFile,
          onFallbackToPdf: format == PreviewFormat.spreadsheet
              ? () => setState(() => _spreadsheetFallbackPdf = true)
              : null,
          onOpenExternal: () => unawaited(_handleOpenExternal()),
        );
      case PreviewFormat.markdown:
        return MarkdownPreviewPane(
          client: widget.client,
          sessionId: widget.request.sessionId,
          path: effectivePath,
          hostId: hostId,
          turn: widget.request.turn,
          revision: _liveRevision,
          initialLocalFile: _materializedFile,
          imageSnapshots: widget.imageSnapshots,
          onOpenMermaid: (String source) {
            unawaited(
              RemoteFilePreviewLauncher.openMermaidPreview(
                context,
                source: source,
                title: '$_effectiveTitle · 图表',
              ),
            );
          },
          // 文档里写的相对路径与裸文件名可以点开：直接叠一层同款预览页，
          // 返回即回到原文档，符合「读文档时顺着链接往下看」的实际用法。
          onOpenLinkedFile: (String resolvedPath, {required bool isBare}) {
            unawaited(_openLinkedFile(resolvedPath, isBare: isBare));
          },
        );
      case PreviewFormat.code:
        return TextCodePreviewPane(
          client: widget.client,
          sessionId: widget.request.sessionId,
          path: effectivePath,
          revision: _liveRevision,
          initialLocalFile: _materializedFile,
        );
      case PreviewFormat.image:
        final List<String> paths = widget.request.galleryPaths.isNotEmpty
            ? widget.request.galleryPaths
            : <String>[effectivePath];
        return DarkroomImagePreviewPane(
          client: widget.client,
          hostId: hostId,
          sessionId: widget.request.sessionId,
          paths: paths,
          initialIndex: widget.request.initialGalleryIndex,
          turn: widget.request.turn,
          initialLocalFile: _materializedFile,
          snapshots: widget.imageSnapshots,
          onCurrentFileReady: (File f) => _materializedFile = f,
        );
      case PreviewFormat.audio:
      case PreviewFormat.video:
        return MediaPreviewPane(
          client: widget.client,
          sessionId: widget.request.sessionId,
          path: effectivePath,
          isVideo: format == PreviewFormat.video,
          initialLocalFile: _materializedFile,
          onLocalFileReady: (File f) => _materializedFile = f,
          onSaveToDownloads: () => unawaited(_handleSaveToDownloads()),
          onOpenExternal: () => unawaited(_handleOpenExternal()),
        );
      case PreviewFormat.unsupported:
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: AppEmptyState(
              icon: AppIcons.fileGeneric,
              title: '暂不支持应用内直览此格式',
              description: '你可以保存到手机下载目录，或直接调用系统其他应用打开。',
              primaryActionLabel: '用其他应用打开',
              onPrimaryAction: () => unawaited(_handleOpenExternal()),
              secondaryActionLabel: '保存到下载',
              onSecondaryAction: () => unawaited(_handleSaveToDownloads()),
            ),
          ),
        );
    }
  }
}
