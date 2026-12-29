import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/present_result.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/darkroom_tokens.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../features/remote_workbench/preview/pdf_pages_client.dart';
import '../../features/remote_workbench/preview/pdf_preview_pane.dart';
import '../../features/remote_workbench/preview/preview_format_classifier.dart';
import '../../features/remote_workbench/preview/sheet_table_pane.dart';
import '../../features/remote_workbench/remote_long_text_page.dart';
import '../../remote/partner_link/partner_desktop_chat_protocol.dart';
import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/remote_file_preview_client.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'partner_image_preview_page.dart';

part 'partner_present_note_preview.dart';
part 'partner_verified_file_preview.dart';

typedef _Note = PartnerDesktopNoteOriginalManifest;
typedef _Asset = PartnerDesktopNoteOriginal;
typedef _Reading = ({String title, String body, _Note? note, String? notice});

/// 只接收已绑定原消息和结果的读取操作，不接收路径或通用下载器。
class PartnerPresentNote extends StatefulWidget {
  const PartnerPresentNote({
    super.key,
    required this.current,
    required this.readBody,
    required this.canReadOriginals,
    required this.readNote,
    required this.readAsset,
  });

  final bool Function() current;
  final Future<PresentDetail?> Function() readBody;
  final bool Function() canReadOriginals;
  final Future<PartnerDesktopNoteOriginalManifest?> Function() readNote;
  final Future<Uint8List> Function(
    PartnerDesktopNoteOriginalManifest,
    PartnerDesktopNoteOriginal,
  )
  readAsset;

  @override
  State<PartnerPresentNote> createState() => _PartnerPresentNoteState();
}

class _PartnerPresentNoteState extends State<PartnerPresentNote> {
  late Future<_Reading?> _request = _read();
  final _photos = <String, Future<Uint8List>>{};

  Future<_Reading?> _read() async {
    if (!widget.current()) return null;
    String? notice;
    if (widget.canReadOriginals()) {
      try {
        final note = await widget.readNote();
        if (note == null) return null;
        if (mounted && widget.current() && widget.canReadOriginals()) {
          return (title: note.title, body: note.body, note: note, notice: null);
        }
        notice = '查看附件的授权已变更。';
      } on Object catch (error) {
        if (_offline(error)) rethrow;
        notice = '附件暂不可用，请检查授权、数量和大小。';
      }
    }
    // 旧配对只走正文权限。绝不把旧正文和另一次读取的原件混合。
    if (!mounted || !widget.current()) return null;
    final detail = await widget.readBody();
    if (detail == null) return null;
    return (title: detail.title, body: detail.body, note: null, notice: notice);
  }

  void _reload() {
    if (!mounted || !widget.current()) return;
    setState(() {
      _photos.clear();
      _request = _read();
    });
  }

  Widget _retry(String message) => Row(
    children: [
      Expanded(
        child: Text(message, style: Theme.of(context).textTheme.bodySmall),
      ),
      const SizedBox(width: AppSpacing.sm),
      AppButton(
        label: '重试',
        variant: AppButtonVariant.secondary,
        onPressed: _reload,
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<_Reading?>(
    future: _request,
    builder: (context, snapshot) {
      if (!widget.current()) return const Text('当前对话已更换，请返回后重新打开。');
      if (snapshot.connectionState != ConnectionState.done) {
        return const Text('正在从电脑读取…');
      }
      if (snapshot.hasError) {
        return _retry(
          _offline(snapshot.error) ? '电脑连接已断开，请重新连接。' : '暂时无法读取，请检查电脑连接和配对授权。',
        );
      }
      final page = snapshot.data;
      if (page == null) return const Text('这篇笔记已删除或无权查看。');
      if (page.note != null && !widget.canReadOriginals()) {
        return _retry('查看附件的授权已变更，请重新读取正文。');
      }
      return Column(
        key: ObjectKey(_request),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpacing.md,
        children: [
          Text(
            _display(page.title),
            style: PartnerTypography.cardTitle(context.tokenColors),
          ),
          if (page.notice != null) _retry(page.notice!),
          ..._content(page),
        ],
      );
    },
  );

  Iterable<Widget> _content(_Reading page) sync* {
    final note = page.note;
    if (note == null) {
      if (page.body.isNotEmpty) yield _paragraph(page.body);
      return;
    }
    // 对话框一次布局全文。只预读少量插图，重复引用共享同一份已核验字节。
    final automatic = <String>{};
    var budget = 8 * 1024 * 1024;
    final used = <String>{};
    var offset = 0;
    final request = _request;
    bool valid() =>
        mounted &&
        identical(request, _request) &&
        widget.current() &&
        widget.canReadOriginals();

    Widget attachment(_Asset asset, String label, {bool inline = false}) {
      final photo = _format(asset) == PreviewFormat.image;
      if (inline &&
          photo &&
          !automatic.contains(asset.id) &&
          automatic.length < 4 &&
          asset.size <= budget) {
        automatic.add(asset.id);
        budget -= asset.size;
      }
      return _NoteAttachment(
        asset: asset,
        label: label.isEmpty ? asset.name : _display(label),
        automatic: inline && automatic.contains(asset.id),
        valid: valid,
        refresh: _reload,
        read: () => photo
            ? _photos.putIfAbsent(asset.id, () => widget.readAsset(note, asset))
            : widget.readAsset(note, asset),
      );
    }

    for (final ref in note.references) {
      final before = page.body.substring(offset, ref.start);
      if (before.trim().isNotEmpty) yield _paragraph(before);
      offset = ref.end;
      used.add(ref.id);
      final asset = note.assetsById[ref.id];
      if (asset == null) {
        yield _FileLine(
          icon: ref.image ? AppIcons.imageBroken : AppIcons.fileGeneric,
          label: ref.label.isEmpty
              ? (ref.image ? '图片' : '附件')
              : _display(ref.label),
          detail: '原件缺失，请在电脑上检查',
        );
      } else {
        yield attachment(asset, ref.label, inline: ref.image);
      }
    }
    final end = page.body.substring(offset);
    if (end.trim().isNotEmpty) yield _paragraph(end);
    final extras = note.assets.where((a) => !used.contains(a.id));
    if (extras.isNotEmpty) {
      yield Text('随附文件', style: Theme.of(context).textTheme.labelLarge);
      for (final asset in extras) {
        yield attachment(asset, asset.name);
      }
    }
  }

  Widget _paragraph(String raw) {
    final text = _display(raw.replaceAll(RegExp(r'^[\r\n]+|[\r\n]+$'), ''));
    final style = PartnerTypography.chatBody(context.tokenColors);
    final heading = RegExp(r'^#{1,6}[ \t]+([^\r\n]+)', multiLine: true);
    if (!heading.hasMatch(text)) return SelectableText(text, style: style);
    final spans = <TextSpan>[];
    var start = 0;
    for (final match in heading.allMatches(text)) {
      spans.add(TextSpan(text: text.substring(start, match.start)));
      spans.add(
        TextSpan(
          text: match[1],
          style: style.copyWith(fontWeight: FontWeight.w600),
        ),
      );
      start = match.end;
    }
    spans.add(TextSpan(text: text.substring(start)));
    return SelectableText.rich(TextSpan(children: spans), style: style);
  }
}

// 代码示例、非显式链接和旧版正文也只能作为文字。内部地址不进入选区。
final _internal = RegExp(
  r'attachment://[^\s)\]>"]*|\{\{附件[^}\r\n]*\}\}',
  caseSensitive: false,
);
String _display(String text) => text.replaceAll(_internal, '附件');

bool _offline(Object? error) =>
    error is TimeoutException ||
    error is SocketException ||
    error is PartnerLinkRefusal && error.code == PartnerLinkCode.unavailable;
