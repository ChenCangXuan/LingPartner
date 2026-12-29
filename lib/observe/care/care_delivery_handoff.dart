/// 主动关怀回合结果的待展示交接表。
///
/// 模型产出可见回复只说明「已经写好」，不代表用户已经看见：
/// - 原位可见（主对话/快聊在屏）→ 投递面立即确认；
/// - 悬浮气泡 → 原生确认卡片挂上屏后才确认；
/// - 安静角标 / 锁屏通知 → 留在交接表里，等用户回到主对话或快聊再按当时时刻尝试确认
///   （超过候选有效期时协调器自动判 expired，不计打扰）。
library;

import 'care_presentation_binding.dart';

class CarePendingHandoff {
  const CarePendingHandoff({
    required this.decisionId,
    required this.replySeq,
    required this.personaKey,
    this.occurrenceId,
    this.planVersion,
  });

  final String decisionId;
  final int replySeq;
  final String personaKey;
  final String? occurrenceId;
  final int? planVersion;
}

class CareDeliveryHandoff {
  CareDeliveryHandoff._();

  static final CareDeliveryHandoff instance = CareDeliveryHandoff._();

  final Map<int, List<CarePendingHandoff>> _byReplySeq =
      <int, List<CarePendingHandoff>>{};

  void registerForReply({
    required int replySeq,
    required String personaKey,
    required Iterable<CarePendingHandoff> items,
  }) {
    final List<CarePendingHandoff> list = items
        .where((CarePendingHandoff e) => e.decisionId.trim().isNotEmpty)
        .toList(growable: false);
    if (list.isEmpty) return;
    _byReplySeq[replySeq] = list;
    while (_byReplySeq.length > 32) {
      _byReplySeq.remove(_byReplySeq.keys.first);
    }
  }

  List<CarePendingHandoff> takeForReply(int? replySeq) {
    if (replySeq == null) return const <CarePendingHandoff>[];
    return _byReplySeq.remove(replySeq) ?? const <CarePendingHandoff>[];
  }

  bool hasForReply(int? replySeq) =>
      replySeq != null && (_byReplySeq[replySeq]?.isNotEmpty ?? false);

  void requeueForReply({
    required int replySeq,
    required Iterable<CarePendingHandoff> items,
  }) {
    final List<CarePendingHandoff> list = items.toList(growable: false);
    if (list.isEmpty) return;
    _byReplySeq.putIfAbsent(replySeq, () => <CarePendingHandoff>[]).addAll(list);
  }

  void restore(Iterable<CarePendingHandoff> items) {
    for (final CarePendingHandoff item in items) {
      requeueForReply(replySeq: item.replySeq, items: <CarePendingHandoff>[item]);
    }
  }

  /// 用户打开主对话或快聊（回复历史原位可见）时，取走所有待确认项。
  List<CarePendingHandoff> drainAllPending() {
    final List<CarePendingHandoff> all = <CarePendingHandoff>[
      for (final List<CarePendingHandoff> list in _byReplySeq.values)
        ...list,
    ];
    _byReplySeq.clear();
    return all;
  }

  /// 指定回复的候选已在用户眼前展示（原位可见或卡片确认上屏），执行幂等确认。
  void confirmReply(int? replySeq, String presentationRef) {
    for (final CarePendingHandoff item in takeForReply(replySeq)) {
      _ack(item.decisionId, presentationRef);
    }
  }

  /// 关闭指定回复下未展示的候选（例如外部投递放弃、被其它界面顶替）。
  void closeReply(int? replySeq, String reason) {
    for (final CarePendingHandoff item in takeForReply(replySeq)) {
      CarePresentationBinding.current?.closeUnpresented(item.decisionId, reason);
    }
  }

  /// 用户主动打开主对话/快聊，历史回复已在屏：对所有尚未确认的候选尝试确认。
  void confirmAllVisibleInStream(String presentationRef) {
    for (final CarePendingHandoff item in drainAllPending()) {
      _ack(item.decisionId, presentationRef);
    }
  }

  void confirmAllHandoffs(List<CarePendingHandoff> items, String presentationRef) {
    for (final CarePendingHandoff item in items) {
      _ack(item.decisionId, presentationRef);
    }
  }

  static void _ack(String decisionId, String presentationRef) {
    CarePresentationBinding.current?.acknowledge(
      decisionId: decisionId,
      presentationRef: '$presentationRef:$decisionId',
    );
  }

  void clear() => _byReplySeq.clear();
}
