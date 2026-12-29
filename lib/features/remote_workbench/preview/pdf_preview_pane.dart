/// PDF 原生分页直览与 Office 转 PDF 降级预览面板（总方案 §2.1 #2/#3）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/palette/palette_slots.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../remote/remote_file_preview_client.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_loading_state.dart';
import 'pdf_pages_client.dart';
import 'preview_format_classifier.dart';

/// PDF / Office 转 PDF 分页预览面板。
///
/// - 走 [PdfPagesClient]（`dshpartner/pdf_pages` 原生分页渲染）；
/// - 每一页独立持有 [MemoryImage]，滑出视口 `dispose` 时立即调用
///   [PdfPagesClient.evictPageImage] 防止百页 PDF OOM；
/// - 退栈 `dispose` 时携带 `docToken` 调用 `pdfClose`，防止原生句柄泄漏与关错文档。
class PdfPreviewPane extends StatefulWidget {
  const PdfPreviewPane({
    super.key,
    required this.client,
    required this.sessionId,
    required this.path,
    this.isOfficeSource = false,
    this.initialLocalFile,
    this.pdfClient,
    this.onLocalFileReady,
    this.onSaveToDownloads,
    this.onOpenExternal,
  });

  final RemoteFilePreviewClient client;
  final String sessionId;
  final String path;
  final bool isOfficeSource;
  final File? initialLocalFile;
  final PdfPagesClient? pdfClient;
  final ValueChanged<File>? onLocalFileReady;
  final VoidCallback? onSaveToDownloads;
  final VoidCallback? onOpenExternal;

  @override
  State<PdfPreviewPane> createState() => _PdfPreviewPaneState();
}

class _PdfPreviewPaneState extends State<PdfPreviewPane> {
  late final PdfPagesClient _pdfClient = widget.pdfClient ?? PdfPagesClient();

  bool _loading = true;
  String? _statusText;
  String? _errorTitle;
  String? _errorDetail;
  bool _canFallbackExternal = false;
  File? _pdfFile;
  PdfDocumentDescriptor? _descriptor;
  List<String> _missingFonts = const <String>[];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    final String? token = _descriptor?.docToken;
    if (token != null && token.isNotEmpty) {
      unawaited(_pdfClient.pdfClose(docToken: token));
    }
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _errorTitle = null;
      _errorDetail = null;
      _canFallbackExternal = false;
      _statusText = widget.isOfficeSource ? '正在由电脑端转为文档视图...' : '正在准备文档...';
    });
    try {
      final File file;
      List<String> missingFonts = const <String>[];
      if (widget.initialLocalFile != null && !widget.isOfficeSource) {
        file = widget.initialLocalFile!;
      } else {
        final Directory base = await getTemporaryDirectory();
        final Directory cacheDir = Directory(
          '${base.path}/dshpartner_preview_pdf',
        );
        if (widget.isOfficeSource) {
          final ({File pdfFile, List<String> missingFonts}) converted =
              await widget.client.renderOfficeToPdfFile(
                widget.sessionId,
                widget.path,
                cacheDir: cacheDir,
                onProgress: (int got, int? total) {
                  if (!mounted) return;
                  final String progress = total != null && total > 0
                      ? '${((got * 100) / total).clamp(0, 100).round()}%'
                      : formatPreviewFileSize(got);
                  setState(() => _statusText = '正在拉取转换结果 ($progress)...');
                },
              );
          file = converted.pdfFile;
          missingFonts = converted.missingFonts;
        } else {
          file = await widget.client.materializeToFile(
            widget.sessionId,
            widget.path,
            cacheDir: cacheDir,
            onProgress: (int got, int? total) {
              if (!mounted) return;
              final String progress = total != null && total > 0
                  ? '${((got * 100) / total).clamp(0, 100).round()}%'
                  : formatPreviewFileSize(got);
              setState(() => _statusText = '正在读取文档 ($progress)...');
            },
          );
        }
      }
      widget.onLocalFileReady?.call(file);
      final PdfDocumentDescriptor info = await _pdfClient.pdfInfo(file.path);
      if (!mounted) {
        unawaited(_pdfClient.pdfClose(docToken: info.docToken));
        return;
      }
      setState(() {
        _pdfFile = file;
        _descriptor = info;
        _missingFonts = missingFonts;
        _loading = false;
      });
    } on RemoteFilePreviewException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorTitle = error.code == 'OFFICE_CONVERTER_UNAVAILABLE'
            ? '电脑端暂未安装文档转换环境'
            : '文档暂时无法直接打开';
        _errorDetail = error.message;
        _canFallbackExternal = error.fallbackExternal;
      });
    } on MissingPluginException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorTitle = '当前设备不支持内置文档分页';
        _errorDetail = '你可以保存后使用手机上的其他应用查看。';
        _canFallbackExternal = true;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorTitle = '文档读取失败';
        _errorDetail = '文件可能已损坏或电脑连接已中断，可以稍后重试或用其他应用打开。';
        _canFallbackExternal = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    if (_loading) {
      return AppLoadingState(message: _statusText ?? '正在加载文档...');
    }
    if (_errorTitle != null || _descriptor == null || _pdfFile == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: AppEmptyState(
            icon: AppIcons.fileDoc,
            title: _errorTitle ?? '无法打开该文档',
            description: _errorDetail ?? '请稍后重试，或保存到手机后用其他应用打开。',
            primaryActionLabel:
                _canFallbackExternal && widget.onOpenExternal != null
                ? '用其他应用打开'
                : '重新加载',
            onPrimaryAction:
                _canFallbackExternal && widget.onOpenExternal != null
                ? widget.onOpenExternal
                : _load,
            secondaryActionLabel: widget.onSaveToDownloads != null
                ? '保存到下载'
                : null,
            onSecondaryAction: widget.onSaveToDownloads,
          ),
        ),
      );
    }

    final PdfDocumentDescriptor doc = _descriptor!;
    if (doc.pages.isEmpty) {
      return const Center(
        child: AppEmptyState(
          icon: AppIcons.fileDoc,
          title: '文档内容为空',
          description: '这份文档没有可展示的页面。',
        ),
      );
    }

    return Column(
      children: <Widget>[
        if (_missingFonts.isNotEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.xs,
            ),
            color: tokens.surfaceRaised,
            child: Text(
              '部分原文档字体未在电脑端安装，版式可能略有差异。',
              style: PartnerTypography.metricLabel.copyWith(
                color: tokens.textSecondary,
              ),
            ),
          ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            itemCount: doc.pages.length,
            itemBuilder: (BuildContext context, int index) {
              return Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.md),
                child: _PdfPageTile(
                  key: ValueKey<String>('${doc.docToken}:$index'),
                  pdfClient: _pdfClient,
                  filePath: _pdfFile!.path,
                  docToken: doc.docToken,
                  pageIndex: index,
                  totalPages: doc.pages.length,
                  metric: doc.pages[index],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _PdfPageTile extends StatefulWidget {
  const _PdfPageTile({
    super.key,
    required this.pdfClient,
    required this.filePath,
    required this.docToken,
    required this.pageIndex,
    required this.totalPages,
    required this.metric,
  });

  final PdfPagesClient pdfClient;
  final String filePath;
  final String docToken;
  final int pageIndex;
  final int totalPages;
  final PdfPageMetric metric;

  @override
  State<_PdfPageTile> createState() => _PdfPageTileState();
}

class _PdfPageTileState extends State<_PdfPageTile> {
  MemoryImage? _image;
  bool _failed = false;
  int _requestedWidth = 0;

  @override
  void dispose() {
    PdfPagesClient.evictPageImage(_image);
    _image = null;
    super.dispose();
  }

  Future<void> _ensureLoaded(int pixelWidth) async {
    if (_requestedWidth == pixelWidth && (_image != null || _failed)) return;
    _requestedWidth = pixelWidth;
    try {
      final Uint8List bytes = await widget.pdfClient.pdfPage(
        widget.filePath,
        page: widget.pageIndex,
        width: pixelWidth,
        docToken: widget.docToken,
      );
      if (!mounted) return;
      final MemoryImage next = MemoryImage(bytes);
      final MemoryImage? previous = _image;
      setState(() {
        _image = next;
        _failed = false;
      });
      if (previous != null) PdfPagesClient.evictPageImage(previous);
    } on Object {
      if (!mounted) return;
      setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final double radius = PaletteShape.of(context).radiusMd;
    final double dpr = MediaQuery.of(context).devicePixelRatio;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double logicalWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 360;
        final int targetPx = (logicalWidth * dpr).round().clamp(480, 1600);
        if (_requestedWidth != targetPx) {
          scheduleMicrotask(() => _ensureLoaded(targetPx));
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            AspectRatio(
              aspectRatio: widget.metric.aspectRatio.clamp(0.35, 3.0),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: tokens.surfaceCard,
                  borderRadius: BorderRadius.circular(radius),
                  border: Border.all(color: tokens.dividerLine),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(radius),
                  child: _image != null
                      ? Image(image: _image!, fit: BoxFit.contain)
                      : _failed
                      ? Center(
                          child: Text(
                            '第 ${widget.pageIndex + 1} 页渲染失败',
                            style: PartnerTypography.metricLabel.copyWith(
                              color: tokens.textSecondary,
                            ),
                          ),
                        )
                      : const Center(
                          child: SizedBox(
                            width: AppSpacing.xl,
                            height: AppSpacing.xl,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              '第 ${widget.pageIndex + 1} / ${widget.totalPages} 页',
              textAlign: TextAlign.center,
              style: PartnerTypography.metricLabel.copyWith(
                color: tokens.textTertiary,
              ),
            ),
          ],
        );
      },
    );
  }
}
