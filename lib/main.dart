import 'dart:async';

import 'package:dshpartner/bootstrap/edition_ports.dart';

import 'app/runtime/crash_observers.dart' as crash_observers;
import 'app/runtime/memory_interval_preferences.dart'
    show restoreMemoryInterval;
import 'app/runtime/startup_stages_a.dart';
import 'app/runtime/startup_stages_b.dart';
import 'app/runtime/startup_stages_c.dart';
import 'core/diagnostics/diagnostic_event.dart';
import 'core/diagnostics/diagnostic_outbox.dart';
import 'remote/partner_link/partner_diagnostics.dart';
import 'core/diagnostics/diagnostic_store.dart';
import 'core/logging/app_logger.dart';

/// 应用入口。
void main() => bootstrap();

void bootstrap({OwnerPorts? personalPorts}) {
  EditionPorts.install(personalPorts: personalPorts);
  crash_observers.installCrashObservers();
  runZonedGuarded(
    () async {
      await stageBindingsAndDebug();
      await DiagnosticJournal.start(windows: false);
      await stageLoggingAndPreferences();
      restoreMemoryInterval();
      await stageDataLayerAndRoutines();
      await stageObsStoreAndUiBridge();
      if (DiagnosticJournal.current case final store?) {
        DiagnosticOutbox.mobile = DiagnosticOutbox(
          store,
          session: PartnerDiagnostics.session,
          target: PartnerDiagnostics.target,
          deliver: PartnerDiagnostics.send,
        );
      }
      await stageRunAppAndMailConfirm();
      await stageRemoteSessionAndModelHooks();
      DiagnosticOutbox.mobile?.start();
      await stagePhoneWorker();
      await EditionPorts.owner?.startDebug();
      await stageOutreachPipeline();
      await stagePresenceCoordinator();
      await stageObservationRuntime();
      DiagnosticJournal.record(DiagnosticArea.app, DiagnosticState.ok);
    },
    (error, stack) {
      DiagnosticJournal.record(DiagnosticArea.app, DiagnosticState.crash);
      AppLogger.instance.e(
        '未捕获异常',
        tag: LogTag.ui,
        error: error,
        stackTrace: stack,
      );
    },
    zoneSpecification: EditionPorts.owner?.printZone(),
  );
}
