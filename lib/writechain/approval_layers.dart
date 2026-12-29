/// 审批三层分离（契约 `06` §6.5；W4）。
///
/// **三层永不合并**（`AGENTS.md` §7 硬约束）：
/// 1. **业务确认**（壳提案卡）：用户确认「要不要写这些业务数据」；
/// 2. **执行审批**（DSH `ApprovalRequest`）：用户批准「这次工具调用能不能跑」；
/// 3. **澄清提问**（`UserQuestionRequest`）：伙伴问「你说的是哪个意思」。
///
/// 三者回答三个不同问题，合并就会产生「确认写数据时被顺带授权跑 shell」这类
/// 提权。本文件把「不能合并」变成类型级事实：三个类型互不兼容，转换必须显式
/// 且带理由。
library;

/// 审批层的类型标识（闭集三值）。
enum ApprovalLayer {
  /// 业务确认：壳侧提案卡。用户确认的是**业务数据的变更**。
  businessConfirmation('business-confirmation'),

  /// 执行审批：DSH `ApprovalRequest`。用户批准的是**一次工具调用**。
  executionApproval('execution-approval'),

  /// 澄清提问：`UserQuestionRequest`。用户回答的是**语义歧义**。
  clarification('clarification');

  const ApprovalLayer(this.wire);

  final String wire;
}

/// 一个待用户处置的请求（三层共用外壳，但 [layer] 决定它的语义）。
class UserDecisionRequest {
  const UserDecisionRequest({
    required this.id,
    required this.layer,
    required this.summary,
    this.planId,
    this.stepIndex,
    this.callId,
    this.toolName,
    this.question,
    this.options = const <String>[],
  });

  final String id;
  final ApprovalLayer layer;

  /// 给用户看的一句话（**不得含模型自述的执行结果**）。
  final String summary;

  // ---- 业务确认层字段 ----
  final String? planId;
  final int? stepIndex;

  // ---- 执行审批层字段 ----
  /// DSH 的 `callId`。**未产生时不得自动应答**（`AGENTS.md` §7）。
  final String? callId;
  final String? toolName;

  // ---- 澄清提问层字段 ----
  final String? question;
  final List<String> options;

  /// 该层是否已具备自动应答的前提（§6.5.2）。
  bool get hasMatchKey => layer != ApprovalLayer.executionApproval || callId != null;
}

/// 自动应答的匹配键（§6.5.2）。
///
/// **必须是 `(planId, stepIndex, callId)` 三元组**，且 **`callId` 未产生时
/// 不得自动应答**——`callId` 是 DSH 侧的调用身份，它没产生就说明这次调用还
/// 没真正开始，此时「自动批准」批的是一个还不存在的东西。
class ApprovalMatchKey {
  const ApprovalMatchKey({
    required this.planId,
    required this.stepIndex,
    required this.callId,
  });

  final String planId;
  final int stepIndex;
  final String callId;

  /// 构造。`callId` 为空时返回 null——**这是「不得自动应答」的类型级表达**。
  static ApprovalMatchKey? tryCreate({
    required String? planId,
    required int? stepIndex,
    required String? callId,
  }) {
    if (planId == null || planId.isEmpty) return null;
    if (stepIndex == null) return null;
    if (callId == null || callId.isEmpty) return null;
    return ApprovalMatchKey(
      planId: planId,
      stepIndex: stepIndex,
      callId: callId,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ApprovalMatchKey &&
      other.planId == planId &&
      other.stepIndex == stepIndex &&
      other.callId == callId;

  @override
  int get hashCode => Object.hash(planId, stepIndex, callId);

  @override
  String toString() => '$planId#$stepIndex@$callId';
}

/// 各层的处置能力（§6.5.1 的分界）。
abstract final class ApprovalRules {
  /// 业务确认能否代替执行审批？
  ///
  /// **恒 false**：一次业务确认不授予设备/执行权限（§6.10.3 边界 2）。
  static bool businessConfirmationGrantsExecution() => false;

  /// 执行审批能否代替业务确认？
  ///
  /// **恒 false**：批准跑一次工具，不等于确认它写出来的业务数据。
  static bool executionApprovalGrantsBusinessWrite() => false;

  /// 澄清提问能否顺带确认任何东西？
  ///
  /// **恒 false**：回答问题只消除歧义，不构成授权。
  static bool clarificationGrantsAnything() => false;

  /// 一层能否「上浮」成另一层？
  ///
  /// 只有一种方向允许：**范围外的执行审批上浮给用户**（W4 原文
  /// 「范围外审批上浮」）——那是同一层的可见性提升，不是跨层合并。
  static bool mayEscalateWithinLayer({
    required ApprovalLayer from,
    required ApprovalLayer to,
  }) => from == to;

  /// 轻量层（悬浮气泡）收到引擎阻塞请求时该怎么呈现。
  ///
  /// 契约 `07` §7.4.2：显示「待处理提示 + 展开动作」，**不渲染审批内容**。
  /// 理由：审批内容的完整形态需要严肃阅读（工具名、参数、风险），
  /// 在气泡里展开等于逼用户在没看清的情况下点同意。
  static LightweightPresentation presentationFor({
    required ApprovalLayer layer,
  }) => layer == ApprovalLayer.executionApproval
      ? const LightweightPresentation(
          showContent: false,
          showBadge: true,
          actionLabel: '展开处理',
        )
      : const LightweightPresentation(
          showContent: true,
          showBadge: false,
          actionLabel: '查看',
        );
}

/// 轻量层的呈现规则。
class LightweightPresentation {
  const LightweightPresentation({
    required this.showContent,
    required this.showBadge,
    required this.actionLabel,
  });

  /// 是否直接渲染内容（执行审批恒 false）。
  final bool showContent;

  /// 是否显示「待处理」角标。
  final bool showBadge;

  final String actionLabel;
}

/// 撤销、超时与残留（§6.5.3）。
enum ApprovalOutcome {
  /// 用户确认/批准。
  approved('approved'),

  /// 用户拒绝。
  rejected('rejected'),

  /// 超时（未在期限内处置）。
  expired('expired'),

  /// 被撤销（用户撤回，或提案被 supersede）。
  revoked('revoked');

  const ApprovalOutcome(this.wire);

  final String wire;
}

/// 一层的处置记录。
class ApprovalDecisionRecord {
  const ApprovalDecisionRecord({
    required this.requestId,
    required this.layer,
    required this.outcome,
    required this.at,
    this.matchKey,
    this.reason,
  });

  final String requestId;
  final ApprovalLayer layer;
  final ApprovalOutcome outcome;
  final DateTime at;

  /// 执行审批层必须带匹配键（否则无从判断批的是哪一次调用）。
  final ApprovalMatchKey? matchKey;

  final String? reason;

  /// 处置是否完整（执行审批缺 matchKey 时为 false）。
  bool get isComplete =>
      layer != ApprovalLayer.executionApproval || matchKey != null;
}

/// 残留处理（§6.5.3：重启后的未决请求）。
abstract final class ApprovalResidue {
  /// 重启时怎么处置未决请求。
  ///
  /// **业务确认可以重放**（用户会再看到同一张卡）；**执行审批必须作废**
  /// ——DSH 侧的 `callId` 属于旧会话，重启后那个调用已经不存在，
  /// 「批准」它会批到一个幽灵上。
  static ApprovalOutcome outcomeOnRestart(ApprovalLayer layer) =>
      layer == ApprovalLayer.executionApproval
      ? ApprovalOutcome.revoked
      : ApprovalOutcome.expired;

  /// 残留请求在新会话里还能不能自动应答。
  static bool mayAutoAnswerAfterRestart(ApprovalLayer layer) =>
      layer != ApprovalLayer.executionApproval;
}
