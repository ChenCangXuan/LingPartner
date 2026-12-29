part of 'partner_present_note.dart';

bool _document(PreviewFormat format) =>
    format == PreviewFormat.pdf ||
    format == PreviewFormat.csv ||
    format == PreviewFormat.spreadsheet;

String? _blocked(int size, PreviewFormat format) {
  const mib = 1024 * 1024;
  if (format == PreviewFormat.spreadsheet && size > 24 * mib) {
    return '工作簿超过 24 MB，请在电脑上查看';
  }
  if (_document(format) || format == PreviewFormat.image) return null;
  if (const {
    PreviewFormat.markdown,
    PreviewFormat.code,
    PreviewFormat.html,
    PreviewFormat.svg,
    PreviewFormat.mermaid,
  }.contains(format)) {
    return size > 256 * 1024 ? '文本超过 256 KB，请在电脑上查看' : null;
  }
  return '手机暂不支持这种格式，请在电脑上查看';
}

// 表格面板容许替换无效字节。配对原件先检查可见窗口的编码，保留
// UTF-16 BOM 支持，超出窗口的 UTF-8 字符不因跨边界被误判。
void _checkDelimited(Uint8List bytes) {
  const window = 2 * 1024 * 1024;
  if (bytes.length >= 2 &&
      (bytes[0] == 0xff && bytes[1] == 0xfe ||
          bytes[0] == 0xfe && bytes[1] == 0xff)) {
    if (bytes.length.isOdd || bytes.length == 2) throw const FormatException();
    return;
  }
  var end = bytes.length;
  if (end > window) {
    end = window;
    while (end < window + 3 &&
        end < bytes.length &&
        (bytes[end] & 0xc0) == 0x80) {
      end++;
    }
  }
  final text = utf8.decode(Uint8List.sublistView(bytes, 0, end));
  if (text.isEmpty || text.contains('\x00')) throw const FormatException();
}

/// 调用方已核验原件身份、版本和字节。名称只用于显示与格式识别。
/// [current] 应持续核对配对和授权，在来源页被预览覆盖时仍可调用。
/// 错误已由入口或面板提示，返回 false 时不需要再弹提示。
Future<bool> openVerifiedPartnerFile(
  BuildContext context, {
  required String name,
  required Uint8List bytes,
  required bool Function() current,
}) {
  return _previewVerifiedBytes(
    context,
    name: name,
    bytes: bytes,
    format: classifyPreviewFormat(name),
    current: current,
    onFailure: (message) => AppToast.show(
      context,
      message: message,
      type: ToastType.hint,
      replaceVisibleFor: _previewNotice,
    ),
  );
}

final _previewNotice = Object();

Future<bool> _previewVerifiedBytes(
  BuildContext context, {
  required String name,
  required Uint8List bytes,
  required PreviewFormat format,
  required bool Function() current,
  required ValueChanged<String> onFailure,
  String? noteSheetLabel,
}) async {
  if (!context.mounted) return false;
  final origin = ModalRoute.of(context);
  bool valid() {
    if (!context.mounted || origin?.isActive == false) return false;
    try {
      return current();
    } on Object {
      // 配对已释放、无法再核对授权时也停止读取。
      return false;
    }
  }

  bool ready() => valid() && origin?.isCurrent != false;
  bool fail(String message) {
    if (ready()) onFailure(message);
    return false;
  }

  if (!ready()) return false;
  final blocked = _blocked(bytes.length, format);
  if (blocked != null) return fail(blocked);
  final title = previewBaseName(name)
      .replaceAll(RegExp(r'[\x00-\x1f]'), '')
      .trim();
  if (bytes.isEmpty || title.isEmpty || title == '.' || title == '..') {
    return fail('内容不完整，暂时无法预览');
  }

  Directory? scratch;
  ImageProvider<Object>? fullImage;
  try {
    final Widget page;
    final preview = _FileReading(valid);
    if (_document(format)) {
      if (format == PreviewFormat.csv) _checkDelimited(bytes);
      final root = await getTemporaryDirectory();
      if (!ready()) return false;
      scratch = await root.createTemp('note-preview-');
      if (!ready()) return false;
      final suffix = switch (format) {
        PreviewFormat.pdf => 'pdf',
        PreviewFormat.spreadsheet => 'xlsx',
        _ => previewExtensionOf(title) == 'tsv' ? 'tsv' : 'csv',
      };
      final localName = 'preview.$suffix';
      final source = await File('${scratch.path}/$localName')
          .writeAsBytes(bytes);
      if (!ready()) return false;
      final local = RemoteFilePreviewClient();
      page = PrimaryPageScaffold(
        title: title,
        showBack: true,
        contentPadding: PageInset.none,
        body: format == PreviewFormat.pdf
            ? PdfPreviewPane(
                client: local,
                sessionId: '',
                path: localName,
                initialLocalFile: source,
                pdfClient: _ReadingPdfClient(preview),
              )
            : NotificationListener<ScrollMetricsNotification>(
                // 表头、表体才会产生横向布局通知，加载页和错误页没有表格视口。
                onNotification: (notification) {
                  if (notification.metrics.axis == Axis.horizontal) {
                    preview.didRead();
                  }
                  return false;
                },
                child: SheetTablePane(
                  client: local,
                  sessionId: '',
                  // 本地模式仅凭标签区分 TSV，实际只读 initialLocalFile。
                  path: noteSheetLabel ?? localName,
                  initialLocalFile: source,
                  isSpreadsheet: format == PreviewFormat.spreadsheet,
                ),
              ),
      );
    } else if (format == PreviewFormat.image) {
      // 与全屏查看器使用相同解码宽度，首帧解码失败时留在原处。
      final media = MediaQuery.of(context);
      final width = (media.size.width * media.devicePixelRatio * 2).round();
      fullImage = ResizeImage.resizeIfNeeded(width, null, MemoryImage(bytes));
      var broken = false;
      await precacheImage(fullImage, context, onError: (_, _) => broken = true);
      if (!ready()) return false;
      if (broken) return fail('图片损坏或格式暂不支持');
      page = PartnerImagePreviewPage(
        images: [PartnerPreviewImage(bytes: bytes, name: title)],
      );
    } else {
      final text = _display(utf8.decode(bytes));
      if (text.isEmpty || text.contains('\x00')) throw const FormatException();
      page = RemoteLongTextPage(
        title: title,
        text: text,
        monospace:
            format != PreviewFormat.markdown &&
            previewExtensionOf(title) != 'txt',
      );
    }
    if (!context.mounted || !ready()) return false;
    return await preview.show(context, page, format);
  } on FormatException {
    return fail('内容不完整或文字编码暂不支持');
  } on FileSystemException {
    return fail('无法准备预览，请检查手机剩余空间');
  } on Object {
    return fail('暂时无法预览，请稍后重试');
  } finally {
    if (fullImage != null) await fullImage.evict();
    if (scratch != null) {
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // 只清理本次创建的私有缓存，不向资料库登记，不暴露路径。
      }
    }
  }
}

/// 只跟踪本次打开的页面。来源页此时被覆盖，不能再用 isCurrent 判断授权。
class _FileReading {
  _FileReading(this._current);

  final bool Function() _current;
  bool _read = false;
  bool _revoked = false;
  bool _closing = false;

  bool get valid {
    if (!_revoked && !_current()) _revoked = true;
    return !_revoked;
  }

  void didRead() {
    if (!_closing && valid) _read = true;
  }

  Future<bool> show(
    BuildContext context,
    Widget page,
    PreviewFormat format,
  ) async {
    final navigator = Navigator.of(context);
    late final PageRoute<void> route;
    void check() {
      if (!_closing && !valid && route.isActive) {
        navigator.removeRoute(route);
      }
    }

    Widget buildPage(BuildContext _) {
      if (!valid) {
        WidgetsBinding.instance.addPostFrameCallback((_) => check());
        return const SizedBox.shrink();
      }
      if (!_document(format)) {
        WidgetsBinding.instance.addPostFrameCallback((_) => didRead());
      }
      return page;
    }

    route = format == PreviewFormat.image
        ? PageRouteBuilder<void>(
            opaque: false,
            barrierColor: DarkroomTokens.background.withValues(alpha: 0.94),
            pageBuilder: (context, _, _) => buildPage(context),
            transitionsBuilder: (_, animation, _, child) =>
                FadeTransition(opacity: animation, child: child),
          )
        : MaterialPageRoute<void>(builder: buildPage);
    if (!valid) return false;
    unawaited(
      navigator.push<void>(route).whenComplete(() {
        _closing = true;
      }),
    );
    // 授权回调本身不发通知，静止阅读时也要能撤下失效的原件。
    final guard = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => check(),
    );
    try {
      await route.completed;
      return _read && valid;
    } finally {
      _closing = true;
      guard.cancel();
    }
  }
}

/// 原生文档信息可用不代表有页面能读。仍由同一个 PDF 客户端开页和释放。
class _ReadingPdfClient extends PdfPagesClient {
  _ReadingPdfClient(this.reading);

  final _FileReading reading;

  @override
  Future<Uint8List> pdfPage(
    String path, {
    required int page,
    required int width,
    String? docToken,
  }) async {
    if (!reading.valid) throw const FormatException();
    final bytes = await super.pdfPage(
      path,
      page: page,
      width: width,
      docToken: docToken,
    );
    if (!reading.valid) throw const FormatException();
    WidgetsBinding.instance.addPostFrameCallback((_) => reading.didRead());
    return bytes;
  }
}
