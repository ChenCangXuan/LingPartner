import '../../../../core/work/work_types.dart' show WorkKey;
import '../../../../worker/work_runtime.dart' show WorkCoordination;
import 'control_cockpit_controller.dart';

/// Keeps the controller facade open for the discussion page's durable port.
extension ControlCockpitCoordination on ControlCockpitController {
  Future<WorkCoordination?> coordinationForWork(
    WorkKey key, {
    required int revision,
    required int recordVersion,
  }) async {
    final aggregator = effectiveAggregator;
    if (aggregator == null) return null;
    return aggregator.coordinationForWork(
      key,
      revision: revision,
      recordVersion: recordVersion,
    );
  }
}
