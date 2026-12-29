library;

import 'package:flutter/material.dart';

import '../../app/runtime/remote_session_bootstrap.dart'
    show globalHostAskBridge;
import '../../remote/host_ask_bridge.dart'
    show
        HostAskAnswer,
        HostAskBridge,
        HostAskEntry,
        HostAskStatus,
        HostAskSubmitResult;
import '../../widgets/common/app_toast.dart' show AppToast, ToastType;

/// 用户对一张宿主卡作出的决定。
class HostAskDecision {
  const HostAskDecision.approval(this.decisionWire)
    : answers = const <String, List<String>>{};

  const HostAskDecision.answers(this.answers) : decisionWire = null;

  /// `allowed-once` / `rejected`（审批卡）。
  final String? decisionWire;

  /// 问题 id → 选中的标签（提问卡）。
  final Map<String, List<String>> answers;
}

enum HostAskUiSubmitOutcome { answered, submitted, ignored, failed }

/// UI 侧对一次回投的如实归档，不把忽略或空结果当成成功。
class HostAskUiSubmitResult {
  const HostAskUiSubmitResult(
    this.outcome, {
    this.currentEntry,
    this.requestResolved = false,
  });

  final HostAskUiSubmitOutcome outcome;
  final HostAskEntry? currentEntry;

  /// 原请求是否已经离开待答（已答、撤回、失效或换题）。
  final bool requestResolved;

  bool get accepted =>
      outcome == HostAskUiSubmitOutcome.answered ||
      outcome == HostAskUiSubmitOutcome.submitted;
}

HostAskEntry? _findEntry(HostAskBridge bridge, String eventId) {
  for (final HostAskEntry entry in bridge.entries) {
    if (entry.request.eventId == eventId) return entry;
  }
  return null;
}

bool _isResolved(HostAskEntry? current, HostAskEntry? expectedEntry) {
  if (current == null || !current.isPending) return true;
  if (expectedEntry != null && !identical(current, expectedEntry)) return true;
  return false;
}

String _ignoredMessage(HostAskEntry? current, HostAskEntry? expectedEntry) {
  if (current == null) return '这条请求已经撤回，不用再答了。';
  final String? label = current.answeredLabel?.trim();
  switch (current.status) {
    case HostAskStatus.answered:
      return label == null || label.isEmpty ? '这条已经答过了。' : '这条已经答过了：$label';
    case HostAskStatus.submitted:
      return label == null || label.isEmpty
          ? '已提交，等待电脑确认。'
          : '已提交：$label，等待电脑确认。';
    case HostAskStatus.expired:
      return '这条已经失效，不用再答了。';
    case HostAskStatus.pending:
      if (expectedEntry != null && !identical(current, expectedEntry)) {
        return '原问题已经更新，请重新查看后再答。';
      }
      return '这条暂时不能提交，请稍后再试。';
  }
}

void _showToast(BuildContext context, String message, ToastType type) {
  if (context.mounted) AppToast.show(context, message: message, type: type);
}

/// 把用户决定交给当前桥，并返回可核对的 UI 结果。
Future<HostAskUiSubmitResult> submitHostAskAnswer({
  required BuildContext context,
  required String eventId,
  required HostAskDecision decision,
  HostAskEntry? expectedEntry,
  HostAskBridge? bridge,
}) async {
  final HostAskBridge? target = bridge ?? globalHostAskBridge;
  if (target == null) {
    _showToast(context, '电脑端还没连接，这条没有送出。', ToastType.warning);
    return const HostAskUiSubmitResult(HostAskUiSubmitOutcome.failed);
  }
  final String? wire = decision.decisionWire;
  final String label = wire != null
      ? (wire == 'allowed-once' ? '允许这一次' : '不允许')
      : decision.answers.values.expand((List<String> v) => v).join('、');
  try {
    final HostAskSubmitResult result = await target.submitWire(
      eventId,
      expectedEntry: expectedEntry,
      decisionWire: wire,
      answers: <HostAskAnswer>[
        for (final MapEntry<String, List<String>> entry
            in decision.answers.entries)
          HostAskAnswer(questionId: entry.key, selected: entry.value),
      ],
      answeredLabel: label.isEmpty ? null : label,
    );
    final HostAskEntry? current = _findEntry(target, eventId);
    switch (result) {
      case HostAskSubmitResult.answered:
        return HostAskUiSubmitResult(
          HostAskUiSubmitOutcome.answered,
          currentEntry: current,
          requestResolved: true,
        );
      case HostAskSubmitResult.submitted:
        if (context.mounted) {
          _showToast(context, '已提交，等待电脑确认。', ToastType.info);
        }
        return HostAskUiSubmitResult(
          HostAskUiSubmitOutcome.submitted,
          currentEntry: current,
          requestResolved: true,
        );
      case HostAskSubmitResult.ignored:
        final String message = _ignoredMessage(current, expectedEntry);
        if (context.mounted) {
          _showToast(
            context,
            message,
            current?.status == HostAskStatus.submitted
                ? ToastType.info
                : ToastType.warning,
          );
        }
        return HostAskUiSubmitResult(
          HostAskUiSubmitOutcome.ignored,
          currentEntry: current,
          requestResolved: _isResolved(current, expectedEntry),
        );
    }
  } on Object {
    final HostAskEntry? current = _findEntry(target, eventId);
    if (current != null && !current.isPending) {
      final String message = _ignoredMessage(current, expectedEntry);
      if (context.mounted) {
        _showToast(
          context,
          message,
          current.status == HostAskStatus.submitted
              ? ToastType.info
              : ToastType.warning,
        );
      }
      return HostAskUiSubmitResult(
        HostAskUiSubmitOutcome.ignored,
        currentEntry: current,
        requestResolved: true,
      );
    }
    if (context.mounted) {
      _showToast(context, '没有收到电脑确认，请先核对原请求。', ToastType.warning);
    }
    return HostAskUiSubmitResult(
      HostAskUiSubmitOutcome.failed,
      currentEntry: current,
    );
  }
}

/// 兼容既有调用：返回本次是否被桥接受（已提交或已答）。
Future<bool> sendHostAskAnswer({
  required BuildContext context,
  required String eventId,
  required HostAskDecision decision,
  HostAskEntry? expectedEntry,
  HostAskBridge? bridge,
}) async {
  final HostAskUiSubmitResult result = await submitHostAskAnswer(
    context: context,
    eventId: eventId,
    decision: decision,
    expectedEntry: expectedEntry,
    bridge: bridge,
  );
  return result.accepted;
}
