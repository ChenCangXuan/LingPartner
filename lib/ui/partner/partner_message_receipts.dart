part of 'partner_message_bubble.dart';

// 一张确认卡可含多条待办。只统计本卡尚未完成的业务项，
// 不把执行步骤、已经产生的结果或同轮直写的笔记算作失败。
int _unfinishedCount(List<ConfirmCardState> cards) {
  var total = 0;
  for (final card in cards) {
    if (card.phase != ConfirmCardPhase.failed) continue;
    final summary = card.summary;
    final expected = summary.stepCount - summary.hiddenEngineStepCount;
    // 纯业务批次即使有预览读取失败，也不能把回执确认过的项算作未完成。
    final committed = card.receipt?.committedSteps ?? 0;
    final done =
        summary.hiddenEngineStepCount == 0 && committed > card.results.length
        ? committed
        : card.results.length;
    if (expected > done) total += expected - done;
  }
  return total;
}

void _openDesktopResult(
  PresentResult item,
  ValueChanged<PartnerContextAnchor> onTapContextAnchor,
) {
  final task = item.kind == PresentKind.task;
  onTapContextAnchor(
    PartnerContextAnchor(
      kind: task
          ? PartnerContextAnchorKind.task
          : PartnerContextAnchorKind.record,
      targetId: item.id,
      badgeLabel: task ? '我的待办' : '笔记',
      title: item.title,
    ),
  );
}

extension _PartnerMixedReceipt on PartnerMessageBubble {
  Widget _mixedDelivery(PartnerDeliveryMessage group) {
    final openAnchor = onTapContextAnchor;
    final direct = group.parts
        .expand((m) => m.presented)
        .every((item) => item.source == PresentSource.desktop);
    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: PartnerChatMetrics.bubblePartnerMaxWidthFor(screenWidth),
        ),
        child: PartnerMixedDelivery(
          key: ValueKey(group.stableTimestampKey),
          parts: group.parts,
          onConfirm: onConfirmCard,
          onCancel: onCancelCard,
          onOpenResult:
              onOpenResult ??
              (openAnchor != null && direct
                  ? (item) => _openDesktopResult(item, openAnchor)
                  : null),
          canOpenCollection: canOpenCollection,
          openCollection: openCollection,
          openRemoteCollection: openRemoteCollection,
          receiptAction: receiptAction,
        ),
      ),
    );
  }
}
