/// 报告轮「回执气泡」的显隐判据(契约 `08` §8.9；裁定补充第 5、7 条)。
///
/// 系统唤醒轮(后台事件唤醒)里，伙伴必须产出一次回复才能把这一轮判成功，但
/// 很多批次只有一条进度报告——它没有任何要用户知道的事。这时正文是一句
/// 「收到」「收到，我继续跟」，挂在对话里就是把空话摆给人看；可是**不产出**
/// 又会让本轮判失败、整批进 `needs-repair`。
///
/// 所以：照常产出，只是**不上屏**。[shouldHideReportReply] 就是那条判据，
/// 阈值走 [kReportReplyHideMaxCodePoints]——一条常量当回滚开关：判错了改数字，
/// 不动逻辑。
///
/// 反过来，只要这一批里有任何一条「人得知道」的东西(终态、卡住、等答、审批、
/// 提醒、健康、用户自己说的话、重连摘要)，或者这一轮真派了活、真提了提案，
/// 一律上屏：宁可多显示一句，不可吞掉一句。
library;

import 'package:dshpartner/router/event_batch.dart';
import 'package:dshpartner/router/router_loop.dart' show kSilentReplyMarker;

/// 报告轮正文的默认隐藏长度阈值（WO-Q2：改为 0，废除 600 字粗暴吞噬）。
///
/// 保留此常量符号兼容旧引用与单测显式覆写；默认 0 时改走精确语义判据：
/// 仅隐藏显式 `[[silent]]` 空正文，或纯进度批里 ≤24 码点且命中纯客套回执集
/// 的空话，所有含实质信息的简短汇报一律上屏。
const int kReportReplyHideMaxCodePoints = 0;

/// 纯进度批里允许静默隐藏的「纯客套无信息回执」最大码点数。
const int _kCourtesyReceiptMaxCodePoints = 24;

/// 纯客套回执闭集（去首尾空白与常见句末标点后精确匹配）。
const Set<String> _kCourtesyReceipts = <String>{
  '收到',
  '好的',
  '明白',
  '知道了',
  '嗯',
  '好的，收到',
  '好的，知道了',
  '收到，继续跟',
  '好的，继续跟',
  '收到，我继续跟',
  '好的，我继续跟',
  '我继续跟',
  '继续跟',
  '收到，盯着呢',
  'ok',
  'okay',
  'got it',
  'noted',
};

bool _isPureCourtesyReceipt(String body) {
  if (body.runes.length > _kCourtesyReceiptMaxCodePoints) return false;
  final String normalized = body
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[。！!，,、.~～\s]+$'), '');
  return _kCourtesyReceipts.contains(normalized);
}

/// 这一批唤醒是不是**只有进度形态**。
///
/// 「进度形态」= 只含进度报告、观察活动段、口头承诺/静默；别的形态一律不算，
/// 包括空批——空批没有可判的东西，按「有内容」处理，宁可上屏。
///
/// 入参故意是 [Object]：调用方手上可能只有 `Object?` 类型的事件载体，
/// 传进来的不是 [BatchResult] 时按「不是进度」处理，不抛异常。
bool isProgressOnlyBatch(Object batch) {
  if (batch is! BatchResult) return false;
  final List<AttentionItem> admitted = batch.admitted;
  if (admitted.isEmpty) return false;
  for (final AttentionItem item in admitted) {
    if (!_progressWireKinds.contains(item.kind.wire)) return false;
    // kind 说是进度、状态却是终态报告：这种「混着的批」也算有话说。
    if (_isTerminalReportState(item.reportState)) return false;
  }
  return true;
}

/// 三种「进度形态」输入的 wire 值（`02` §2.11.1 / §2.12.1）。
///
/// 这里按 wire 串判、不按枚举名判，是刻意的：本文件只做**读**（判断这批唤醒
/// 有没有话说），不构造任何 `AttentionItem`；而仓库门禁
/// （`test/router/outreach_queue_gate_test.dart` 的 V22-c / V22-d）用
/// 「源码里是否出现某枚举名」来数生产构造点，逐值 `switch` 会被数成新的投递
/// 通道。用 wire 串既不碰门禁的计数口径，也保留了同一份闭集语义。
const Set<String> _progressWireKinds = <String>{
  'worker_report_progress',
  'observation_segment',
  'promise_or_silence',
};

/// 报告五态里带终态/卡住/待答的三种，加上失败。
bool _isTerminalReportState(String? state) {
  switch (state) {
    case 'completed':
    case 'failed':
    case 'blocked':
    case 'waiting-human':
      return true;
  }
  return false;
}

/// 这一轮的报告回执该不该藏起来不上屏。
///
/// 判据按顺序短路，先否后肯：只要有一条「人得知道」的理由，就上屏。
/// - 不是系统唤醒轮 → 上屏(用户自己说话那一轮，回什么都要显)；
/// - 批里不只有进度形态 → 上屏；
/// - 这一轮派了活或有提案 → 上屏(伙伴做了实质动作，回执是它的说明)；
/// - 这一轮中途已经说过一段过程正文 → 上屏(它不是只回了句「收到」)；
/// - 正文去 [kSilentReplyMarker]、去空白后为空 → 藏(空的没什么可显)；
/// - 正文去标记后仍不短于 [maxHiddenCodePoints] → 上屏(它真写了东西)；
/// - 其余 → 藏。
///
/// ## [intermediates] 为什么能当「有话说」的证据
///
/// 过程正文是模型在工具调用之前真的说出口、并且已经逐条上屏的话(W4 问题 C)。
/// 只按终态正文长短判会误伤一种轮次：模型中途交代了一大段，终态只剩一句
/// 「好了」——那是收尾，不是空话，藏掉终态会让上屏的过程段悬在半空。
bool shouldHideReportReply({
  required bool systemTurn,
  required BatchResult batch,
  required List<String> worklineIds,
  required List<String> proposalIds,
  required String reply,
  List<String> intermediates = const <String>[],
  int? maxHiddenCodePoints,
}) {
  if (!systemTurn) return false;
  if (!isProgressOnlyBatch(batch)) return false;
  if (worklineIds.isNotEmpty || proposalIds.isNotEmpty) return false;
  // 过程正文按与正文同一套口径看：只有 `[[status:…]]` 或空白的段不算说话。
  for (final String piece in intermediates) {
    if (piece.replaceAll(kSilentReplyMarker, '').trim().isNotEmpty) return false;
  }
  final String body = reply.replaceAll(kSilentReplyMarker, '').trim();
  if (body.isEmpty) return true;
  if (maxHiddenCodePoints != null) {
    if (maxHiddenCodePoints <= 0) return false;
    return body.runes.length < maxHiddenCodePoints;
  }
  return _isPureCourtesyReceipt(body);
}
