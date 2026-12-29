part of 'desktop_live_session.dart';

/// The persisted proposal is the source of the preview, the decision and
/// the destination of its receipt. Never parse identifiers out of chat text.
PartnerMessage _projectMessage(
  RpcValues item,
  RpcValues? plan,
  bool busy,
  String? progress,
  String persona,
) {
  final at = DateTime.fromMillisecondsSinceEpoch(item['at'] as int);
  final fromPartner = item['role'] == 'assistant';
  final text = item['text'] as String;
  if (plan == null || !fromPartner) {
    return PartnerMessage(
      text: item['planId'] == null ? text : '这份草稿暂时无法读取，请刷新对话。',
      fromPartner: fromPartner,
      createdAt: at,
    );
  }
  if (plan['kind'] == 'collection') {
    try {
      return PartnerMessage(
        text: '',
        fromPartner: true,
        createdAt: at,
        collection: desktopCollectionMessage(
          persona: persona, message: item, plan: plan, busy: busy,
        ),
      );
    } on FormatException {
      return PartnerMessage(
        text: '暂时无法核对这次收藏，请刷新对话。',
        fromPartner: true,
        createdAt: at,
      );
    }
  }
  try {
    plan = displayDesktopPlan(plan);
  } on FormatException {
    return PartnerMessage(
      text: '暂时无法核对这篇笔记的原件，请刷新对话。',
      fromPartner: true,
      createdAt: at,
    );
  }
  final title = plan['title'] as String;
  final body = plan['body'] as String;
  final start = DateTime.tryParse(plan['start'] as String? ?? '')?.toLocal();
  final (kind, badge, target, message) = switch (plan['kind']) {
    'task' => (PartnerContextAnchorKind.task, '我的待办', 'task', '已记到我的待办。'),
    'note' => (PartnerContextAnchorKind.record, '笔记', 'record', '已保存到笔记。'),
    'revise' => (
      PartnerContextAnchorKind.mission,
      '交办的事',
      '更新交办',
      '我会按新的约定继续办。',
    ),
    _ => (PartnerContextAnchorKind.mission, '交办的事', '交办', '我接下了，进展和成品会放在这里。'),
  };
  if (plan['status'] == 'committed' &&
      plan['kind'] == 'task' &&
      plan['items'] is List) {
    final results = PresentResult.desktopReceipts(plan);
    return PartnerMessage(
      text: results.isEmpty
          ? '这批待办的保存结果还无法核实，请刷新对话。'
          : '已加入我的待办，共 ${results.length} 项。',
      results: results,
      todoReceipt: !busy && results.isNotEmpty && plan['undoUntil'] is int
          ? (id: plan['planId'] as String, until: plan['undoUntil'] as int)
          : null,
      fromPartner: true,
      createdAt: at,
    );
  }
  if (plan['status'] == 'committed') {
    final record = plan['recordId'];
    final result = PresentResult.desktopReceipt(plan);
    if (record is! String ||
        record.isEmpty ||
        (kind != PartnerContextAnchorKind.mission && result == null)) {
      return PartnerMessage(
        text: '「$title」的保存结果还无法核实，请刷新对话。',
        fromPartner: true,
        createdAt: at,
      );
    }
    return PartnerMessage(
      text: progress ?? message,
      results: [?result],
      fromPartner: true,
      createdAt: at,
      contextAnchor: PartnerContextAnchor(
        kind: kind,
        targetId: record,
        badgeLabel: badge,
        title: title,
      ),
    );
  }
  if (plan['status'] == 'undone') {
    final removed = (plan['removedIds'] as List).length;
    final kept = (plan['items'] as List).length - removed;
    return PartnerMessage(
      results: PresentResult.desktopReceipts(plan),
      text: '已撤销 $removed 项待办。${kept == 0 ? '' : '另有 $kept 项已变动，未撤销。'}',
      fromPartner: true,
      createdAt: at,
    );
  }
  if (plan['status'] == 'unknown') {
    return PartnerMessage(
      text: '「$title」的结果还没有核实。请先查看原记录，我不会自动再做一次。',
      fromPartner: true,
      createdAt: at,
    );
  }
  final phase = switch (plan['status']) {
    'pending' => busy ? ConfirmCardPhase.confirming : ConfirmCardPhase.pending,
    'confirming' => ConfirmCardPhase.confirming,
    'cancelled' => ConfirmCardPhase.cancelled,
    _ => ConfirmCardPhase.failed,
  };
  return PartnerMessage(
    text: switch (phase) {
      ConfirmCardPhase.cancelled => '已取消这份草稿。',
      ConfirmCardPhase.failed => '这份草稿没能执行，请先核对当前记录。',
      _ => text,
    },
    fromPartner: true,
    createdAt: at,
    card: ConfirmCardState(
      planId: plan['planId'] as String,
      todoBatch: _matchingTodoBatch(plan),
      bodyText: plan['fileIds'] is List
          ? '$body\n\n改稿会使用本轮选中的 ${(plan['fileIds'] as List).length} 份原件。'
          : body,
      phase: phase,
      summary: ConfirmCardSummary(
        title: title,
        targetKind: target,
        bodyLength: body.runes.length,
        stepCount: (plan['items'] as List?)?.length ?? 1,
        when: start?.toString().substring(0, 16),
      ),
    ),
  );
}

TodoBatch? _matchingTodoBatch(RpcValues plan) {
  if (plan['kind'] != 'task' || plan['items'] is! List) return null;
  try {
    final batch = TodoBatch.parse(plan['items']);
    return batch.body == plan['body'] ? batch : null;
  } on FormatException {
    return null;
  }
}
