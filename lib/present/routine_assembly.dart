/// 例行任务端口的装配（契约 `06` §6.2.4、`02` §2.9；M6 W3-2）。
///
/// ## 这一层只做「把谁接到谁身上」
///
/// 端口语义在 `lib/present/routine_port_impl.dart::RoutineToolPortImpl`，
/// 仓储在 `lib/data/db/routine_store.dart`，物理唤醒在 `lib/present/wake_scheduler.dart`。
/// 本文件把三者按启动期依赖拼起来，并给系统闹钟一个 `RoutineWakeSink` 实现。
///
/// ## 唤醒一律走既有链，不新开通道
///
/// `WakeScheduler` + `MethodChannelReminderAlarmSink`（`dshpartner/task_alarm`）
/// → `TaskAlarmChannel` → `AlarmReceiver` → 锁屏卡。**不新建 MethodChannel**、
/// 不改 Kotlin。`alarmKey` 由 `WakeScheduler.keyFor` 给（负值区间，结构性避开
/// 任务提醒的 `200000..299999`）——排程失败时也照样给一个，保证「同一 id
/// 每次都算出同一个键」，取消才取消得掉。
///
/// `wakeId` 固定 `routine:<routineId>`：一条例行任务同时只该有一个未来唤醒，
/// 重排即覆盖（同 id 的 PendingIntent 会替换）。多条会让「取消」要取消 N 次，
/// 而漏掉的那次会在用户已取消之后把 App 叫起来。
library;

import '../business/reminder_coordinator.dart' show AlarmKind;
import '../core/config/router_settings.dart';
import '../core/logging/app_logger.dart';
import '../data/db/routine_store.dart';
import '../data/db/token_usage_store.dart';
import '../data/partner_data_layer.dart';
import '../router/metered_model_client.dart';
import '../router/model_client.dart';
import '../router/process_model_client.dart';
import '../router/tools/domain_ports.dart';
import '../router/tools/routine_tools.dart';
import '../services/reminder/reminder_alarm_channel.dart';
import 'routine_port_impl.dart';
import 'wake_scheduler.dart';

/// 走系统闹钟的 `RoutineWakeSink`。
class WakeSchedulerRoutineWakeSink implements RoutineWakeSink {
  WakeSchedulerRoutineWakeSink({
    WakeScheduler? scheduler,
    this.onWakeFailure,
    DateTime Function()? clock,
  }) : _scheduler = scheduler ??
            WakeScheduler(sink: MethodChannelReminderAlarmSink(), clock: clock);

  final WakeScheduler _scheduler;

  /// 底层稳定码的上报口（`past-time` / `sink:*` / `missing-plugin` …）。
  final void Function(String code)? onWakeFailure;

  @override
  Future<RoutineWakeOutcome> scheduleNext({
    required String routineId,
    required DateTime atUtc,
  }) async {
    final String wakeId = _wakeId(routineId);
    final WakeScheduleResult result = await _scheduler.schedule(
      at: atUtc,
      reason: 'routine:$routineId',
      // 例行任务到点**只发通知、不抢前台**：它常常排在清晨或深夜，
      // 顶亮屏幕是打扰而不是服务（Kotlin `AlarmReceiver` 按此值分支）。
      alarmKind: AlarmKind.routineWake,
      wakeId: wakeId,
    );
    if (result.scheduled) {
      return RoutineWakeOutcome(code: 'ok', alarmKey: result.alarmKey);
    }
    // `'ok'` 之外一律折成同一个对外码：底层码是通道细节，业务侧只该知道
    // 「没排上」。底层码本身交上报口（端口会记进日志）。
    onWakeFailure?.call(result.code);
    return RoutineWakeOutcome(
      code: 'wake-not-scheduled',
      alarmKey: result.alarmKey,
    );
  }

  @override
  Future<void> cancel(String routineId) => _scheduler.cancel(_wakeId(routineId));

  String _wakeId(String routineId) => 'routine:$routineId';
}

/// 为本地例行任务模型调用套上 [TokenUsageCaller.routine] 计量装饰器（D190）。
///
/// 每次模型请求完成后由 [MeteredModelClient] 自动记入 `partnerDatabase` 的
/// `token_usage_daily`（`caller = 'routine'`），计量写入失败只记日志不阻断执行。
RouterModelClient meterRoutineModelClient({
  required RouterModelClient inner,
  required TokenUsageStore store,
  String Function()? resolveModelId,
  DateTime Function()? clock,
}) => MeteredModelClient(
  inner: inner,
  store: store,
  caller: TokenUsageCaller.routine,
  resolveModelId: resolveModelId ?? processModelIdOrEmpty,
  clock: clock,
);

/// 获取进程级模型通道并绑定 [TokenUsageCaller.routine] 计量（D190）。
Future<RouterModelClient?> resolveMeteredRoutineModelClient(
  PartnerDataLayer layer, {
  Future<RouterModelClient?> Function()? ensureClient,
  RouterSettings? routerSettings,
  String Function()? resolveModelId,
  DateTime Function()? clock,
}) async {
  final RouterModelClient? inner = ensureClient != null
      ? await ensureClient()
      : (routerSettings != null
            ? await ProcessModelClient.ensure(routerSettings)
            : ProcessModelClient.cached);
  if (inner == null) return null;
  return meterRoutineModelClient(
    inner: inner,
    store: TokenUsageStore(layer.partnerDatabase),
    resolveModelId: resolveModelId,
    clock: clock,
  );
}

/// 本地例行任务单次模型执行回执。
final class LocalRoutineRunResult {
  const LocalRoutineRunResult({
    required this.ok,
    required this.text,
    required this.usage,
    this.errorCode,
  });

  final bool ok;
  final String text;
  final ModelUsage usage;
  final String? errorCode;
}

/// 本地例行任务模型执行器：统一走 [TokenUsageCaller.routine] 计量通道（D190）。
class LocalRoutineModelRunner {
  LocalRoutineModelRunner({
    required this.layer,
    this.modelClient,
    this.modelClientProvider,
    this.routerSettings,
    this.resolveModelId,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final PartnerDataLayer layer;
  final RouterModelClient? modelClient;
  final Future<RouterModelClient?> Function()? modelClientProvider;
  final RouterSettings? routerSettings;
  final String Function()? resolveModelId;
  final DateTime Function() _clock;

  /// 执行一条本地例行任务提示词，真实计量落入 `token_usage_daily(caller='routine')`。
  Future<LocalRoutineRunResult> run({
    required String title,
    required String prompt,
    String? systemPrompt,
    String? modelId,
  }) async {
    final RouterModelClient? base =
        modelClient ??
        (modelClientProvider != null
            ? await modelClientProvider!()
            : (routerSettings != null
                  ? await ProcessModelClient.ensure(routerSettings!)
                  : ProcessModelClient.cached));
    if (base == null) {
      return const LocalRoutineRunResult(
        ok: false,
        text: '',
        usage: ModelUsage.zero(),
        errorCode: 'no-model-channel',
      );
    }
    final RouterModelClient metered = meterRoutineModelClient(
      inner: base,
      store: TokenUsageStore(layer.partnerDatabase),
      resolveModelId: resolveModelId,
      clock: _clock,
    );
    final List<ModelMessage> messages = <ModelMessage>[
      ModelMessage.system(
        systemPrompt ??
            '你是本地例行任务执行助手。请直接完成用户的定期检查或整理请求，简洁返回结论。',
      ),
      ModelMessage.user('例行任务：$title\n\n$prompt'),
    ];
    try {
      final ModelResponse response = await metered.complete(
        ModelRequest(messages: messages, modelId: modelId),
      );
      return LocalRoutineRunResult(
        ok: true,
        text: response.content,
        usage: response.usage,
      );
    } catch (error) {
      AppLogger.instance.w(
        '本地例行任务执行失败 title=$title type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return LocalRoutineRunResult(
        ok: false,
        text: '',
        usage: const ModelUsage.zero(),
        errorCode: 'routine-model-error',
      );
    }
  }
}

/// 当未接入远程/T8 派活端口但提供了本地例行模型通道时，由本端口承接 `kind='local'`
/// 的例行任务执行，并将模型调用用量真实计入 `TokenUsageCaller.routine`（D190）。
class _MeteredLocalRoutineAssignmentPort implements AssignmentPort {
  _MeteredLocalRoutineAssignmentPort({
    required this.runner,
    required this.clock,
  });

  final LocalRoutineModelRunner runner;
  final DateTime Function() clock;

  @override
  Future<DomainRecord> createAssignment({
    required String title,
    required String description,
    String? instructions,
    String? kind,
    String? model,
    String? effort,
    String? continuityKey,
    String? workspace,
    String? host,
    String? linkedTaskId,
    DateTime? now,
    int? maxRounds,
    // 本机常驻流程不处理资料挂载：这条通道只跑例行生成，不碰笔记引用。
    String? noteId,
  }) async {
    final DateTime at = now ?? clock();
    final LocalRoutineRunResult result = await runner.run(
      title: title,
      prompt: description,
      systemPrompt: instructions,
      modelId: model,
    );
    if (!result.ok) {
      return <String, Object?>{
        'outcome': 'rejected',
        'code': result.errorCode ?? 'routine-model-error',
      };
    }
    return <String, Object?>{
      'outcome': 'created',
      'sessionId': 'routine-local-${at.millisecondsSinceEpoch}',
      'runMode': 'local_routine',
      'summary': result.text,
    };
  }

  @override
  Future<DomainRecord> sendAssignmentRequest({
    required String assignmentId,
    required String text,
    required String intent,
    String? requestId,
  }) => throw const DomainFailure('no_port:T8');

  @override
  Future<DomainRecord> promoteQueuedMessage({
    required String assignmentId,
    String? requestId,
    String? itemId,
  }) => throw const DomainFailure('no_port:T8');

  @override
  Future<DomainRecord> stopAssignment(String assignmentId) =>
      throw const DomainFailure('no_port:T8');

  @override
  Future<DomainRecord> stopAllAssignments({
    String? reason,
    bool includeLocal = true,
    bool includeRemote = true,
  }) => throw const DomainFailure('no_port:T8');

  @override
  Future<DomainRecord> reviewAssignment({
    required String assignmentId,
    required String decision,
    String? feedback,
  }) => throw const DomainFailure('no_port:T8');

  @override
  Future<List<DomainRecord>> listAssignments({
    String? activity,
    bool includeArchived = false,
    DateTime? now,
  }) async => const <DomainRecord>[];

  @override
  Future<DomainRecord?> inspectAssignment(String assignmentId) async => null;

  @override
  Future<DomainRecord> archiveAssignment(String assignmentId) =>
      throw const DomainFailure('no_port:T8');
}

/// 用数据层装配一个 `RoutinePort`。
///
/// `clock` 缺省取 `DateTime.now`：端口内部只在比较与落库前调 `toUtc()`，
/// 因此不必在这里预先折成 UTC（提前折会让「本地日」相关的日志对不上）。
///
/// 当 [assignments] 缺省且注入了 [localModelClient] 或 [localModelClientProvider]
/// 时，自动装配走 [TokenUsageCaller.routine] 计量的本地例行任务执行通道（D190）。
RoutinePort buildRoutinePort(
  PartnerDataLayer layer, {
  required String personaKey,
  AssignmentPort? assignments,
  RoutineWakeSink? wakes,
  DateTime Function()? clock,
  RouterModelClient? localModelClient,
  Future<RouterModelClient?> Function()? localModelClientProvider,
  String Function()? resolveModelId,
}) {
  final DateTime Function() effectiveClock = clock ?? DateTime.now;
  final RoutineStore store = RoutineStore(database: layer.partnerDatabase);
  final AssignmentPort? effectiveAssignments =
      assignments ??
      ((localModelClient != null || localModelClientProvider != null)
          ? _MeteredLocalRoutineAssignmentPort(
              runner: LocalRoutineModelRunner(
                layer: layer,
                modelClient: localModelClient,
                modelClientProvider: localModelClientProvider,
                resolveModelId: resolveModelId,
                clock: effectiveClock,
              ),
              clock: effectiveClock,
            )
          : null);
  return RoutineToolPortImpl(
    store: store,
    personaKey: personaKey,
    assignments: effectiveAssignments,
    wakes: wakes,
    clock: effectiveClock,
  );
}
