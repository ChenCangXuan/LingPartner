/// 观察运行时的主动关怀动作入口：展示回执、用户回应与暂停/继续。
///
/// 方法体都委托给注入时钟驱动的 [CareCoordinator]；放在独立文件里，
/// 让观察运行时本身只保留装配与采集职责。
library;

import '../observation_runtime.dart';
import 'care_coordinator.dart';
import 'care_models.dart';

extension CareRuntimeActions on ObservationRuntime {
  /// 暂时暂停对某个任务计划窗的偏离提醒（例如用户点击“歇10分钟”）。
  ///
  /// 单纯休息不设系统闹钟；暂停截止时刻落持久存储，重启后仍有效。
  void pauseWindow(String taskIdRef, Duration duration) {
    final DateTime now = careCoordinator.now();
    careCoordinator.pausePlan(
      taskIdRef,
      until: now.add(duration),
      now: now,
      reason: 'rest',
    );
  }

  /// 用户选择「回去继续」：撤掉该段计时与待发候选。
  void clearWindowCooldown(String taskIdRef) {
    careCoordinator.applyResponseForOccurrence(
      occurrenceId: taskIdRef,
      response: const CareResponse(kind: CareResponseKind.backToTask),
    );
  }

  /// 手机确认已展示某条关怀候选（按决定编号幂等；展示后才开始冷却与计数）。
  CareAckResult ackCarePresentation({
    required String decisionId,
    required String deviceId,
    required DateTime shownAt,
    required String presentationRef,
    DateTime? now,
  }) => careCoordinator.ackCarePresentation(
    decisionId: decisionId,
    deviceId: deviceId,
    shownAt: shownAt,
    presentationRef: presentationRef,
    now: now,
  );

  /// 展示前复查（过期、版本变化、暂停、免打扰或已恢复则作废，不展示）。
  bool checkCarePresentation(String decisionId, {DateTime? now}) =>
      careCoordinator.checkPresentation(decisionId, now: now);

  /// 决定编号所属的计划实例（回执记录设备来源用）。
  String? decisionOccurrenceIdOf(String decisionId) =>
      careCoordinator.decision(decisionId)?.occurrenceId;

  /// 候选已不在用户眼前（沉默、被其它面顶替或延后丢弃）时关闭，不计打扰次数。
  void closeCareWithoutPresentation(
    String decisionId, {
    String reason = 'not-shown',
  }) {
    careCoordinator.closeUnpresentedDecision(decisionId, reason: reason);
  }

  /// 应用用户对某条关怀候选的回应（版本不符时返回 superseded）。
  CareResponseOutcome applyCareResponse({
    required String decisionId,
    required CareResponse response,
    required int expectedPlanVersion,
  }) => careCoordinator.applyCareResponse(
    decisionId: decisionId,
    response: response,
    expectedPlanVersion: expectedPlanVersion,
  );

  /// 按计划实例发起回应（气泡按钮未携带决定编号时的入口）。
  CareResponseOutcome respondToCare({
    required String occurrenceId,
    required CareResponse response,
  }) => careCoordinator.applyResponseForOccurrence(
    occurrenceId: occurrenceId,
    response: response,
  );
}
