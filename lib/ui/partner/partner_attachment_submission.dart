/// 一次伙伴对话附件提交的输入身份、变动监听与原件核实。
///
/// 监听在构造时挂上，直到提交写入或失败退出才摘除。核对期间正文、附件或引用
/// 发生任何变动都使本次提交失效，避免等待原件读取时把别的草稿或附件发出去。
library;

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/widgets.dart' show TextEditingController, TextSelection;

import '../../router/input_ref.dart';
import '../../services/file_library/chat_attachment_io.dart'
    show verifySubmittedChatAttachments;
import '../../services/file_library/chat_attachment_service.dart'
    show ChatStagedAttachment;
import '../../widgets/common/quote_aware_text_editing_controller.dart';
import 'partner_context_anchor.dart';
import 'partner_chat_view_models.dart' show PartnerMessageAttachment;

final class PartnerAttachmentSubmission {
  PartnerAttachmentSubmission({
    required TextEditingController? draftController,
    required ValueNotifier<List<ChatStagedAttachment>> stagedAttachments,
    required ValueNotifier<PartnerContextAnchor?> contextAnchor,
    required String persona,
    required String scope,
    required DateTime localTime,
  }) : _draft = draftController,
       _stagedAttachments = stagedAttachments,
       _contextAnchor = contextAnchor,
       rawDraft = draftController?.text ?? '',
       selection = draftController?.selection,
       staged = List<ChatStagedAttachment>.unmodifiable(
         stagedAttachments.value,
       ),
       _quotedItem = contextAnchor.value {
    text = draftController is QuoteAwareTextEditingController
        ? draftController.serializeForSend()
        : rawDraft.trim();
    inputRef = InputRef.capture(
      persona: persona,
      scope: scope,
      localTime: localTime,
      quotedItem: _quotedItem,
      attachmentCount: staged.length,
    );
    _contextAnchor.addListener(_watchStaged);
    _draft?.addListener(_watchDraft);
    _stagedAttachments.addListener(_watchStaged);
  }

  final TextEditingController? _draft;
  final ValueNotifier<List<ChatStagedAttachment>> _stagedAttachments;
  final ValueNotifier<PartnerContextAnchor?> _contextAnchor;
  final PartnerContextAnchor? _quotedItem;
  final String rawDraft;
  final TextSelection? selection;
  final List<ChatStagedAttachment> staged;

  late final String text;
  late final InputRef inputRef;
  bool _changed = false;
  bool _watching = true;

  bool get hasQuotedContext =>
      _quotedItem != null ||
      (_draft is QuoteAwareTextEditingController && _draft.hasQuotes);

  bool get isEmpty => text.isEmpty && staged.isEmpty;

  /// 按选择时冻结的大小与摘要异步核实全部原件，任一件不符即抛出 [FormatException]。
  Future<List<ChatStagedAttachment>> verifyOriginals() =>
      verifySubmittedChatAttachments(staged);

  List<PartnerMessageAttachment> messageAttachments(
    List<ChatStagedAttachment> verified,
  ) => [
    for (final file in verified)
      PartnerMessageAttachment(
        name: file.name,
        isImage: file.isImage,
        bytes: file.isImage ? file.bytes : null,
      ),
  ];

  String utteranceText(List<ChatStagedAttachment> verified) => text.isNotEmpty
      ? text
      : '已发送附件：${verified.map((file) => file.name).join('、')}';

  /// 目标会话/运行器未变，且核对期间正文、附件和引用都没有动过。
  bool stillMatches({required bool Function() targetIsOriginal}) {
    if (!targetIsOriginal() || _changed) return false;
    if ((_draft?.text ?? '') != rawDraft) return false;
    final List<ChatStagedAttachment> current = _stagedAttachments.value;
    if (current.length != staged.length) return false;
    for (int i = 0; i < staged.length; i += 1) {
      if (!identical(current[i], staged[i])) return false;
    }
    return _contextAnchor.value == _quotedItem;
  }

  void stop() {
    if (!_watching) return;
    _watching = false;
    _contextAnchor.removeListener(_watchStaged);
    _draft?.removeListener(_watchDraft);
    _stagedAttachments.removeListener(_watchStaged);
  }

  void _watchDraft() {
    if ((_draft?.text ?? '') != rawDraft) _changed = true;
  }

  void _watchStaged() {
    _changed = true;
  }
}
