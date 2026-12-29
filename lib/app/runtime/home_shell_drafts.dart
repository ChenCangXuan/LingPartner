/// 原生与快聊发起「展开完整对话」的草稿与事项引用交接。
library;

import 'package:flutter/foundation.dart' show immutable;

import '../../core/logging/app_logger.dart';
import '../../ui/partner/partner_context_anchor.dart';
import './app_runtime_container.dart';

/// 完整对话升格交接载荷：同时携带未发草稿与可选事项引用锚点。
@immutable
class PendingConversationHandoff {
  const PendingConversationHandoff({
    required this.draft,
    this.contextAnchor,
  });

  final String draft;
  final PartnerContextAnchor? contextAnchor;
}

/// 待投递给 AppShell 伙伴页的完整对话草稿（原生侧发起时写入）。
String? get pendingFullConversationDraft =>
    AppRuntimeContainer.instance.pendingFullConversationDraft;

set pendingFullConversationDraft(String? value) =>
    AppRuntimeContainer.instance.pendingFullConversationDraft = value;

/// 待投递给 AppShell 伙伴页的完整对话事项引用锚点。
PartnerContextAnchor? get pendingFullConversationAnchor =>
    AppRuntimeContainer.instance.pendingFullConversationAnchor;

set pendingFullConversationAnchor(PartnerContextAnchor? value) =>
    AppRuntimeContainer.instance.pendingFullConversationAnchor = value;

/// 等待 HomeShell 挂监听的回调（App 冷启动、首帧还没建时用）。
void Function(String draft)? get homeShellDraftListener =>
    AppRuntimeContainer.instance.homeShellDraftListener;

set homeShellDraftListener(void Function(String draft)? value) =>
    AppRuntimeContainer.instance.homeShellDraftListener = value;

/// 原生或快聊发起展开完整对话，切到 App 内的伙伴页并无损携带草稿与引用锚点。
void openFullConversationFromNative(
  String draft, {
  PartnerContextAnchor? contextAnchor,
}) {
  AppRuntimeContainer.instance.pendingFullConversationAnchor = contextAnchor;
  final void Function(String)? listener = homeShellDraftListener;
  if (listener != null) {
    listener(draft);
    return;
  }
  AppRuntimeContainer.instance.pendingFullConversationDraft = draft;
  AppLogger.instance.i(
    '完整对话交接已暂存，等 HomeShell 就绪 len=${draft.length} '
    'hasAnchor=${contextAnchor != null}',
    tag: LogTag.nav,
  );
}

/// 以结构化交接对象展开完整对话。
void openFullConversationWithHandoff(PendingConversationHandoff handoff) {
  openFullConversationFromNative(
    handoff.draft,
    contextAnchor: handoff.contextAnchor,
  );
}
