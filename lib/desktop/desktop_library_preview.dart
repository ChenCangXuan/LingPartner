part of 'desktop_library.dart';

/// 在当前详情内核对并展示原件。切换条目或连接会销毁这个详情，停止后续分段请求。
class _SavedPreview extends StatefulWidget {
  const _SavedPreview({
    super.key,
    required this.connection,
    required this.item,
    required this.onBack,
    this.current,
  });

  final DesktopNotesConnection connection;
  final _SavedMaterial item;
  final VoidCallback? onBack;
  final bool Function()? current;

  @override
  State<_SavedPreview> createState() => _SavedPreviewState();
}

class _SavedPreviewState extends State<_SavedPreview> {
  static const _mib = 1024 * 1024;
  // 限制解码后的像素和内存；预览区大小仍由父容器决定。
  static const _maxDecodedEdge = 1920;
  late Future<Widget> _preview = _loadPreview();

  bool get _current => widget.current?.call() ?? true;

  void _ensureReadable() {
    if (!mounted) throw LocalRpcError.disconnected;
    if (!_current) throw LocalRpcError.denied;
  }

  // 重试时原件校验可能先于下次构建就结束，创建请求时立即接收错误。
  Future<Widget> _loadPreview() async {
    try {
      return await _open();
    } on Object catch (error) {
      return mounted ? _failure(error) : const SizedBox.shrink();
    }
  }

  Future<Uint8List> _read(DesktopNoteFile file) async {
    final bytes = Uint8List(file.size);
    var offset = 0;
    _ensureReadable();
    while (offset < bytes.length) {
      final remaining = bytes.length - offset;
      final length = remaining < DesktopNoteFile.chunkSize
          ? remaining
          : DesktopNoteFile.chunkSize;
      _ensureReadable();
      final reply = await widget.connection.request('library.open', {
        'attachmentId': file.id,
        'offset': offset,
        'length': length,
      });
      _ensureReadable();
      final encoded = reply['chunkBase64'];
      if (reply['offset'] is! int ||
          reply['offset'] != offset ||
          reply['eof'] != (length == remaining) ||
          encoded is! String ||
          encoded.length != ((length + 2) ~/ 3) * 4) {
        throw LocalRpcError.invalidResult;
      }
      final Uint8List chunk;
      try {
        chunk = base64Decode(encoded);
      } on FormatException {
        throw LocalRpcError.invalidResult;
      }
      if (chunk.length != length) throw LocalRpcError.invalidResult;
      bytes.setRange(offset, offset + length, chunk);
      offset += length;
    }
    if (!file.matches(bytes)) throw LocalRpcError.conflict;
    return bytes;
  }

  Future<Widget> _open() async {
    _ensureReadable();
    final item = widget.item;
    final file = item.file;
    final image = item.type == 'image';
    if (file.hash.isEmpty) return const Center(child: Text('找不到这份资料的原件'));
    if (!image && !item.table && item.type != 'text' && item.type != 'html') {
      return const Center(child: Text('暂不支持在这里预览这种格式'));
    }
    if (file.size > (image ? 8 : 1) * _mib) {
      return Center(
        child: Text(image ? '图片超过 8 MB，暂不预览。' : '这份文件超过 1 MB，暂不预览。'),
      );
    }
    final bytes = await _read(file);
    _ensureReadable();
    if (image) {
      return InteractiveViewer(
        child: Center(
          child: Image(
            image: ResizeImage(
              MemoryImage(bytes),
              width: _maxDecodedEdge,
              height: _maxDecodedEdge,
              policy: ResizeImagePolicy.fit,
            ),
            fit: BoxFit.contain,
            semanticLabel: file.name,
            errorBuilder: (_, _, _) => const Text('无法预览这张图片'),
          ),
        ),
      );
    }
    final text = await DesktopDocuments.readAttachment(
      bytes,
      workbook: item.workbook,
    );
    _ensureReadable();
    if (item.table) {
      return desktopSheetPreview(text, csv: item.extension == '.csv');
    }
    // HTML 和 Markdown 以原文呈现，不加载文内链接、图片或脚本。
    const limit = 128 * 1024;
    final truncated = text.length > limit;
    final end = truncated && (text.codeUnitAt(limit - 1) & 0xfc00) == 0xd800
        ? limit - 1
        : limit;
    return ListView(
      primary: false,
      children: [
        if (truncated) const Text('仅预览开头部分'),
        Builder(
          builder: (context) => SelectableText(
            truncated ? text.substring(0, end) : text,
            contextMenuBuilder: AppTextSelectionMenu.editable,
            style: context.textTheme.bodyLarge,
          ),
        ),
      ],
    );
  }

  Widget _failure(Object? error) {
    final message = switch (error) {
      LocalRpcError.denied => '这份资料已删除或无法访问，请刷新资料库。',
      LocalRpcError.conflict ||
      LocalRpcError.invalidResult => '原件与资料信息不一致，请刷新资料库。',
      FormatException() =>
        widget.item.workbook ? '无法读取工作簿的第一张表。' : '无法读取内容，请确认文件采用 UTF-8 编码。',
      _ => '暂时无法读取原件，请重试。',
    };
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(message, textAlign: TextAlign.center),
          if (error is! FormatException && (widget.current == null || _current))
            AppButton(
              label: '重新读取',
              iconData: AppIcons.refresh,
              variant: AppButtonVariant.neutralText,
              onPressed: () {
                final next = _loadPreview();
                setState(() {
                  _preview = next;
                });
              },
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final file = item.file;
    return DesktopDetailFrame(
      header: DesktopDetailHeader(
        title: file.name,
        leading: widget.onBack == null
            ? Icon(item.icon, color: context.tokenColors.primaryText)
            : IconButton(
                tooltip: '返回资料库',
                onPressed: widget.onBack,
                icon: const Icon(AppIcons.chevronLeft),
              ),
        caption: Wrap(
          spacing: AppSpacing.md,
          children: [
            Text(
              [
                item.workbook ? '表格 · 首张工作表' : item.label,
                if (item.ordinal > 1) '同名第 ${item.ordinal} 份',
              ].join(' · '),
            ),
            Text(
              [
                if (file.size > 0) _librarySize(file.size),
                '更新于 ${item.stamp}',
              ].join('   ·   '),
            ),
          ],
        ),
      ),
      child: DesktopDocumentSurface(
        fluid: item.table || item.type == 'image',
        child: FutureBuilder<Widget>(
          future: _preview,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            return snapshot.data ?? _failure(snapshot.error);
          },
        ),
      ),
    );
  }
}
