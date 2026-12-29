/// 只描述确认卡的显示状态，执行写入仍由原流程负责。
library;

import '../../core/partner/present_result.dart';
import '../../core/partner/todo_batch.dart';
import '../../writechain/confirm_card.dart';
import '../../writechain/write_chain.dart';

/// 确认卡的状态机（与提案状态同构，不另建第二套事实）。
enum ConfirmCardPhase {
  /// 待用户处置（提案已冻结，`proposed`）。
  pending,

  /// 用户已点确认，闸门与写链在跑（瞬态）。
  confirming,

  /// 已确认并已执行完成（回执携带 `WriteChainResult`）。
  committed,

  /// 用户取消（提案 `cancelled`，已 committed 的事实保留——`cancel` 的既有语义）。
  cancelled,

  /// 确认被拒或执行被停（`failureCode` 说明是哪一步、为什么）。
  failed,
}

/// 一张确认卡的全部呈现状态（不可变；更新走 [copyWith]）。
class ConfirmCardState {
  const ConfirmCardState({
    required this.planId,
    required this.summary,
    required this.phase,
    this.receipt,
    this.results = const [],
    this.todoBatch,
    this.failureCode,
    this.bodyText = '',
  });

  final String planId;

  /// 七要素摘要（`ConfirmCardBuilder.build` 的产物，确定性）。
  final ConfirmCardSummary summary;

  final ConfirmCardPhase phase;

  /// 执行回执（`committed` / 部分提交的 `failed` 时非空）。
  final WriteChainResult? receipt;

  /// 仅来自本提案已提交步骤的真实对象，未确认时为空。
  final List<PresentResult> results;

  /// 保留电脑确认过的明细，暂停后也能原位逐项阅读。
  final TodoBatch? todoBatch;

  /// 稳定失败码（预校验拒绝 / 闸门拒绝 / 执行停止）。不含异常正文。
  final String? failureCode;

  /// 可展开的正文（从步骤 payload 抽取；折叠渲染由卡片组件决定）。
  final String bodyText;

  ConfirmCardState copyWith({
    ConfirmCardPhase? phase,
    WriteChainResult? receipt,
    String? failureCode,
    String? bodyText,
  }) => ConfirmCardState(
    planId: planId,
    summary: summary,
    phase: phase ?? this.phase,
    receipt: receipt ?? this.receipt,
    results: results,
    todoBatch: bodyText == null || bodyText == this.bodyText ? todoBatch : null,
    failureCode: failureCode ?? this.failureCode,
    bodyText: bodyText ?? this.bodyText,
  );
}
