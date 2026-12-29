/// 审批三层到三个面的分发窄接口（契约点名文件；§0.27.2 薄封装先例）。
///
/// **主体在哪**：审批三层的类型、规则、匹配键、决策记录、残局判定全部在
/// `approval_layers.dart`（`ApprovalLayer` / `ApprovalRules` / `ApprovalMatchKey` /
/// `ApprovalDecisionRecord` / `ApprovalResidue`）。AGENTS §7 的硬约束——
/// 「业务确认（壳提案卡）/ 执行审批（DSH `ApprovalRequest`）/ 澄清提问
/// （`UserQuestionRequest`）永不合并」——由那个文件承载。
///
/// **本文件不做什么**：不定义第二套审批类型、不做任何「跨层放行」判断
/// （`ApprovalRules` 的三个 false 就是裁定，这里原样透出）、
/// 不落决策记录、不管 DSH 侧协议帧。这里只有一个映射：
/// 一个 `ApprovalLayer` 应该被呈现到哪个面。
library;

import 'approval_layers.dart';

/// 审批请求的呈现面（三个，与三层一一对应，永不合并）。
enum ApprovalSurface {
  /// 壳提案确认卡（`widgets/common/confirm_card_view.dart` 渲染）。
  proposalCard('proposal-card'),

  /// DSH `ApprovalRequest` 的审批面（原生/通知侧呈现）。
  executionApprovalSheet('execution-approval-sheet'),

  /// `UserQuestionRequest` 的提问面。
  questionSheet('question-sheet');

  const ApprovalSurface(this.wire);

  final String wire;
}

/// 层 → 面的窄分发（纯静态）。
abstract final class ApprovalRouter {
  /// 该层的请求应呈现到哪个面。**一一映射，不存在合并分支**。
  static ApprovalSurface surfaceFor(ApprovalLayer layer) =>
      switch (layer) {
        ApprovalLayer.businessConfirmation => ApprovalSurface.proposalCard,
        ApprovalLayer.executionApproval =>
          ApprovalSurface.executionApprovalSheet,
        ApprovalLayer.clarification => ApprovalSurface.questionSheet,
      };

  /// 业务确认是否授予执行审批？**恒 false**（主体判定见
  /// `ApprovalRules.businessConfirmationGrantsExecution`，此处仅转发）。
  static bool businessGrantsExecution() =>
      ApprovalRules.businessConfirmationGrantsExecution();

  /// 执行审批是否授予业务写？**恒 false**（同上，转发不重写）。
  static bool executionGrantsBusiness() =>
      ApprovalRules.executionApprovalGrantsBusinessWrite();

  /// 澄清提问是否授予任何一侧？**恒 false**（同上）。
  static bool clarificationGrantsAnything() =>
      ApprovalRules.clarificationGrantsAnything();
}
