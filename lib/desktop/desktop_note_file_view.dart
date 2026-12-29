import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart' show InlinePattern;
import 'package:path/path.dart' as p;

import '../core/extensions/context_extension.dart';
import '../core/theme/app_spacing.dart';
import '../services/export/portable_note_exporter.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import 'desktop_file_browser.dart';
import 'desktop_note_file.dart';
import 'desktop_note_portable.dart';
import 'local_rpc_types.dart';

class DesktopNoteFileView extends StatefulWidget {
  const DesktopNoteFileView({
    super.key,
    required this.note,
    required this.body,
    required this.draft,
  });

  final DesktopNotePortable note;
  final String body;
  final List<DesktopPickedNoteFile> draft;

  @override
  State<DesktopNoteFileView> createState() => _DesktopNoteFileViewState();
}

class _DesktopNoteFileViewState extends State<DesktopNoteFileView> {
  late final Future<DesktopNoteLinks> _links = _load();
  final _images = <String, Future<Uint8List?>>{};
  bool _opening = false;
  Future<void> _imageQueue = Future<void>.value();

  // 后台只缓存一份已验原件。同篇多张图片顺序取回，避免交替分块反复读取大图。
  Future<Uint8List?> _loadImage(DesktopNoteFile file) {
    final next = _imageQueue.then<Uint8List?>((_) {
      if (!mounted) return null;
      return _bytes(file);
    });
    _imageQueue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<DesktopNoteLinks> _load() async {
    final saved = widget.note.version > 0
        ? await widget.note.list()
        : const <DesktopNoteFile>[];
    final files = [...saved, ...widget.draft.map((item) => item.file)];
    return DesktopNoteLinks(widget.body, files);
  }

  Future<Uint8List?> _bytes(DesktopNoteFile file) async {
    for (final item in widget.draft) {
      if (item.file.id == file.id) return item.bytes;
    }
    return widget.note.read(file);
  }

  Future<void> _message(String text) => AppCenterDialog.showWithTitle<void>(
    context,
    title: '笔记附件',
    child: Text(text),
  );

  Future<void> _open(DesktopNoteFile file) async {
    if (_opening) return;
    _opening = true;
    try {
      final bytes = await _bytes(file);
      if (!mounted) return;
      if (bytes == null) {
        await _message(
          file.hash.isEmpty
              ? '这份原件已不可用，请重新插入。'
              : '没有找到可核实的原件。导出 Markdown 时可以补选原件。',
        );
        return;
      }
      final text = const {
        '.txt',
        '.md',
        '.csv',
        '.json',
        '.html',
        '.htm',
        '.xml',
        '.yaml',
      }.contains(p.extension(file.name).toLowerCase());
      final save = await AppCenterDialog.showWithTitle<bool>(
        context,
        title: file.name,
        subtitle: '${file.size} 字节',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (file.image)
              _image(file, bytes)
            else if (text)
              SelectableText(
                utf8.decode(
                  bytes.take(128 * 1024).toList(),
                  allowMalformed: true,
                ),
              )
            else
              const Text('可将原件另存到本机，再用对应的应用打开。'),
            if (text && bytes.length > 128 * 1024) const Text('仅预览开头 128 KB。'),
            const SizedBox(height: AppSpacing.md),
            Builder(
              builder: (dialog) => AppButton(
                label: '另存原件',
                onPressed: () => Navigator.of(dialog).pop(true),
              ),
            ),
          ],
        ),
      );
      if (!mounted || save != true) return;
      final folder = await DesktopFileBrowser.folder(context);
      if (!mounted || folder == null) return;
      final current = await _bytes(file);
      if (!mounted) return;
      if (current == null) {
        await _message('原件已不可用，请重新打开笔记。');
        return;
      }
      final target = File(p.join(folder, file.name));
      await target.create(exclusive: true);
      try {
        await target.writeAsBytes(current, flush: true);
      } on FileSystemException {
        await target.delete();
        rethrow;
      }
      if (mounted) await _message('已保存到所选文件夹。');
    } on FileSystemException {
      if (mounted) await _message('无法保存，请确认文件夹可写且没有同名文件。');
    } on Object {
      if (mounted) await _message('无法核对这份原件，请重新打开笔记。');
    } finally {
      _opening = false;
    }
  }

  Widget _image(DesktopNoteFile file, Uint8List bytes) => Image.memory(
    bytes,
    semanticLabel: file.name,
    fit: BoxFit.contain,
    cacheWidth: 1280,
    errorBuilder: (_, _, _) => Text('${file.name} · 暂不支持预览，可另存原件'),
  );

  Widget _entry(DesktopNoteFile file, String label, bool image) {
    final title = label.trim().isEmpty ? file.name : label;
    return InkWell(
      onTap: () => _open(file),
      child: image && file.image
          ? FutureBuilder<Uint8List?>(
              future: _images.putIfAbsent(file.id, () => _loadImage(file)),
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return Text('正在读取 $title');
                }
                final bytes = snapshot.data;
                if (bytes == null) return Text('$title · 原件不可用');
                return _image(file, bytes);
              },
            )
          : Text(
              file.hash.isEmpty ? '$title · 原件不可用' : title,
              style: TextStyle(
                color: context.tokenColors.primaryText,
                decoration: TextDecoration.underline,
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<DesktopNoteLinks>(
    future: _links,
    builder: (context, snapshot) {
      if (snapshot.hasError) return const Text('未能读取这篇笔记的附件，请重新打开笔记。');
      final links = snapshot.data;
      if (links == null) return const LinearProgressIndicator();
      final tail = links.targets.values.where(
        (file) => !links.inline.contains(file.id),
      );
      final keys = links.targets.keys.map(RegExp.escape).join('|');
      final labels = <String>{};
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (links.markdown.trim().isEmpty && tail.isEmpty)
            const Text('（正文为空）'),
          if (links.markdown.trim().isNotEmpty)
            partnerRichMarkdownText(
              context,
              links.markdown,
              selectable: true,
              style: context.textTheme.bodyLarge,
              onLinkTap: (target, _) {
                final file = links.targets[target.split('#').first];
                if (file != null) _open(file);
              },
              inlinePatterns: [
                if (keys.isNotEmpty)
                  InlinePattern(
                    pattern: RegExp(
                      r'(!?)\[((?:\\.|[^\[\]\\]|\[[^\[\]]*\])*)\]\(('
                      '$keys'
                      r')(?:#[^\s)]*)?(?:\s+[^)]*)?\)',
                    ),
                    builder: (context, match, _) => WidgetSpan(
                      child: _entry(
                        links.targets[match[3]]!,
                        match[2]!.replaceAll(r'\[', '[').replaceAll(r'\]', ']'),
                        match[1] == '!',
                      ),
                    ),
                  ),
              ],
            ),
          if (tail.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.xl),
            Text('篇末资料', style: context.textTheme.titleMedium),
            for (final file in tail)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.sm),
                child: _entry(
                  file,
                  uniqueEntryName(file.name, labels),
                  file.image,
                ),
              ),
          ],
        ],
      );
    },
  );
}

enum _Format { recover, zip, folder }

Future<_Format?> _chooseFormat(
  BuildContext context,
  NoteSharePlan plan,
  bool dirty,
) => AppCenterDialog.showWithTitle<_Format>(
  context,
  title: '导出 Markdown',
  child: Builder(
    builder: (dialog) {
      final partial = plan.missing.isNotEmpty;
      final count = plan.materials.length;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (dirty) const Text('只导出已保存的版本，当前草稿会保留。'),
          Text('《${plan.title}》 · $count 份可用附件'),
          if (partial) ...[
            const SizedBox(height: AppSpacing.md),
            Text(
              '缺少 ${plan.missing.length} 份可核实的原件\n${plan.missing.join('\n')}',
            ),
            if (plan.recoverableHashes.isNotEmpty) ...[
              const Text('可选择同一份原件，核对内容后仅用于本次导出。'),
              AppButton(
                label: '补选原件',
                onPressed: () => Navigator.of(dialog).pop(_Format.recover),
              ),
            ],
            const Text('继续导出会在正文标出缺少的资料。'),
          ],
          const SizedBox(height: AppSpacing.md),
          if (plan.hasMaterials)
            AppButton(
              label: partial ? '仅打包正文和现有 $count 份附件为 ZIP' : '导出 ZIP',
              onPressed: () => Navigator.of(dialog).pop(_Format.zip),
            ),
          AppButton(
            label: plan.hasMaterials
                ? (partial ? '仅将正文和现有附件导出到文件夹' : '导出到文件夹')
                : (partial ? '仅导出正文' : '保存 Markdown 文件'),
            variant: plan.hasMaterials
                ? AppButtonVariant.neutralText
                : AppButtonVariant.primary,
            onPressed: () => Navigator.of(dialog).pop(_Format.folder),
          ),
          AppButton(
            label: '取消',
            variant: AppButtonVariant.neutralText,
            onPressed: () => Navigator.of(dialog).pop(),
          ),
        ],
      );
    },
  ),
);

Future<void> exportDesktopNote(
  BuildContext context,
  DesktopNotePortable note, {
  required bool dirty,
}) async {
  Future<void> message(String text) => AppCenterDialog.showWithTitle<void>(
    context,
    title: '导出 Markdown',
    child: SelectableText(text),
  );
  final recovered = <String, Uint8List>{};
  try {
    while (context.mounted) {
      final plan = await note.plan(recovered: recovered);
      if (!context.mounted) return;
      if (!plan.ok) {
        await message('无法核对笔记中的附件，请检查后重试。');
        return;
      }
      final choice = await _chooseFormat(context, plan, dirty);
      if (!context.mounted || choice == null) return;
      if (choice == _Format.recover) {
        final selected = await DesktopFileBrowser.choose(
          context,
          DesktopPickMode.file,
        );
        if (!context.mounted || selected.isEmpty) return;
        final picked = await DesktopPickedNoteFile.pick(selected.single);
        if (!context.mounted) return;
        if (plan.recoverableHashes.contains(picked.file.hash)) {
          recovered[picked.file.hash] = picked.bytes;
        } else {
          await message('所选文件与缺少的原件内容不同，请重新选择。');
        }
        continue;
      }
      final parent = await DesktopFileBrowser.folder(context);
      if (!context.mounted || parent == null) return;
      final result = await note.export(
        confirmed: plan,
        parentDir: parent,
        zip: choice == _Format.zip,
        allowPartial: plan.missing.isNotEmpty,
        recovered: recovered,
      );
      if (!context.mounted) return;
      if (!result.ok) {
        await message('导出失败，请检查保存位置和可用空间。');
        return;
      }
      final path = result.zipPath ?? result.markdownPath!;
      final missing = result.missing.isEmpty
          ? ''
          : '，缺少 ${result.missing.length} 份原件';
      await message('已导出$missing\n$path');
      return;
    }
  } on LocalRpcError catch (error) {
    if (!context.mounted) return;
    await message(switch (error) {
      LocalRpcError.conflict => '笔记或附件有变动，请重新打开后导出。',
      LocalRpcError.denied => '这篇笔记或原件已无法访问。',
      LocalRpcError.tooLarge => '单份附件最多 32 MB，每篇最多 32 份，本次导出合计最多 64 MB。',
      _ => '未能核对原件，请稍后重试。',
    });
  } on Object {
    if (context.mounted) await message('导出未完成，请检查原件和保存位置。');
  }
}
