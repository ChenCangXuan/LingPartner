part of 'partner_present_note.dart';

PreviewFormat _format(_Asset file) {
  final format = classifyPreviewFormat(file.name);
  // 矢量文稿只读源文，绝不加载外部资源。
  return file.image && format != PreviewFormat.svg
      ? PreviewFormat.image
      : format;
}

class _NoteAttachment extends StatefulWidget {
  const _NoteAttachment({
    required this.asset,
    required this.label,
    required this.automatic,
    required this.valid,
    required this.refresh,
    required this.read,
  });

  final _Asset asset;
  final String label;
  final bool automatic;
  final bool Function() valid;
  final VoidCallback refresh;
  final Future<Uint8List> Function() read;

  @override
  State<_NoteAttachment> createState() => _NoteAttachmentState();
}

class _NoteAttachmentState extends State<_NoteAttachment> {
  Future<Uint8List>? _image;
  bool _opening = false;
  bool _routeOpen = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.automatic && widget.valid()) _image = _read();
  }

  Future<Uint8List> _read() async {
    final size = widget.asset.size;
    final bytes = await widget.read();
    if (!mounted || !widget.valid() || bytes.length != size) {
      throw const FormatException();
    }
    return bytes;
  }

  bool get _active =>
      mounted && widget.valid() && ModalRoute.isCurrentOf(context) != false;

  String _failure(Object? error) =>
      _offline(error) ? '电脑连接已断开，点按重试' : '原件已变动或无法核验，点按重新读取笔记';

  @override
  Widget build(BuildContext context) {
    final asset = widget.asset;
    final format = _format(asset);
    final icon = switch (format) {
      PreviewFormat.image => AppIcons.image,
      PreviewFormat.csv || PreviewFormat.spreadsheet => AppIcons.fileSheet,
      PreviewFormat.pdf => AppIcons.fileDoc,
      _ => AppIcons.fileText,
    };
    Widget row(String detail, {VoidCallback? tap, bool busy = false}) =>
        _FileLine(
          icon: icon,
          label: widget.label,
          detail: detail,
          onTap: tap,
          busy: busy,
        );
    if (!widget.valid()) return row('对话或授权已变更，请重新打开');
    final status = _error ?? _blocked(asset.size, format);
    if (status != null) {
      return row(status, tap: _error == null ? null : widget.refresh);
    }
    if (_opening) return row('正在读取原件…', busy: true);
    final image = _image;
    if (image != null) {
      return FutureBuilder<Uint8List>(
        future: image,
        builder: (context, snapshot) {
          if (!widget.valid()) return row('对话或授权已变更，请重新打开');
          if (snapshot.hasError) {
            return row(_failure(snapshot.error), tap: widget.refresh);
          }
          if (!snapshot.hasData) return row('正在读取图片…', busy: true);
          final bytes = snapshot.requireData;
          final media = MediaQuery.of(context);
          final cap = (media.size.width * media.devicePixelRatio).round().clamp(
            1,
            1280,
          );
          return Image(
            image: ResizeImage(
              MemoryImage(bytes),
              width: cap,
              height: cap,
              policy: ResizeImagePolicy.fit,
            ),
            excludeFromSemantics: true,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => row('图片损坏或格式暂不支持'),
            frameBuilder: (context, child, frame, _) {
              if (frame == null) return row('正在展开图片…', busy: true);
              return _FileLine(
                label: widget.label,
                icon: icon,
                picture: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: media.size.height * 0.38,
                  ),
                  child: child,
                ),
                onTap: _routeOpen
                    ? null
                    : () => unawaited(_open(format, image: bytes)),
              );
            },
          );
        },
      );
    }
    final info = [
      if (format == PreviewFormat.image) '点按展开',
      if (widget.label != asset.name) asset.name,
      formatPreviewFileSize(asset.size),
    ].join(' · ');
    return row(
      info,
      tap: _opening || _routeOpen
          ? null
          : () {
              if (!_active || _opening || _routeOpen) return;
              if (format == PreviewFormat.image) {
                setState(() {
                  _image ??= _read();
                });
              } else {
                unawaited(_open(format));
              }
            },
    );
  }

  Future<void> _open(PreviewFormat format, {Uint8List? image}) async {
    if (!_active || _opening || _routeOpen) return;
    // 放大已显示的图片时保留原图的布局和阅读位置。
    setState(() {
      _routeOpen = true;
      _opening = image == null;
    });
    try {
      final name = widget.asset.name;
      final bytes = image ?? await _read();
      if (!mounted || !_active) return;
      // 正文已读完，预览关闭和缓存清理期间仍由 _routeOpen 拦住重复点击。
      if (_opening) setState(() => _opening = false);
      await _previewVerifiedBytes(
        context,
        name: name,
        bytes: bytes,
        format: format,
        current: widget.valid,
        noteSheetLabel: previewBaseName(name),
        onFailure: (message) => _error = message,
      );
    } on FormatException {
      _error = '内容不完整或文字编码暂不支持';
    } on Object catch (error) {
      _error = _failure(error);
    } finally {
      if (mounted) {
        setState(() {
          _opening = false;
          _routeOpen = false;
        });
      }
    }
  }
}

class _FileLine extends StatelessWidget {
  const _FileLine({
    required this.icon,
    required this.label,
    this.detail,
    this.onTap,
    this.picture,
    this.busy = false,
  });

  final IconData icon;
  final String label;
  final String? detail;
  final VoidCallback? onTap;
  final Widget? picture;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final theme = Theme.of(context).textTheme;
    final enabled = onTap != null;
    final shape = SmoothRectangleBorder(
      borderRadius: AppRadius.borderPanelLg,
      side: BorderSide(color: tokens.borderHairline),
    );
    return Material(
      shape: shape,
      color: tokens.surfaceCard,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        customBorder: shape,
        onTap: onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ?picture,
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              child: Row(
                children: [
                  Icon(
                    icon,
                    size: AppIconSize.lg,
                    color: enabled ? tokens.primary : tokens.textTertiary,
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: picture == null
                              ? theme.titleSmall
                              : theme.bodySmall,
                        ),
                        if (detail != null)
                          Text(
                            detail!,
                            style: theme.bodySmall?.copyWith(
                              color: tokens.textSecondary,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (busy || enabled) const SizedBox(width: AppSpacing.sm),
                  if (busy)
                    const SizedBox.square(
                      dimension: AppIconSize.sm,
                      child: CircularProgressIndicator(
                        strokeWidth: AppSpacing.half,
                      ),
                    )
                  else if (enabled)
                    Icon(
                      AppIcons.chevronRight,
                      size: AppIconSize.sm,
                      color: tokens.textTertiary,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
