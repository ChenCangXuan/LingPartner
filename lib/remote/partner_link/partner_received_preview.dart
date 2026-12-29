import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../features/remote_workbench/preview/pdf_preview_pane.dart';
import '../../features/remote_workbench/preview/preview_format_classifier.dart';
import '../../features/remote_workbench/preview/sheet_table_pane.dart';
import '../../features/remote_workbench/remote_long_text_page.dart';
import '../../services/file_library/file_open_channel.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import '../remote_file_preview_client.dart';
import 'partner_received_store.dart';

/// 仅查看手机上已核验的那一版。没有远程会话、工作区路径、外链加载或引用入口。
class PartnerReceivedPreview extends StatefulWidget {
  const PartnerReceivedPreview({
    super.key,
    required this.file,
    required this.store,
    required this.revision,
    required this.initialRevision,
  });

  final PartnerReceivedFile file;
  final PartnerReceivedStore store;
  final ValueListenable<int> revision;
  final int initialRevision;

  @override
  State<PartnerReceivedPreview> createState() => _PartnerReceivedPreviewState();
}

class _PartnerReceivedPreviewState extends State<PartnerReceivedPreview> {
  late Future<({File file, Uint8List data})> _reading = widget.store.open(
    widget.file,
  );
  // 只用面板的 initialLocalFile 分支，不装配任何客户端或下载代理。
  final _local = RemoteFilePreviewClient();
  bool _opening = false;

  bool get _current =>
      mounted && widget.revision.value == widget.initialRevision;

  Future<void> _external() async {
    if (!_current || _opening) return;
    _opening = true;
    try {
      final agreed = await AppConfirmDialog.show(
        context,
        title: '用其他应用打开？',
        content: '所选应用将能读取这份成品的副本。',
        confirmLabel: '继续打开',
      );
      if (agreed != true || !_current) return;
      final source = await widget.store.open(widget.file);
      if (!mounted || !_current || ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      final result = await FileOpenChannel().openFile(
        source.file.path,
        title: widget.file.name,
      );
      if (mounted && _current && !result.ok) {
        AppToast.show(
          context,
          message: result.message,
          type: ToastType.warning,
        );
      }
    } on Object {
      if (mounted && _current) {
        AppToast.show(context, message: '无法核验这份本机文件。', type: ToastType.warning);
      }
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: widget.revision,
    builder: (context, revision, _) {
      if (revision != widget.initialRevision) {
        return const PrimaryPageScaffold(
          title: '电脑成品',
          showBack: true,
          contentPadding: PageInset.pageMargin,
          body: Center(child: Text('账号已变化，请返回后重新打开。')),
        );
      }
      return FutureBuilder<({File file, Uint8List data})>(
        future: _reading,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return _page(const AppLoadingState(message: '正在核验本机文件'));
          }
          if (snapshot.hasError) {
            return _page(
              _message(
                '文件已变动、缺失或无法核验。请检查本机文件，或让电脑重新发送。',
                '重试',
                () => setState(() {
                  _reading = widget.store.open(widget.file);
                }),
              ),
            );
          }
          final content = snapshot.requireData;
          return _preview(content.file, content.data);
        },
      );
    },
  );

  Widget _preview(File source, Uint8List data) {
    final file = widget.file;
    final format = classifyPreviewFormat(file.name);
    switch (format) {
      case PreviewFormat.markdown:
      case PreviewFormat.code:
      case PreviewFormat.html:
      case PreviewFormat.svg:
      case PreviewFormat.mermaid:
        // 文稿按原文显示，文件中的链接、图片引用和脚本均不执行。
        final String text;
        try {
          text = utf8.decode(data);
        } on FormatException {
          return _unsupported('文稿编码暂不支持。');
        }
        if (text.length <= 65536) {
          return RemoteLongTextPage(
            title: file.name,
            text: text,
            subtitle: file.title,
            monospace: false,
          );
        }
        return _page(_LargeText(text), external: true);
      case PreviewFormat.spreadsheet:
      case PreviewFormat.csv:
        return _page(
          SheetTablePane(
            client: _local,
            sessionId: '',
            path: file.name,
            initialLocalFile: source,
            isSpreadsheet: format == PreviewFormat.spreadsheet,
            onOpenExternal: _external,
          ),
          external: true,
        );
      case PreviewFormat.pdf:
        return _page(
          PdfPreviewPane(
            client: _local,
            sessionId: '',
            path: file.name,
            initialLocalFile: source,
            onOpenExternal: _external,
          ),
          external: true,
        );
      case PreviewFormat.image:
        return _page(
          InteractiveViewer(
            child: Center(
              child: Image.memory(
                data,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) =>
                    _message('图片无法预览。', '用其他应用打开', _external),
              ),
            ),
          ),
          external: true,
        );
      default:
        return _unsupported('这种文件暂不支持在应用内预览。');
    }
  }

  Widget _unsupported(String reason) => _page(
    _message(
      '${widget.file.name}\n${formatPreviewFileSize(widget.file.bytes)}\n$reason',
      '用其他应用打开',
      _external,
    ),
  );

  Widget _page(Widget body, {bool external = false}) => PrimaryPageScaffold(
    title: widget.file.name,
    showBack: true,
    // 预览面板各自处理留白与表格滚动。
    contentPadding: PageInset.none,
    menuItems: [
      if (external)
        AppOverflowMenuItem(
          icon: AppIcons.externalLink,
          label: '用其他应用打开',
          onTap: _external,
        ),
    ],
    body: body,
  );

  Widget _message(String message, String label, VoidCallback onTap) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: AppSpacing.lg),
          AppButton(
            label: label,
            onPressed: onTap,
            variant: AppButtonVariant.secondary,
          ),
        ],
      ),
    ),
  );
}

/// 长稿分段排版，超长单行也能读到末尾，避免一次布局整份文稿。
class _LargeText extends StatelessWidget {
  _LargeText(String text) : sections = _split(text);
  final List<String> sections;

  static List<String> _split(String text) {
    final sections = <String>[];
    var start = 0;
    while (text.length - start > 4096) {
      var end = start + 4096;
      final line = text.lastIndexOf('\n', end);
      if (line > start + 2048) {
        end = line + 1;
      } else if ((text.codeUnitAt(end) & 0xfc00) == 0xdc00) {
        end--;
      }
      sections.add(text.substring(start, end));
      start = end;
    }
    sections.add(text.substring(start));
    return sections;
  }

  @override
  Widget build(BuildContext context) => SelectionArea(
    child: ListView.builder(
      padding: const EdgeInsets.all(AppSpacing.pageMargin),
      itemCount: sections.length,
      itemBuilder: (context, i) =>
          Text(sections[i], style: context.textTheme.bodyLarge),
    ),
  );
}
