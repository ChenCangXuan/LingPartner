import 'package:flutter/material.dart';

import '../ui/partner/partner_chat_controller.dart';
import '../ui/partner/partner_context_anchor.dart';
import '../services/file_library/chat_attachment_service.dart'
    show ChatStagedAttachment;
import '../widgets/common/app_button.dart';

typedef _SavedDraft = ({
  TextEditingValue value,
  List<ChatStagedAttachment> attachments,
  PartnerContextAnchor? anchor,
});

/// Lives with one conversation page. Drafts never cross persona/session boundaries.
class PartnerPageDrafts {
  PartnerPageDrafts(
    this._chat,
    this._draft,
    this._draftFocus,
    this._refreshDraft,
  );
  final PartnerChatController _chat;
  final TextEditingController _draft;
  final FocusNode _draftFocus;
  final void Function(VoidCallback) _refreshDraft;
  final _savedDrafts = <(String, String), List<_SavedDraft>>{};

  void handoff(String text, PartnerContextAnchor? anchor) {
    // 展开电脑快聊没有手机原文。仅有实际交办内容时才切回手机。
    if (text.isEmpty && anchor == null) return;
    if (!_chat.desktop.personal) _chat.desktop.close();
    _switchDraft((
      value: TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      ),
      attachments: const [],
      anchor: anchor,
    ));
  }

  (String, String) get _draftOwner => (_chat.personaKey, _chat.sessionId);

  void _switchDraft(_SavedDraft next) {
    final previous = (
      value: _draft.value.copyWith(composing: TextRange.empty),
      attachments: _chat.stagedAttachments.value,
      anchor: _chat.contextAnchor.value,
    );
    if (previous.value.text.isNotEmpty ||
        previous.attachments.isNotEmpty ||
        previous.anchor != null) {
      (_savedDrafts[_draftOwner] ??= []).add(previous);
    }
    _chat.hasOtherPageDrafts = _savedDrafts.isNotEmpty;
    _draftFocus.unfocus();
    _chat.setStagedAttachments(next.attachments);
    _chat.setContextAnchor(next.anchor);
    // 先整体替换正文，避免带选区赋值被内联引用控制器识别为局部删改。
    _draft.text = next.value.text;
    if (next.value.selection.isValid &&
        next.value.selection.end <= _draft.text.length) {
      _draft.selection = next.value.selection;
    }
  }

  Widget switcher() => ListenableBuilder(
    listenable: _chat.desktop,
    builder: (_, _) => _chat.desktop.active == null && !_chat.desktop.opening
        ? _phoneSwitcher()
        : const SizedBox.shrink(),
  );

  Widget _phoneSwitcher() {
    final owner = _draftOwner;
    final drafts = _savedDrafts[owner];
    if (drafts == null || drafts.isEmpty) return const SizedBox.shrink();
    final next = drafts.first;
    final count = next.attachments.length;
    final suffix = count == 0 ? '' : '（含 $count 个附件）';
    return AppButton(
      variant: AppButtonVariant.neutralText,
      key: const ValueKey('partner_switch_draft'),
      onPressed: () {
        if (_chat.desktop.active != null ||
            _draftOwner != owner ||
            drafts.isEmpty ||
            drafts.first != next) {
          return;
        }
        _refreshDraft(() {
          drafts.removeAt(0);
          if (drafts.isEmpty) _savedDrafts.remove(owner);
          _switchDraft(next);
        });
      },
      label: '切换到另一份草稿$suffix',
    );
  }
}
