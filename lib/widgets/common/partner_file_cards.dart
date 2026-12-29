import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../features/remote_workbench/preview/pdf_pages_client.dart';
import '../../ui/partner/partner_card_parts.dart';
import '../../ui/partner/partner_markdown_body.dart';
import 'app_toast.dart';
import 'app_button.dart';
import 'primary_page_scaffold.dart';

/// A message attachment is pinned to its original bytes. Preview, copy and
/// export share the same verification and do not add it to the library.
class PartnerFileRevision {
  PartnerFileRevision({
    required this.name,
    required this.digest,
    required this.load,
    this.size,
    this.revision,
  });
  final String name, digest;
  final int? size;
  final int? revision;
  final Future<Uint8List> Function() load;
  String get extension => path.extension(name).toLowerCase();
  bool get image =>
      const {'.jpg', '.jpeg', '.png', '.webp'}.contains(extension);
  bool get webpage => const {'.html', '.htm'}.contains(extension);
  bool get markdown => const {'.md', '.markdown'}.contains(extension);
  String get kind => image
      ? '图片'
      : webpage
      ? 'HTML'
      : markdown
      ? 'Markdown'
      : extension == '.csv'
      ? 'CSV'
      : '文档';
  IconData get icon => image
      ? AppIcons.image
      : webpage
      ? AppIcons.fileCode
      : extension == '.csv'
      ? AppIcons.fileSheet
      : AppIcons.fileDoc;
  Future<Uint8List> read() async {
    final bytes = await load();
    if (sha256.convert(bytes).toString() != digest ||
        size != null && bytes.length != size) {
      throw const FormatException();
    }
    return bytes;
  }
}

/// Read only the document's text structure. Embedded resources, scripts,
/// styles, forms and external navigation are never activated.
String _article(String source) {
  final root = html.parse(source).body;
  if (root == null) {
    return '';
  }
  final text = StringBuffer();
  void visit(dom.Node node, int depth) {
    if (depth > 64 || text.length > 150000) {
      return;
    }
    if (node is dom.Text) {
      text.write(node.data.replaceAll(RegExp(r'\s+'), ' '));
      return;
    }
    if (node is! dom.Element) {
      return;
    }
    final tag = node.localName;
    if (node.attributes.containsKey('hidden') ||
        const {
          'script',
          'style',
          'iframe',
          'svg',
          'form',
          'template',
          'noscript',
          'object',
        }.contains(tag)) {
      return;
    }
    final heading = const {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'}.contains(tag);
    final block =
        heading ||
        const {
          'section',
          'article',
          'p',
          'div',
          'pre',
          'blockquote',
          'ul',
          'ol',
          'tr',
          'li',
          'br',
        }.contains(tag);
    if (block) {
      text.writeln();
    }
    if (heading) {
      text.write('${'#' * int.parse(tag![1])} ');
    }
    if (tag == 'li') {
      text.write('- ');
    }
    if (tag == 'pre') {
      text.writeln('```');
    }
    for (final child in node.nodes) {
      visit(child, depth + 1);
    }
    if (tag == 'pre') {
      text.write('\n```');
    }
    if (tag == 'td' || tag == 'th') {
      text.write('  ');
    }
    if (block && tag != 'li') {
      text.writeln();
    }
  }

  visit(root, 0);
  return text.toString().replaceAll(RegExp(r'\n\s*\n'), '\n\n').trim();
}

class PartnerDocumentBody extends StatelessWidget {
  const PartnerDocumentBody({
    super.key,
    required this.file,
    required this.bytes,
    this.compact = false,
  });
  final PartnerFileRevision file;
  final Uint8List bytes;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (file.image) {
      final image = Image.memory(
        bytes,
        fit: BoxFit.contain,
        cacheWidth: compact ? 900 : null,
        errorBuilder: (_, _, _) => const Text('无法显示这张图片。'),
      );
      return compact ? image : InteractiveViewer(child: image);
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    if (!file.markdown && !file.webpage) {
      return compact
          ? Text(text, maxLines: 14, overflow: TextOverflow.fade)
          : SelectableText(text);
    }
    var body = file.webpage ? _article(text) : text;
    if (body.isEmpty) {
      return const Text('没有可显示的正文。');
    }
    if (compact && body.length > 3200) {
      body = String.fromCharCodes(body.runes.take(3200));
    }
    body = body.replaceAllMapped(
      RegExp(r'!\[([^\]]*)\]\([^)]+\)'),
      (m) => m[1] ?? '',
    );
    return PartnerMarkdownBody(
      text: body,
      emotionIds: const {},
      selectable: !compact,
    );
  }
}

class PartnerFileCards extends StatefulWidget {
  const PartnerFileCards({super.key, required this.files});
  final List<PartnerFileRevision> files;
  @override
  State<PartnerFileCards> createState() => _FileCardsState();
}

class _FileCardsState extends State<PartnerFileCards> {
  bool _expanded = false;
  @override
  void didUpdateWidget(PartnerFileCards old) {
    super.didUpdateWidget(old);
    if (old.files.map((f) => f.digest).join() !=
        widget.files.map((f) => f.digest).join()) {
      _expanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final files = widget.files;
    if (files.isEmpty) {
      return const SizedBox.shrink();
    }
    final multiple = files.length > 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (multiple)
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              variant: AppButtonVariant.neutralText,
              icon: _expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
              label: '${files.length} 份文件 · ${_expanded ? '收起预览' : '展开预览'}',
              onPressed: () => setState(() => _expanded = !_expanded),
            ),
          ),
        for (final (i, file) in files.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.sm),
            child: _FileCard(
              key: ValueKey((i, file.name, file.digest)),
              file: file,
              preview: !multiple || _expanded,
            ),
          ),
      ],
    );
  }
}

class _FileCard extends StatefulWidget {
  const _FileCard({super.key, required this.file, required this.preview});
  final PartnerFileRevision file;
  final bool preview;
  @override
  State<_FileCard> createState() => _FileCardState();
}

// Leave capacity on the authenticated connection for chat and approvals.
final _downloads = _PreviewQueue();

class _PreviewQueue {
  int _active = 0;
  final _waiting = Queue<Completer<void>>();
  Future<Uint8List> run(
    PartnerFileRevision file,
    bool Function() current,
  ) async {
    if (_active >= 3) {
      final waiter = Completer<void>();
      _waiting.add(waiter);
      await waiter.future;
    } else {
      _active++;
    }
    try {
      if (!current()) {
        throw const FormatException();
      }
      return await file.read();
    } finally {
      if (_waiting.isEmpty) {
        _active--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }
}

class _FileCardState extends State<_FileCard> {
  Future<Uint8List>? _bytes;
  bool _busy = false;
  bool _failed = false;
  Future<Uint8List> _read() => _bytes ??= _downloads
      .run(widget.file, () => mounted)
      .onError((Object error, StackTrace stack) {
        _failed = true;
        Error.throwWithStackTrace(error, stack);
      });

  Future<void> _apply({bool copy = false, bool open = false}) async {
    if (_busy) {
      return;
    }
    if (_failed) {
      _bytes = null;
      _failed = false;
    }
    setState(() => _busy = true);
    final file = widget.file;
    try {
      final bytes = await _read();
      if (!mounted) {
        return;
      }
      if (open) {
        await Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => PrimaryPageScaffold(
              title: file.webpage ? '${file.name} · 正文' : file.name,
              showBack: true,
              contentPadding: PageInset.pageMargin,
              body: SingleChildScrollView(
                child: PartnerDocumentBody(file: file, bytes: bytes),
              ),
            ),
          ),
        );
        return;
      }
      if (copy) {
        await Clipboard.setData(ClipboardData(text: utf8.decode(bytes)));
      } else {
        await _save(file.name, bytes);
      }
      if (mounted) {
        AppToast.show(context, message: copy ? '已复制原文' : '已保存到下载目录');
      }
    } catch (_) {
      if (mounted) {
        AppToast.show(
          context,
          message: open
              ? '无法打开这版原件，请检查连接。'
              : copy
              ? '无法复制这份原件。'
              : '保存失败，请检查连接和存储空间。',
          type: ToastType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _save(String name, Uint8List bytes) async {
    if (name.isEmpty ||
        name.startsWith('.') ||
        path.basename(name) != name ||
        name.contains(RegExp(r'[\\/:*?"<>|\x00-\x1f]'))) {
      throw const FormatException();
    }
    if (Platform.isAndroid) {
      final tmp = await (await getTemporaryDirectory()).createTemp('original-');
      try {
        final file = await File(path.join(tmp.path, name))
            .writeAsBytes(bytes, flush: true);
        if (!(await PreviewFileActionsChannel().saveToDownloads(
          file.path,
          fileName: name,
        )).ok) {
          throw const FileSystemException();
        }
      } finally {
        await tmp.delete(recursive: true);
      }
      return;
    }
    final downloads = await getDownloadsDirectory();
    if (downloads == null) {
      throw const FileSystemException();
    }
    for (int i = 0; i < 100; i++) {
      final chosen = i == 0
          ? name
          : '${path.basenameWithoutExtension(name)} ($i)${path.extension(name)}';
      final file = File(path.join(downloads.path, chosen));
      try {
        await file.create(exclusive: true);
      } on PathExistsException {
        continue;
      }
      try {
        await file.writeAsBytes(bytes, flush: true);
        return;
      } catch (_) {
        await file.delete();
        rethrow;
      }
    }
    throw const FileSystemException();
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.file;
    final colors = context.tokenColors;
    final type = Theme.of(context).textTheme;
    final size = file.size;
    final detail = [
      file.webpage ? 'HTML 正文' : file.kind,
      if (file.revision case final rev?) '第 $rev 版',
      if (size != null)
        size < 1024 ? '$size B' : '${(size / 1024).toStringAsFixed(1)} KB',
    ].join(' · ');
    return PartnerCardSurface(
      child: InkWell(
        onTap: _busy ? null : () => _apply(open: true),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(
                left: AppSpacing.md,
                right: AppSpacing.xs,
                top: AppSpacing.sm,
                bottom: AppSpacing.sm,
              ),
              child: Row(
                children: [
                  Icon(
                    file.icon,
                    color: colors.primaryText,
                    size: AppIconSize.xl,
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          file.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: type.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          detail,
                          style: type.bodySmall?.copyWith(
                            color: colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_busy)
                    const Padding(
                      padding: EdgeInsets.all(AppSpacing.md),
                      child: SizedBox.square(
                        dimension: AppIconSize.md,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else ...[
                    if (!file.image)
                      IconButton(
                        tooltip: '复制原文',
                        onPressed: () => _apply(copy: true),
                        icon: const Icon(AppIcons.copy, size: AppIconSize.md),
                      ),
                    IconButton(
                      tooltip: '保存到下载',
                      onPressed: () => _apply(),
                      icon: const Icon(AppIcons.download, size: AppIconSize.md),
                    ),
                  ],
                ],
              ),
            ),
            if (widget.preview)
              FutureBuilder<Uint8List>(
                future: _read(),
                builder: (context, snap) {
                  if (snap.hasError) {
                    return const Padding(
                      padding: EdgeInsets.all(AppSpacing.md),
                      child: Text('未能读取这版文件，点按重试。'),
                    );
                  }
                  if (!snap.hasData) {
                    return const LinearProgressIndicator();
                  }
                  return IgnorePointer(
                    child: ExcludeSemantics(
                      child: Container(
                        margin: const EdgeInsets.fromLTRB(
                          AppSpacing.sm,
                          0,
                          AppSpacing.sm,
                          AppSpacing.sm,
                        ),
                        padding: const EdgeInsets.all(AppSpacing.md),
                        decoration: BoxDecoration(
                          color: colors.surfaceBase,
                          borderRadius: BorderRadius.circular(
                            context.shape.button,
                          ),
                        ),
                        constraints: const BoxConstraints(maxHeight: 248),
                        clipBehavior: Clip.antiAlias,
                        child: LayoutBuilder(
                          builder: (_, box) {
                            final body = PartnerDocumentBody(
                              file: file,
                              bytes: snap.data!,
                              compact: true,
                            );
                            if (file.image) {
                              return body;
                            }
                            return SingleChildScrollView(
                              physics: const NeverScrollableScrollPhysics(),
                              primary: false,
                              child: ShaderMask(
                                blendMode: BlendMode.dstIn,
                                shaderCallback: (bounds) {
                                  final stop = (box.maxHeight / bounds.height)
                                      .clamp(0.0, 1.0);
                                  return LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      colors.textPrimary.withValues(alpha: 1),
                                      colors.textPrimary.withValues(
                                        alpha: stop < 1 ? 0 : 1,
                                      ),
                                    ],
                                    stops: [stop * .86, stop],
                                  ).createShader(bounds);
                                },
                                child: FittedBox(
                                  fit: BoxFit.fitWidth,
                                  alignment: Alignment.topLeft,
                                  child: SizedBox(
                                    width: box.maxWidth / .73,
                                    child: body,
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}
