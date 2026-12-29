/// 按当时连接关系重建的例行任务端口（W5-1 第 3 笔 3a 从 lib/main.dart 下沉）。
///
/// 库是真源，端口只是一层壳：重建不会丢任何状态（计数与计划都在 routines 行里）。
library;

import '../../data/db/routine_store.dart';
import '../../data/partner_data_layer.dart';
import '../../present/routine_port_impl.dart';
import '../../router/tools/domain_ports.dart' show DomainRecord;
import '../../router/tools/routine_tools.dart' show RoutinePort;
import '../../worker/assignment_assembly.dart'
    show buildAssignmentPort, runtimeAppVersion;

import './app_runtime_container.dart';

class LiveRoutinePort implements RoutinePort {
  LiveRoutinePort({
    required this.layer,
    required this.personaKey,
    required this.wakes,
  });

  final PartnerDataLayer layer;
  final String personaKey;
  final RoutineWakeSink wakes;

  RoutineToolPortImpl _port() => RoutineToolPortImpl(
    store: RoutineStore(database: layer.partnerDatabase),
    personaKey: personaKey,
    // 未连宿主为 null：run_now 与到点派活如实失败（no_port:T8），
    // 不冒充已排队（契约 02 §2.9.3）。
    assignments: buildAssignmentPort(
      layer,
      personaKey: personaKey,
      clientProvider: () => AppRuntimeContainer.instance.remoteSessionPort?.client,
      activeHostIdProvider: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.activeHostId,
      appVersion: runtimeAppVersion,
      remoteStateChangesProvider: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.stateChanges,
    ),
    wakes: wakes,
    clock: DateTime.now,
  );

  @override
  Future<DomainRecord> create({
    required String title,
    required String prompt,
    required String rrule,
    required String target,
    required bool enabled,
  }) =>
      _port().create(
        title: title,
        prompt: prompt,
        rrule: rrule,
        target: target,
        enabled: enabled,
      );

  @override
  Future<DomainRecord> list({
    required bool activeOnly,
    required int limit,
    String? cursor,
  }) =>
      _port().list(activeOnly: activeOnly, limit: limit, cursor: cursor);

  @override
  Future<DomainRecord> cancel(String routineId, {String? reason}) =>
      _port().cancel(routineId, reason: reason);

  @override
  Future<DomainRecord> runNow(String routineId, {int? maxGoalRounds}) =>
      _port().runNow(routineId, maxGoalRounds: maxGoalRounds);

  @override
  DateTime now() => DateTime.now();
}
