/// 手机 Worker 的装配点（契约 `01` §1.1.4、`02` §2.3、`06` §6.3）。
///
/// ## 为什么需要一个装配点
///
/// 44 个工具 + 报告工具 + 载体通道 + 规则库 + 账号库 + 配置存储，一共六类依赖。
/// 散在 `main.dart` 里逐个 new 会有两个后果：
///
/// 1. **测试拿不到同一形状**：`LocalWorkerExecutor` 的单测要自己拼一遍依赖，
///    拼错了表现为「某个工具回 carrier_missing」，看起来像载体坏了。
/// 2. **上行链路会被忘**：Kotlin 的通知监听要回调 `filterNotification`，
///    那条上行靠 `PhoneChannelLink.register(hub:)`。忘了它，表现是
///    「通知规则写了但不生效」——不报错，只是规则从来没人问。
///
/// 所以本文件是**唯一装配点**：`main.dart` 只调一次 [PhoneWorkerRuntime.ensure]，
/// 测试直接 new 一个假的载体传进来。
///
/// ## 为什么不自己 new 载体
///
/// [PhoneWorkerRuntime.ensure] 默认装 [ChannelPhoneCarrier]（真实通道）。
/// 测试与桌面环境没有原生侧，会拿到 `carrier_missing:*`——那是**诚实失败**，
/// 不是崩溃，所以默认值可以这么给；但要验工具逻辑时应当显式传假载体。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/logging/app_logger.dart';
import '../../core/config/keystore_secret_store.dart';
import '../../core/config/router_settings.dart';
import '../../data/db/token_usage_store.dart';
import '../../observe/automation/automation_rule_engine.dart';
import '../../services/file_library/material_intake.dart';
import '../../observe/automation/automation_rule_store.dart';
import '../../router/metered_model_client.dart';
import '../../router/model_client.dart';
import '../../router/process_model_client.dart';
import '../local/agent_types.dart';
import '../worker_step.dart';
import 'phone_worker_progress.dart';
import '../local/local_tool.dart';
import '../local/local_worker_executor.dart';
import 'app_config_tools.dart';
import 'intercept_rules.dart';
import 'mail_accounts.dart';
import 'mail_service.dart' show MailService;
import 'notification_hub.dart';
import 'phone_carrier.dart';
import 'phone_carrier_channel.dart';
import 'phone_control_channel.dart';
import 'phone_execution_guard.dart';
import 'phone_tool_registry.dart';
import 'screen_session.dart';

export '../worker_step.dart';

/// 手机 Worker 的运行时（进程级一份）。
///
/// ## 为什么是「一份」而不是每次派活新建
///
/// 三处状态必须跨派活活着：
///
/// - [hub]：通知事实的环形缓冲。每次派活新建等于「这次任务看不到上一次的通知」。
/// - [rules]：拦截规则（落盘，但进程内有缓存）。重建会让刚建的规则在本轮不可见。
/// - [screenTracker]：最近一次读屏的凭据。重建会让 `screen_tap` 恒报 `screen_stale`。
///
/// 其余（账号、配置、模型通道）都是无状态读取，重建无害但不必要。
class PhoneWorkerRuntime {
  PhoneWorkerRuntime._({
    required this.hub,
    required this.rules,
    required this.automationRules,
    required this.automationEngine,
    required this.registry,
    required this.executor,
    required this.accounts,
    required this.config,
    required this.tracker,
    required this.settings,
    required this.carrier,
    required this.controlChannel,
    required this.executionGuard,
  });

  /// 通知事实中转站（Dart 侧唯一真源）。
  final PhoneNotificationHub hub;

  /// 拦截规则存储。
  final InterceptRuleStore rules;

  /// 事件自动化触发器规则存储（`filesDir/user/automation_rules.json`）。
  final AutomationRuleStore automationRules;

  /// 事件自动化规则评估与双轨引擎。
  final AutomationRuleEngine automationEngine;

  /// 44 个语义工具（13 族）。
  final PhoneToolRegistry registry;

  /// 执行器（44 工具 + 报告工具）。
  final LocalWorkerExecutor executor;

  /// 邮箱账号存储。
  final MailAccountStore accounts;

  /// 软件配置存储（八键白名单）。
  final AppConfigStore config;

  /// 读屏凭据。
  final ScreenSessionTracker tracker;

  /// 模型配置真源（`00` §0.5 I5：只有一处存储）。
  final RouterSettings settings;

  /// 本次装配真正用上的载体（显式注入的那个，或现建的真实通道）。
  final PhoneCarrier carrier;

  /// 高级操控与后台虚拟屏通道。
  final PhoneControlChannel controlChannel;

  /// 三档执行信任与金融黑名单守卫。
  final PhoneExecutionGuard executionGuard;

  static PhoneWorkerRuntime? _current;

  /// 步骤落库出口（D53）。**非 final**：启动期可能先被别人 `ensure` 出来，
  /// 那时数据层还没就绪，后补挂靠 `ensure(stepSink: ...)` 的幂等分支写入。
  WorkerStepSink? _stepSink;

  /// 仅供测试读当前挂上的 sink。
  @visibleForTesting
  WorkerStepSink? get stepSink => _stepSink;

  /// 自动进度落点（裁定「进度可见零打断」）。**非 final**，理由同 [_stepSink]：
  /// 启动期可能先被别人 `ensure` 出来，那时数据层还没就绪，后补挂要能接住。
  WorkerProgressWriter? _progressWriter;

  /// 仅供测试读当前挂上的进度落点。
  @visibleForTesting
  WorkerProgressWriter? get progressWriter => _progressWriter;

  /// 当前实例（未装配时为 null）。
  static PhoneWorkerRuntime? get current => _current;

  /// 装配（幂等）。
  ///
  /// [carrier] 为空时装真实通道；[prefs] 为空时现取 `SharedPreferences`。
  /// [modelClient] 只给测试用：生产路径走 [RouterSettings] + 进程级缓存，
  /// 因为「用哪个模型」是用户在设置页配的，不该由装配点另立真源。
  static Future<PhoneWorkerRuntime> ensure({
    SharedPreferences? prefs,
    PhoneCarrier? carrier,
    RouterSettings? settings,
    MailService? mailService,
    MailRecipientGate? mailGate,
    MailConfirmHandler? confirmHandler,
    MaterialIntake? materialIntake,
    NoteMaterialLinker? materialLinker,
    BoundMaterialAttachments? materialAttachments,
    WorkerStepSink? stepSink,
    WorkerProgressWriter? progressWriter,
    AutomationRuleStore? automationRules,
    AutomationRuleEngine? automationEngine,
    PhoneControlChannel? controlChannel,
    PhoneExecutionGuard? executionGuard,
  }) async {
    final PhoneWorkerRuntime? existing = _current;
    if (existing != null) {
      // 启动期先被别人 ensure 出来时，数据层可能还没就绪、sink 是 null；
      // 后补挂这一次必须接住，否则步骤落库会静默失效且没有任何报错。
      if (stepSink != null && existing._stepSink == null) {
        existing._stepSink = stepSink;
      }
      if (progressWriter != null && existing._progressWriter == null) {
        existing._progressWriter = progressWriter;
      }
      return existing;
    }

    final SharedPreferences store =
        prefs ?? await SharedPreferences.getInstance();
    await ExecutionTrustModeStore.load(prefs: store);
    final RouterSettings routerSettings =
        settings ?? RouterSettings(secrets: KeystoreSecretStore());

    // 规则与通知事实：规则的存储先建，hub 只读它。
    final PrefsInterceptRuleStore rules = PrefsInterceptRuleStore(store);
    final PhoneNotificationHub hub = PhoneNotificationHub(rules: rules);
    final PhoneControlChannel effectiveControl =
        controlChannel ?? const PhoneControlChannel();
    final PhoneExecutionGuard effectiveGuard =
        executionGuard ?? PhoneExecutionGuard();

    // 上行链路：Kotlin 的通知监听靠它回调 `filterNotification`。
    // **必须在载体之前**：先能应答，再谈读取。
    PhoneChannelLink.register(hub: hub);

    final PhoneCarrier effectiveCarrier =
        carrier ?? ChannelPhoneCarrier(hub: hub);
    final AutomationRuleStore effectiveAutoStore =
        automationRules ?? InMemoryAutomationRuleStore();
    final AutomationRuleEngine effectiveAutoEngine =
        automationEngine ??
        AutomationRuleEngine(
          store: effectiveAutoStore,
          onRunShell: (String command, int timeoutMs) async {
            final PhoneGuardDecision decision = await effectiveGuard
                .checkAndroidShell(command: command, timeoutMs: timeoutMs);
            if (!decision.allowed) return false;
            final CarrierResult res = await effectiveCarrier.androidShell(
              command: command,
              timeoutMs: timeoutMs,
            );
            return res is CarrierOk;
          },
          onOpenApp:
              (
                String packageName, {
                String? activity,
                bool background = false,
              }) async {
                final PhoneGuardDecision decision = await effectiveGuard
                    .checkAppOpen(
                      packageName: packageName,
                      background: background,
                    );
                if (!decision.allowed) return false;
                final CarrierResult res = await effectiveCarrier.appOpen(
                  packageName: packageName,
                  activity: activity,
                  background: background,
                );
                return res is CarrierOk;
              },
        );
    final MailAccountStore accounts = PrefsMailAccountStore(
      secrets: KeystoreSecretStore(),
    );
    final AppConfigStore config = PrefsAppConfigStore(settings: routerSettings);
    final ScreenSessionTracker tracker = ScreenSessionTracker();

    final PhoneToolRegistry registry = buildPhoneToolRegistry(
      carrier: effectiveCarrier,
      rules: rules,
      hub: hub,
      accounts: accounts,
      automationRules: effectiveAutoStore,
      automationEngine: effectiveAutoEngine,
      controlChannel: effectiveControl,
      executionGuard: effectiveGuard,
      mailService: mailService,
      mailGate:
          mailGate ?? PersistentMailRecipientGate(handler: confirmHandler),
      config: config,
      screenTracker: tracker,
      materialIntake: materialIntake,
      materialLinker: materialLinker,
      materialAttachments: materialAttachments,
    );

    final PhoneWorkerRuntime runtime = PhoneWorkerRuntime._(
      hub: hub,
      rules: rules,
      automationRules: effectiveAutoStore,
      automationEngine: effectiveAutoEngine,
      registry: registry,
      executor: LocalWorkerExecutor(
        tools: registry.tools,
        settings: routerSettings,
      ),
      accounts: accounts,
      config: config,
      tracker: tracker,
      settings: routerSettings,
      carrier: effectiveCarrier,
      controlChannel: effectiveControl,
      executionGuard: effectiveGuard,
    );
    runtime._stepSink = stepSink;
    runtime._progressWriter = progressWriter;
    PhoneChannelLink.setEmergencyStopHandler(() {
      unawaited(runtime.cancelAll());
    });
    _current = runtime;
    return runtime;
  }

  /// 壳内执行日志（契约 `08` §8.5.3：手机 Worker 的步骤来源**只认壳内执行日志**）。
  ///
  /// 进程内保存，不落库：报告禁止当步骤来源，而「过程」在契约里只有这一个出处；
  /// 进程重启后日志消失——那时详情页如实显示「没有留下执行步骤」，不补编。
  final Map<String, List<WorkerStep>> _steps = <String, List<WorkerStep>>{};

  /// 取一条工作线的执行步骤（没有就是空表，不伪造）。
  List<WorkerStep> stepsOf(String assignmentId) =>
      List<WorkerStep>.unmodifiable(
        _steps[assignmentId] ?? const <WorkerStep>[],
      );

  /// 活动中的本地执行中止表（assignmentId 到 AbortSignal）。
  ///
  /// 端口层 stopAssignment 的 local 分支靠它真中止正在跑的循环：只改数据库
  /// 状态的话，模型调用毫不知情，会继续烧 token 直到自己收尾。
  final Map<String, AbortSignal> _aborts = <String, AbortSignal>{};

  /// 活动中的本地执行中止表（只读视图，端口层据此取信号）。
  Map<String, AbortSignal> get abortSignals => _aborts;

  /// 本进程内**此刻**是否有这条工作线的执行器在跑（裁定「判活看进程内登记」）。
  ///
  /// 复用 [_aborts] 的登记：`run` 进来时登记、`finally` 里摘除，所以
  /// - 进程被杀之后必然为空 → 「本进程没在跑它」；
  /// - 后台冻结后恢复时登记还在 → 「它其实还在」。
  ///
  /// **不新建表**：存活是进程属性，落库只会多一份会过期的副本。判活方
  /// （`send_assignment_request` 的本机分支、启动期对账）拿不到 true 时
  /// 就该按「没在跑」处理，而不是按「也许在跑」。
  bool hasExecutor(String assignmentId) => _aborts.containsKey(assignmentId);

  /// 没投出去的消息（裁定「本机投递必须如实」：落待办、重开时拼进首轮）。
  ///
  /// 存法与取舍见 [PendingInstructionQueue]：只保「同一次进程内重开时带进
  /// 首轮」，进程重启后自然清空，不假装它还在。
  final PendingInstructionQueue _pendingInstructions =
      PendingInstructionQueue();

  /// 记一条没投出去的消息，等同一条工作线重开时拼进首轮。
  void queuePendingInstruction(String assignmentId, String text) =>
      _pendingInstructions.add(assignmentId, text);

  /// 取走该工作线积压的未投出消息（取走即清，避免重开两次就重复两遍）。
  List<String> takePendingInstructions(String assignmentId) =>
      _pendingInstructions.take(assignmentId);

  /// 急停信号直连入口：立即中止全部在途本地 Worker 任务并释放后台虚拟屏幕。
  Future<int> cancelAll({PhoneControlChannel? control}) async {
    final List<MapEntry<String, AbortSignal>> active = _aborts.entries.toList(
      growable: false,
    );
    int cancelled = 0;
    for (final MapEntry<String, AbortSignal> entry in active) {
      if (!entry.value.aborted) {
        entry.value.abort();
        cancelled += 1;
      }
    }
    _aborts.clear();
    tracker.clear();
    final PhoneControlChannel targetControl = control ?? controlChannel;
    try {
      await targetControl.destroyVirtualDisplay();
    } catch (_) {
      // 急停时释放虚拟屏失败不阻断中止信号生效。
    }
    AppLogger.instance.w(
      'phone_worker_emergency_cancel_all cancelled=$cancelled',
      tag: LogTag.worker,
    );
    return cancelled;
  }

  /// 跑一条本地工作线（`01` §1.1.4 的对外签名）。
  ///
  /// [onEvent] 只给取证用：事件发生的当下回调一次，调用方自己打时间戳。
  /// 生产调用方不传——事件是过程量，报告才是交付物（`02` §2.5）。
  ///
  /// [modelId] 显式指定模型（契约 `02` §2.4.4 三级策略第一级）：非空时按请求
  /// 覆盖模型 id，配置真源仍是 [settings]，不另立存储。
  Future<Report> run(
    AssignmentRequest request, {
    void Function(AgentEvent event)? onEvent,
    String? modelId,
    String? effort,
  }) async {
    final List<WorkerStep> steps = <WorkerStep>[];
    _steps[request.assignmentId] = steps;
    final Map<String, int> openCalls = <String, int>{};
    final List<Future<void>> pendingWrites = <Future<void>>[];
    int droppedSteps = 0;
    // 自动进度（裁定「进度可见零打断」）：只数工具名与次数，每满 10 步落一句
    // 到 `plain_summary`，让详情页在长任务里也能看到「它在动」，而不必等报告。
    final WorkerProgressAggregator progress = WorkerProgressAggregator(
      writer: _progressWriter,
    );

    // 先登记中止信号再开工：端口层的 stop 可能在任何时刻到达，晚一步登记
    // 就会出现「信号发给了空表」——停止按钮看起来按了，循环照跑。
    final AbortSignal abortSignal = AbortSignal();
    _aborts[request.assignmentId] = abortSignal;
    try {
      LocalWorkerExecutor effective = executor;
      final String? pinnedModel = (modelId ?? '').trim().isEmpty
          ? null
          : modelId!.trim();
      final String? pinnedEffort = (effort ?? '').trim().isEmpty
          ? null
          : effort!.trim();
      // **默认执行器也要计量**：改造前只有「显式指定模型」那条分支才套用量
      // 装饰器，默认路径（用户没点名模型）的每一次调用都不进账，于是用量表
      // 只反映极少数派活。这里把两条路径合流：先取基础 client，再按需套
      // 覆盖，最后统一套计量。
      final RouterModelClient? meteredClient = _meteredWorkerClient(
        executor.modelClient ?? await ProcessModelClient.ensure(settings),
        pinnedModel: pinnedModel,
        pinnedEffort: pinnedEffort,
      );
      if (meteredClient != null) {
        effective = LocalWorkerExecutor(
          tools: registry.tools,
          modelClient: meteredClient,
          settings: settings,
        );
      }

      final LocalWorkerRun run = await effective.runDetailed(
        request,
        signal: abortSignal,
        onEvent: (AgentEvent event) {
          recordWorkerStep(
            steps: steps,
            openCalls: openCalls,
            event: event,
            assignmentId: request.assignmentId,
            sink: _stepSink,
            pendingWrites: pendingWrites,
            onDropped: () => droppedSteps++,
          );
          if (event is ToolExecutionStartEvent) {
            final Future<void>? write = progress.onToolStart(
              request.assignmentId,
              event.toolName,
            );
            if (write != null) pendingWrites.add(write);
          }
          onEvent?.call(event);
        },
      );
      // 每个写库 Future 自己吞异常，绝不外抛；步骤只是过程量，落库失败
      // 不该让一次派活失败。
      await Future.wait(pendingWrites);
      if (droppedSteps > 0) {
        AppLogger.instance.w(
          'worker_steps_truncated assignment=${request.assignmentId} dropped=$droppedSteps',
          tag: LogTag.worker,
        );
      }
      return run.report;
    } finally {
      // 只摘登记，**不置位**：正常跑完置位会让后续读取误以为这次是被中止的。
      // 中止只能由端口层的 stop 触发。
      _aborts.remove(request.assignmentId);
    }
  }

  /// 卸载（测试与「停止伙伴」用）。
  static void reset() {
    _current?.automationEngine.stopListening();
    PhoneChannelLink.unregisterForTest();
    PhoneControlChannel.unbindNativeCallbacks();
    _current = null;
  }

  /// 给本次派活挑一个「带计量」的模型通道；挑不出来返回 null（照旧走注入路径）。
  ///
  /// This only exposes the selected, metered model. The reminder draft
  /// request has no tools and receives no notification history.
  Future<RouterModelClient?> reminderDraftClient() async => _meteredWorkerClient(
    executor.modelClient ?? await ProcessModelClient.ensure(settings),
    pinnedModel:null, pinnedEffort:null,
  );

  /// 三层顺序固定，**外层必须是计量**：[_PinnedModelClient] 只覆盖请求字段、
  /// 不改响应，所以它包在内层时 [MeteredModelClient] 看到的 modelId 已经是
  /// 用户点名的那个，账落在真正发出去的模型上。
  ///
  /// 没有数据层（启动早期或测试环境）时只套覆盖、不套计量：宁可少记一行账，
  /// 也不为了让账能落而把派活卡住。
  RouterModelClient? _meteredWorkerClient(
    RouterModelClient? base, {
    required String? pinnedModel,
    required String? pinnedEffort,
  }) {
    if (base == null) return null;
    RouterModelClient client = base;
    if (pinnedModel != null || pinnedEffort != null) {
      client = _PinnedModelClient(
        client,
        modelId: pinnedModel,
        reasoningEffort: pinnedEffort,
      );
    }
    final db = AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
    if (db == null) return client;
    return MeteredModelClient(
      inner: client,
      store: TokenUsageStore(db),
      caller: TokenUsageCaller.phoneWorker,
      // 兜底口径：进程级通道是 HTTP 客户端时取它当前的模型 id（配置热更新
      // 后仍如实），否则回落到本次点名的模型；两者都空时留空串，不编造。
      resolveModelId: () {
        final String current = processModelIdOrEmpty();
        return current.isEmpty ? (pinnedModel ?? '') : current;
      },
    );
  }
}

/// 把一个执行事件压成一行步骤，并可选落库（D53）。
///
/// 三条硬语义：
/// 1. `ToolExecutionStartEvent` 到 200 上限时只丢不写，且**绝不写
///    `openCalls`**——否则后续 `ToolExecutionEndEvent` 会用同一 seq 覆掉
///    一条真实行；
/// 2. `ToolExecutionEndEvent` 按 seq 覆盖同一行，行数不增；
/// 3. `AgentEndEvent` 同样受 200 上限约束。
///
/// 写库 Future 自己吞异常（只记 assignmentId/seq/异常类型），绝不外抛。
@visibleForTesting
void recordWorkerStep({
  required List<WorkerStep> steps,
  required Map<String, int> openCalls,
  required AgentEvent event,
  required String assignmentId,
  required WorkerStepSink? sink,
  required List<Future<void>> pendingWrites,
  void Function()? onDropped,
}) {
  // 局部闭包：把「写哪一 seq 的哪一行」收在一处，三条分支各调一次。
  // 取局部变量再判空，闭包里才能把可空类型提升为非空。
  void enqueue(int seq, WorkerStep step) {
    final WorkerStepSink? target = sink;
    if (target == null) return;
    final Future<void> write = target
        .appendStep(
          assignmentId: assignmentId,
          seq: seq,
          group: step.group,
          title: step.title,
          at: step.at,
          detail: step.detail,
          ok: step.ok,
        )
        .then(
          (_) {},
          onError: (Object error) {
            AppLogger.instance.w(
              'worker_step_store_failed assignment=$assignmentId seq=$seq type=${error.runtimeType}',
              tag: LogTag.worker,
            );
          },
        );
    pendingWrites.add(write);
  }

  switch (event) {
    case ToolExecutionStartEvent(
      :final String toolCallId,
      :final String toolName,
      :final Map<String, Object?> arguments,
    ):
      if (steps.length >= kMaxWorkerSteps) {
        onDropped?.call();
        return;
      }
      final int seq = steps.length;
      final WorkerStep step = WorkerStep(
        group: kLocalStepGroup,
        title: describeToolStep(toolName, arguments),
        at: DateTime.now(),
      );
      steps.add(step);
      openCalls[toolCallId] = seq;
      enqueue(seq, step);
    case ToolExecutionEndEvent(
      :final String toolCallId,
      :final bool isError,
      :final String? error,
    ):
      final int? index = openCalls.remove(toolCallId);
      if (index == null || index >= steps.length) return;
      steps[index] = steps[index].copyWith(
        ok: !isError,
        detail: isError ? (error ?? '调用失败') : '调用完成',
      );
      enqueue(index, steps[index]);
    case AgentEndEvent(:final AgentStopReason stopReason):
      if (steps.length >= kMaxWorkerSteps) {
        onDropped?.call();
        return;
      }
      final int seq = steps.length;
      final WorkerStep step = WorkerStep(
        group: kLocalStepGroup,
        title: '收尾：${stopReason.name}',
        at: DateTime.now(),
      );
      steps.add(step);
      enqueue(seq, step);
    case _:
      return;
  }
}

/// 按请求覆盖模型 id / 思考强度的装饰器（契约 `02` §2.4.4 三级策略的显式覆盖）。
///
/// 其余请求参数（工具、温度、上限、取消句柄、回调等）原样透传——不另建通道。
class _PinnedModelClient implements RouterModelClient {
  _PinnedModelClient(this.inner, {this.modelId, this.reasoningEffort});

  final RouterModelClient inner;
  final String? modelId;
  final String? reasoningEffort;

  @override
  Future<ModelResponse> complete(ModelRequest request) => inner.complete(
    ModelRequest(
      messages: request.messages,
      tools: request.tools,
      temperature: request.temperature,
      maxTokens: request.maxTokens,
      modelId: modelId ?? request.modelId,
      reasoningEffort: reasoningEffort ?? request.reasoningEffort,
      cancellation: request.cancellation,
      onAttempt: request.onAttempt,
      onRetry: request.onRetry,
      onPhaseChange: request.onPhaseChange,
    ),
  );
}

/// 把一条 [AgentEvent] 压成可落盘/可回传的映射（取证用）。
///
/// ## 为什么在装配点而不是 devtest 里
///
/// 事件是**执行器的产物**，它的字段会随执行器演进；把序列化写在消费端
/// （devtest / 证据脚本）意味着每次执行器加字段都要改两处。写在这里，
/// 消费端只认这一个形状。
Map<String, Object?> describeAgentEvent(AgentEvent event) {
  final Map<String, Object?> base = <String, Object?>{
    'kind': event.runtimeType.toString(),
  };
  switch (event) {
    case AgentStartEvent(:final String channel):
      base['channel'] = channel;
    case TurnStartEvent(:final int round):
      base['round'] = round;
    case TurnEndEvent(
      :final int round,
      :final int toolCallCount,
      :final bool hasReport,
    ):
      base['round'] = round;
      base['toolCallCount'] = toolCallCount;
      base['hasReport'] = hasReport;
    case ToolExecutionStartEvent(
      :final String toolCallId,
      :final String toolName,
      :final Map<String, Object?> arguments,
    ):
      base['toolCallId'] = toolCallId;
      base['toolName'] = toolName;
      base['arguments'] = arguments;
    case ToolExecutionEndEvent(
      :final String toolCallId,
      :final String toolName,
      :final bool isError,
      :final String? error,
    ):
      base['toolCallId'] = toolCallId;
      base['toolName'] = toolName;
      base['isError'] = isError;
      if (error != null) base['error'] = error;
    case AgentEndEvent(
      :final AgentStopReason stopReason,
      :final int rounds,
      :final String? errorCode,
    ):
      base['stopReason'] = stopReason.name;
      base['rounds'] = rounds;
      if (errorCode != null) base['errorCode'] = errorCode;
    case AgentErrorEvent(:final String code):
      base['code'] = code;
  }
  return base;
}

/// 从 `PhoneWorkerRuntime` 取工具清单（给需要单独列 schema 的调用方）。
List<LocalTool> phoneWorkerTools(PhoneWorkerRuntime runtime) =>
    runtime.registry.tools;

/// 上行通知通道用的 `MethodChannel` 名（与 Kotlin 侧 `CHANNEL` 同一个字面量）。
const String kPhoneWorkerChannel = kPhoneChannelName;
