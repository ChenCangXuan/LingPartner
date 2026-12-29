import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:path/path.dart' as path;

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_chat_composer_field.dart';
import '../../widgets/common/partner_model_manager.dart' show ModelCommand;
import '../../widgets/common/partner_model_picker.dart' show PartnerModelButton;
import '../../widgets/common/quote_aware_text_editing_controller.dart';
import '../desktop_file_browser.dart';
import 'desktop_partner_attachments.dart';

typedef DesktopPartnerPicker =
    Future<List<DesktopPartnerAttachment>> Function();

/// True means the runtime accepted this turn. History is supplied separately.
typedef DesktopPartnerSender = Future<bool> Function(DesktopPartnerDraft draft);

@immutable
class DesktopPartnerDraft {
  const DesktopPartnerDraft({
    required this.text,
    this.reference,
    this.workId,
    this.attachments = const [],
  });
  final String text;
  final String? reference, workId;
  final List<DesktopPartnerAttachment> attachments;
}

/// Only user-facing messages created by our own client may surface here.
final class DesktopSendNotice implements Exception {
  const DesktopSendNotice(this.text);
  final String text;
}

class DesktopPartnerComposer extends StatefulWidget {
  const DesktopPartnerComposer({
    super.key,
    required this.onAssign,
    required this.onSettings,
    this.onSend,
    this.models,
    this.onSent,
    this.pickAttachments,
    this.showSetup = false,
    this.availableHeight = 720,
  });

  final ValueChanged<String> onAssign;
  final VoidCallback onSettings;
  final DesktopPartnerSender? onSend;
  final ModelCommand? models;
  final VoidCallback? onSent;
  final DesktopPartnerPicker? pickAttachments;
  final bool showSetup;
  final double availableHeight;

  @override
  DesktopPartnerComposerState createState() => DesktopPartnerComposerState();
}

class DesktopPartnerComposerState extends State<DesktopPartnerComposer> {
  static const _offline = '还没接通伙伴对话，草稿已保留。';
  static const _assignWarning = '交办只能带入文字，附件会留在这里。';
  final _text = QuoteAwareTextEditingController();
  final _focus = FocusNode();
  final _files = <DesktopPartnerAttachment>[];
  bool get hasDraft =>
      _text.hasMeaningfulContent ||
      _reference != null ||
      _files.isNotEmpty ||
      _sending ||
      _picking ||
      _preparing > 0;
  String? _reference, _workId;
  String? _notice;
  bool _sending = false;
  bool _picking = false;
  int _preparing = 0;

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void focusInput() => _focus.requestFocus();

  /// 展开只移交当前编辑状态，不提交、不覆盖主窗口的另一份草稿。
  bool transferTo(DesktopPartnerComposerState target) {
    if (!hasDraft) return true;
    if (_sending ||
        _picking ||
        _preparing != 0 ||
        target.hasDraft ||
        !_text.value.composing.isCollapsed) {
      return false;
    }
    target.setState(() {
      target._text.value = _text.value;
      target._files.addAll(_files);
      target._reference = _reference;
      target._workId = _workId;
      target._notice = _notice;
    });
    setState(() {
      _text.clear();
      _files.clear();
      _reference = null;
      _workId = null;
      _notice = null;
    });
    return true;
  }

  void askAbout(String title, {String? workId}) {
    setState(() {
      _notice = null;
      _reference = title;
      _workId = workId;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  void quote(String value) {
    _text.insertQuote(value);
    _focus.requestFocus();
  }

  void _show(String message) => setState(() => _notice = message);

  void assign() {
    if (_files.isNotEmpty) {
      _show(_assignWarning);
      return;
    }
    _assignText();
  }

  void _assignText() {
    final text = _text.serializeForSend();
    final title = _reference;
    widget.onAssign(
      [if (title != null) '引用「$title」', if (text.isNotEmpty) text].join('\n'),
    );
  }

  Future<void> attachFiles(List<String> paths) =>
      _addPrepared(paths.map(File.new));

  Future<void> pickFiles() async {
    if (_picking) return;
    _picking = true;
    try {
      final picker = widget.pickAttachments;
      final List<DesktopPartnerAttachment> files;
      if (picker != null) {
        files = await picker();
      } else {
        final List<String> selected = await DesktopFileBrowser.choose(
          context,
          DesktopPickMode.attachments,
        );
        files = [
          for (final name in selected)
            await DesktopPartnerAttachment.captureFile(
              name,
              path.basename(name),
            ),
        ];
      }
      if (mounted) _add(files);
    } catch (_) {
      if (mounted) _show('没能打开文件，请重新选择。');
    } finally {
      _picking = false;
    }
  }

  void _add(List<DesktopPartnerAttachment> files) {
    if (files.isEmpty) return;
    setState(() {
      _notice = null;
      for (final file in files) {
        if (file.path != null && _files.any((f) => f.path == file.path)) {
          continue;
        }
        _files.add(file);
      }
    });
    _focus.requestFocus();
  }

  Future<DesktopPartnerAttachment?> _prepare(Object value) async {
    if (value is DesktopPartnerAttachment) {
      if (value.isFrozen || value.path == null) return value.prepareForChat();
      return DesktopPartnerAttachment.captureFile(value.path!, value.name);
    }
    if (value is File) {
      return DesktopPartnerAttachment.captureFile(
        value.path,
        path.basename(value.path),
      );
    }
    if (value is XFile) {
      return DesktopPartnerAttachment.captureFile(value.path, value.name);
    }
    return null;
  }

  Future<void> _addPrepared(Iterable<Object> items) async {
    _preparing++;
    try {
      final prepared = <DesktopPartnerAttachment>[];
      for (final item in items) {
        if (!mounted) return;
        final attachment = await _prepare(item);
        if (attachment != null) prepared.add(attachment);
      }
      if (mounted) _add(prepared);
    } catch (_) {
      if (mounted) _show('没能读取附件，请重新选择。');
    } finally {
      _preparing--;
    }
  }

  Future<void> _send() async {
    if (_sending || !_text.value.composing.isCollapsed) return;
    if (_picking || _preparing > 0) {
      _show('正在读取附件，请稍后发送。');
      return;
    }
    final text = _text.serializeForSend();
    if (text.isEmpty && _files.isEmpty) return;
    final send = widget.onSend;
    if (send == null) {
      _show(_offline);
      _focus.requestFocus();
      return;
    }
    final draft = DesktopPartnerDraft(
      text: text,
      reference: _reference,
      workId: _reference == null ? null : _workId,
      attachments: List.unmodifiable(_files),
    );
    final original = _text.text;
    setState(() {
      _sending = true;
      _notice = null;
    });
    var accepted = false;
    String? problem;
    try {
      accepted = await send(draft);
    } on DesktopSendNotice catch (e) {
      problem = e.text;
    } catch (_) {
      // Never display private paths or backend errors in a chat bubble.
    }
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (!accepted) {
        _notice = problem ?? '未确认发送成功，草稿仍在这里。';
        return;
      }
      // A late receipt cannot erase new text or a new cross-page reference.
      if (_text.text == original) _text.clear();
      if (_reference == draft.reference) _reference = null;
      _files.removeWhere(draft.attachments.contains);
    });
    if (accepted) widget.onSent?.call();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (!_focus.hasFocus ||
        !_text.value.composing.isCollapsed ||
        event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final keys = HardwareKeyboard.instance;
    final key = event.logicalKey;
    if (keys.isAltPressed || keys.isMetaPressed) return KeyEventResult.ignored;
    if ((key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter) &&
        !keys.isShiftPressed) {
      if (event is KeyDownEvent) _send();
      return KeyEventResult.handled;
    }
    if (keys.isControlPressed &&
        !keys.isShiftPressed &&
        key == LogicalKeyboardKey.keyV &&
        event is KeyDownEvent) {
      try {
        final files = DesktopPartnerAttachment.paste();
        if (files.isEmpty) return KeyEventResult.ignored;
        unawaited(_addPrepared(files));
      } catch (_) {
        _show('无法粘贴图片，请从文件中添加。');
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _header(BuildContext context) {
    final colors = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_reference case final title?)
            Row(
              children: [
                Icon(
                  AppIcons.quote,
                  size: AppIconSize.sm,
                  color: colors.textSecondary,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Tooltip(
                    message: title,
                    child: Text(
                      '引用 · $title',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: PartnerTypography.bodySmall,
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '移除引用',
                  icon: const Icon(AppIcons.close, size: AppIconSize.md),
                  onPressed: () => setState(() => _reference = null),
                ),
              ],
            ),
          if (_files.isNotEmpty)
            SizedBox(
              height: AppSpacing.space12,
              child: ListView.separated(
                primary: false,
                scrollDirection: Axis.horizontal,
                itemCount: _files.length,
                separatorBuilder: (_, _) =>
                    const SizedBox(width: AppSpacing.sm),
                itemBuilder: (context, index) {
                  final file = _files[index];
                  return InputChip(
                    avatar: file.bytes == null
                        ? const Icon(AppIcons.fileGeneric, size: AppIconSize.sm)
                        : Image.memory(
                            file.bytes!,
                            fit: BoxFit.cover,
                            cacheWidth: 72,
                            errorBuilder: (_, _, _) => const Icon(
                              AppIcons.fileGeneric,
                              size: AppIconSize.sm,
                            ),
                          ),
                    label: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 148),
                      child: Text(file.name, overflow: TextOverflow.ellipsis),
                    ),
                    deleteIcon: const Icon(
                      AppIcons.close,
                      size: AppIconSize.sm,
                    ),
                    deleteButtonTooltipMessage: '移除 ${file.name}',
                    onDeleted: () => setState(() {
                      _files.remove(file);
                      _notice = null;
                    }),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  bool _canDrop(Object value) {
    if (value is DesktopPartnerAttachment) {
      return value.isFrozen ||
          value.path == null ||
          DesktopPartnerAttachment.hasSupportedExtension(value.path!);
    }
    if (value is File) {
      return DesktopPartnerAttachment.hasSupportedExtension(value.path);
    }
    if (value is XFile) {
      return DesktopPartnerAttachment.hasSupportedExtension(value.path);
    }
    return false;
  }

  Widget? _actions() {
    final models = widget.models;
    if (models == null) return null;
    return Align(
      alignment: Alignment.centerLeft,
      child: PartnerModelButton(
        key: ValueKey(models),
        command: models,
        desktop: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final short = widget.availableHeight < 520;
    final notice = widget.onSend != null && _notice == _offline
        ? null
        : _notice;
    final warning = notice == _assignWarning;
    return DragTarget<Object>(
      onWillAcceptWithDetails: (details) => _canDrop(details.data),
      onAcceptWithDetails: (details) => unawaited(_addPrepared([details.data])),
      builder: (context, candidates, _) {
        final hover = candidates.isNotEmpty;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hover || notice != null || (widget.showSetup && !short))
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: Text(
                      hover ? '松开以添加附件' : notice ?? '在这台电脑上开始',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.textSecondary,
                        fontSize: PartnerTypography.bodySmall,
                      ),
                    ),
                  ),
                  if (!hover &&
                      (warning || notice == null || notice == _offline))
                    AppButton(
                      variant: AppButtonVariant.neutralText,
                      label: warning ? '只带文字' : '设备与设置',
                      onPressed: warning ? _assignText : widget.onSettings,
                    ),
                  if (!hover && notice != null)
                    IconButton(
                      tooltip: '关闭提示',
                      icon: const Icon(AppIcons.close, size: AppIconSize.sm),
                      onPressed: () => setState(() => _notice = null),
                    ),
                ],
              ),
            Focus(
              canRequestFocus: false,
              onKeyEvent: _handleKey,
              child: ValueListenableBuilder(
                valueListenable: _text,
                builder: (context, value, _) => AppChatComposerField(
                  onWorkspace: true,
                  actionRowContent: _actions(),
                  controller: _text,
                  focusNode: _focus,
                  hintText: '说点什么',
                  inputAccessibilityLabel: '写给伙伴',
                  fieldKey: const ValueKey('desktop.partner.input'),
                  sendKey: const ValueKey('desktop.partner.send'),
                  attachKey: const ValueKey('desktop.partner.attach'),
                  onAttach: pickFiles,
                  hasInput:
                      !_sending &&
                      (_text.hasMeaningfulContent || _files.isNotEmpty),
                  isProcessing: _sending,
                  submitOnEnter: false,
                  maxLines: short ? 2 : 6,
                  onSend: _send,
                  header: _reference == null && _files.isEmpty
                      ? null
                      : _header(context),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
