/// 为 `ObservationRuntime` 装配进程级展示绑定（保持运行时主文件只保留一行赋值）。
library;

import 'care_coordinator.dart';
import 'care_presentation_binding.dart';

CarePresentationBinding buildCarePresentationBinding({
  required CareCoordinator care,
  required DateTime Function() clock,
}) {
  return CarePresentationBinding(
    checkPresentation: (String decisionId) =>
        care.checkPresentation(decisionId, now: clock()),
    acknowledge:
        ({
          required String decisionId,
          required String presentationRef,
          DateTime? shownAt,
        }) {
          final DateTime now = clock();
          final String occ = care.decision(decisionId)?.occurrenceId ?? '';
          care.ackCarePresentation(
            decisionId: decisionId,
            deviceId: care.planState(occ)?.sourceDevice ?? 'android-main',
            shownAt: shownAt ?? now,
            presentationRef: presentationRef,
            now: now,
          );
        },
    closeUnpresented: (String decisionId, String reason) =>
        care.closeUnpresentedDecision(
          decisionId,
          reason: reason,
          now: clock(),
        ),
  );
}
