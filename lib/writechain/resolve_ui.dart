/// 回执的三级呈现（契约点名文件；§0.27.2 薄封装先例）。
///
/// **主体在哪**：回执的**事实来源**是 `WriteChainResult`（`write_chain.dart`）
/// 与域提交器的 `DomainBatchResult`——它们带真实 ID 与稳定码。卡片渲染主体在
/// `widgets/common/confirm_card_view.dart`。
///
/// **本文件不做什么**：不产生任何新事实（只从既有结果对象投影）、
/// 不读库、不拼 UI。它提供契约要求的三级形态：
/// 1. 机读（JSON 可解码的 Map，供审计与跨面对账）；
/// 2. 自然语言（给用户的一句话，稳定码不直接暴露成人话里的异常串）；
/// 3. 卡片行（`List<String>`，由卡片组件按行渲染，本文件不含 Widget）。
///
/// 措辞纪律：`recordIds` 是域提交器读回的真实业务 ID；失败时**只**报稳定码，
/// 不带异常正文（`09` 证据纪律同款）。
library;

import 'dart:convert';

import 'write_chain.dart';

/// 回执三级呈现（纯静态）。
abstract final class ResolveUi {
  /// 1. 机读形态。`WriteChainResult` 的逐字段投影，键序固定（确定性）。
  static Map<String, Object?> machine(WriteChainResult result) =>
      <String, Object?>{
        'ok': result.ok,
        'committedSteps': result.committedSteps,
        'recordIds': List<String>.unmodifiable(result.committedIds),
        if (result.code != null) 'code': result.code,
        if (result.failedStepIndex != null)
          'failedStepIndex': result.failedStepIndex,
      };

  /// 机读形态的 JSON 串（审计落盘用）。
  static String machineJson(WriteChainResult result) =>
      jsonEncode(machine(result));

  /// 2. 自然语言一句话（成功报「已创建 + 数量」，失败报稳定码语义）。
  ///
  /// [failureCode] 为编排层（`partner_write_flow.dart`）的稳定码：
  /// 预校验拒绝、闸门拒绝时也走这里，保证三个形态同源。
  static String narration(WriteChainResult? result, {String? failureCode}) {
    if (failureCode != null) {
      return '写入没有执行（$failureCode）。';
    }
    if (result == null) return '还没有回执。';
    if (result.ok) {
      final int n = result.committedIds.length;
      return n == 0 ? '执行完成，没有产生新记录。' : '已创建 $n 条记录。';
    }
    return '执行在第 ${(result.failedStepIndex ?? 0) + 1} 步停止（${result.code}）。';
  }

  /// 失败回执的主句：先说清已经提交多少步、哪一步没有完成。
  ///
  /// 结果未知（`plan_needs_human` / `engine_frame_not_terminal`）时只说
  /// 「还没确认」，不把未核实的结果写成失败，也不暗示已经回滚。
  static String failureHeadline(
    WriteChainResult? result, {
    String? failureCode,
  }) {
    if (result != null) {
      if (result.ok) return '已完成';
      final int committed = result.committedSteps;
      final int? failedStep = result.failedStepIndex == null
          ? null
          : result.failedStepIndex! + 1;
      final String? code = (result.code ?? failureCode)?.trim();
      final bool outcomeUnknown =
          code == 'plan_needs_human' || code == 'engine_frame_not_terminal';
      if (outcomeUnknown) {
        if (committed > 0 && failedStep != null) {
          return '已提交 $committed 步，第 $failedStep 步结果还没确认';
        }
        if (failedStep != null) return '第 $failedStep 步结果还没确认';
        return committed > 0 ? '已提交 $committed 步，后面的步骤结果还没确认' : '结果还没确认';
      }
      if (committed > 0 && failedStep != null) {
        return '已提交 $committed 步，第 $failedStep 步没完成';
      }
      if (committed > 0) return '已提交 $committed 步，后面的步骤没完成';
      if (failedStep != null) return '第 $failedStep 步没完成，没有提交任何步骤';
      return '没有提交任何步骤';
    }
    final String code = failureCode?.trim() ?? '';
    if (code.isEmpty) return '没有收到执行回执，结果还没有确认';
    final String? known = _knownFailureReasonOf(code);
    if (known != null) return known;
    return '这次变更没有执行';
  }

  /// 失败原因：给用户看得懂的一句话；未知稳定码保留原文供核对。
  ///
  /// 与 [failureHeadline] 相同的内容不重复返回。
  static String? failureReason(
    WriteChainResult? result, {
    String? failureCode,
  }) {
    if (result != null) {
      if (result.ok) return null;
      final String code = (result.code ?? failureCode ?? '').trim();
      if (code.isEmpty) return null;
      final String? known = _knownFailureReasonOf(code);
      if (known != null) return known;
      return code;
    }
    final String code = failureCode?.trim() ?? '';
    if (code.isEmpty) return null;
    final String? known = _knownFailureReasonOf(code);
    if (known != null) return null;
    return code;
  }

  /// 已经提交的步骤不会因为后续步骤失败而自动撤回。
  static String? failureRetentionNote(WriteChainResult? result) {
    if (result == null || result.ok || result.committedSteps <= 0) return null;
    return '已提交的 ${result.committedSteps} 步会保留，不会自动撤回。';
  }

  /// 3. 卡片行：确认卡回执态里按行渲染的字符串（不含 Widget）。
  static List<String> cardLines(
    WriteChainResult? result, {
    String? failureCode,
  }) {
    if (result != null) {
      if (result.ok) {
        return <String>[
          if (result.committedIds.isEmpty)
            '执行完成，没有产生新记录'
          else ...<String>[
            '已创建 ${result.committedIds.length} 条记录',
            '记录号：${result.committedIds.join('、')}',
          ],
          '共提交 ${result.committedSteps} 步',
        ];
      }
      final String? reason = failureReason(result, failureCode: failureCode);
      final String? note = failureRetentionNote(result);
      return <String>[
        failureHeadline(result, failureCode: failureCode),
        if (reason != null) '原因：$reason',
        ?note,
      ];
    }
    if (failureCode != null) {
      final String? reason = failureReason(null, failureCode: failureCode);
      return <String>[
        failureHeadline(null, failureCode: failureCode),
        if (reason != null) '原因：$reason',
      ];
    }
    return <String>[failureHeadline(null)];
  }

  static String? _knownFailureReasonOf(String? code) {
    final String value = code?.trim() ?? '';
    if (value.isEmpty) return null;
    if (value.startsWith('precheck_')) return '执行前检查没有通过';
    return switch (value) {
      'domain_step_failed' => '写入时遇到问题，后面的步骤没有继续',
      'plan_needs_human' => '需要先核对这一项，再决定是否继续',
      'transition_rejected' => '这条提案的状态已经变了',
      'plan_not_found' => '原提案已经找不到了',
      'plan_not_executable' => '这条提案现在不能执行',
      'too_many_steps' => '步骤太多，这次没有执行',
      'no_executor_for_domain' => '没有找到能执行这类内容的方式',
      'engine_ledger_not_wired' => '执行记录还没准备好',
      'engine_frame_not_terminal' => '执行还没有给出最终结果',
      'claim_lost' => '这条步骤已经被别处处理',
      'no_pending_step' => '没有还需要执行的步骤',
      'partial' => '还有部分步骤没有完成',
      'failed' => '没有全部完成，请先核对原记录',
      _ => null,
    };
  }
}
