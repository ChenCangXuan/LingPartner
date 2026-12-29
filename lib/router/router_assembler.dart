/// 生产装配：把「读配置 → 建客户端 → 装工具面 → 建 Router」串起来（契约 `02` §2.1、`01` §1.6.2、`07` §7.6）。
/// 没配置返 blocked；密钥不进日志；未接工具族装 `Absent*` 如实报错；端口与仓储共享 `ReadGuard`。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../business/record_domain_executor.dart';
import '../business/record_repository.dart';
import '../business/reminder_coordinator.dart';
import '../business/reminder_occurrence.dart';
import '../business/task_domain_executor.dart';
import '../business/task_repository.dart';
import '../core/config/router_model_config.dart';
import '../core/config/router_settings.dart';
import '../core/logging/app_logger.dart';
import '../core/partner/companion_profile.dart';
import '../data/db/acp_compression_store.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/token_usage_store.dart';
import '../data/partner_data_layer.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_types.dart';
import '../data/memory/persona_settings_store.dart';
import '../data/memory/person_table.dart';
import '../router/acp_kernel/acp_kernel.dart';
import '../router/archive.dart';
import '../router/budget.dart';
import '../router/global_workspace_board.dart';
import '../router/metered_model_client.dart';
import '../router/model_client.dart';
import '../router/projection_store.dart';
import '../router/recall.dart';
import '../router/recall_service.dart';
import '../router/segment_digest.dart' show BackupPort;
import '../router/session_registry.dart' show PartnerSessionIds;
import '../router/session_rotation.dart';
import '../router/session_window.dart';
import '../router/session_window_session.dart';
import '../router/standing_summary.dart';
import '../router/router_service.dart';
import '../router/tools/memory_port_impl.dart';
import '../router/tools/record_port_impl.dart';
import '../router/tools/reminder_port_impl.dart';
import '../router/tools/router_tools.dart';
import '../router/tools/session_tools.dart';
import '../router/tools/task_port_impl.dart';
import '../router/tools/domain_ports.dart';
import '../router/wire_tap_observer.dart';
import '../services/reminder/reminder_alarm_channel.dart';
import '../worker/workspace_digest.dart'
    show WorkspaceDigestCache, kWorkspaceDigestBoardMaxChars;
import '../writechain/engine_ledger.dart';
import '../writechain/proposal_store.dart';
import '../writechain/write_chain.dart';

part 'router_standing_person_scope.dart';

/// 装配结果：要么是一套可用的服务工厂，要么是「为什么不能」的稳定码。
class RouterAssembly {
  const RouterAssembly.ready({
    required RouterService Function() factory,
    required this.config,
    this.proposalStore,
    this.foldUnavailableReason,
    this.summaryGenerator,
  }) : _factory = factory,
       reason = null;

  const RouterAssembly.blocked(this.reason, {this.foldUnavailableReason})
    : _factory = null,
      config = null,
      proposalStore = null,
      summaryGenerator = null;

  final RouterService Function()? _factory;

  /// 就绪时的配置快照（供界面显示「当前用哪个模型」，不含密钥）。
  final RouterModelConfig? config;

  /// 后台低水位自动压缩模型摘要端口（挂 `TokenUsageCaller.contextSummary` 计量）。
  final AcpSummaryGenerator? summaryGenerator;

  /// 写链提案存储（契约 `06` §6.1.1）。
  ///
  /// **挂在这里而不是 `RouterService` 上**：写链不是 Router 的一部分——
  /// 契约 `06:56` 要求「业务写入全部走写链」，而 Router 只负责产生写意图。
  /// 把 store 塞进 `RouterService` 的构造签名会让 `router_service_test.dart`
  /// 等一批既有测试全要改，且语义上把「提案存储」误读成「Router 的组件」。
  ///
  /// 未就绪（[RouterAssembly.blocked]）时为 null。
  final ProposalStore? proposalStore;

  /// 不可用时的稳定码：`not-configured` / `incomplete` / `no-data-layer`。
  final String? reason;

  /// 折叠（分段摘要）**为什么没接线**的稳定码（W4-A，D29）。
  ///
  /// 闭集：`no-session-window` / `no-backup-port`；接好线时为 null。
  ///
  /// **为什么不并进 [reason]**：`reason` 说的是「这个 Router 根本不可用」，
  /// 而折叠缺线不影响对话主链——把它写进 `reason` 会让装配被误判成失败。
  /// 两者是不同层级的缺位，必须分开报。
  final String? foldUnavailableReason;

  bool get isReady => _factory != null;

  /// 建一个服务实例。未就绪时返回 null。
  RouterService? build() => _factory?.call();

  /// 建一个服务实例（**调用方已确认 [isReady]**）。
  ///
  /// 与 [build] 并存是为了让 `sessionFactory` 这种「要非空函数」的位置
  /// 不必写 `build()!`——那个 `!` 会把「已检查过 isReady」这件事藏在
  /// 一个操作符里，读代码的人无法确认它安全。
  RouterService buildRequired() {
    final RouterService Function()? factory = _factory;
    if (factory == null) {
      throw StateError('RouterAssembly 未就绪（reason=$reason）');
    }
    return factory();
  }
}

/// 唯一装配点。
abstract final class RouterAssembler {
  /// Debug-only 线缆抓包与窗口覆盖挂钩（由 `main.dart` 的 `kDebugMode` 分支写入；
  /// release/profile 下恒不生效）。
  static WireTapObserver? Function()? debugWireTapProvider;
  static int? Function()? debugContextWindowOverrideProvider;

  /// 装配一次。
  ///
  /// **先判 dataLayer**：没有数据层就没有 `memoryStore`，而人格渲染与召回
  /// 都读它。先判可以避免「构造到一半才发现缺依赖」——那种半成品对象
  /// 最容易在第一次对话时才炸。
  static Future<RouterAssembly> assemble({
    required RouterSettings settings,
    PartnerDataLayer? dataLayer,
    // 批 W2-1：人格键必填（修前默认 dafeiyu，两个人格的装配点全靠默认值）。
    required String personaKey,
    /// 工作区当日活动执行器（方案 P2-c；契约 `05` §5.1.6）。
    ///
    /// **由壳层注入**：实现要跑宿主侧脚本，而 Router 侧不碰进程、也不
    /// import `lib/worker/`（`router_loop_test.dart` 的反向断言）。
    /// 省略时工作区活动一律查不到（`reason: no_runner`）——伙伴只能说"查不到"，
    /// 不会把"没接"说成"今天没干活"。
    WorkspaceActivityRunner? workspaceActivity,
    /// T8 派活族端口（契约 `02` §2.2.2B）。
    ///
    /// **由调用方建好后注入，不在这里构造**：构造它需要 DSH 的 client 类型，
    /// 而验收 RW-2 有一条源码级反向断言（`main`）
    /// 禁止 `lib/router/` 下出现任何引擎层或 DSH 客户端包的引用。
    /// 那条判据是对的——Router 本体不该知道引擎怎么连。
    ///
    /// **注意那条断言是纯字符串匹配、不剥注释**：所以这段说明里也不能写出
    /// 具体的 import 路径字样，否则注释本身就会把判据打红（本轮实测踩过）。
    ///
    /// 传 null（或省略）时工具面装 `AbsentAssignmentPort`，
    /// 模型调派活工具会得到稳定码 `no_port:T8`：诚实失败。
    /// 构造入口见 `lib/worker/assignment_assembly.dart` 的 `buildAssignmentPort`。
    AssignmentPort? assignments, OutreachPort? outreach, // T9 触达：同 T8，由调用方注入（`present/outreach_port_impl.dart`）；省略即装 `AbsentOutreachPort`（`no_port:T9`）
    /// T10 会话管理端口（契约 `docs/spec/06-工具面.md` §6.2.3）。
    ///
    /// **同 T8/T9：由调用方注入，不在这里构造**。真实实现要包宿主的会话接口
    /// （列表 / 归档 / 永久删除），那是传输层的事，Router 侧不碰（RW-2）。
    ///
    /// 省略时工具面装 `AbsentSessionPort`，模型调会话工具得到稳定码
    /// `no_port:T10`：诚实失败，不假成功、不拿归档顶替删除。
    SessionPort? sessions,
    /// T10 的只读镜像与工作线视图来源（`list_all_sessions` 补全字段）。
    HostSessionMirrorStore? sessionMirrors,
    /// 观察器与审批桥的同步取值口（`running` / `waitingChildren` / `pendingAsksCount`）。
    ///
    /// **与 [sessionMirrors] 不同：这里不能自己构造**。它背后是宿主会话观察器与
    /// 审批桥，两者都长在传输层（`DshClient.watch` / `hostEvents`），装配器不认识
    /// DSH 客户端（RW-2）。省略时 `running` 给 null、`waitingChildren` 给 false、
    /// `pendingAsksCount` 给 0——诚实说「没观测」，而不是现算一个假值。
    HostSessionViewSource? sessionHostView,
    /// T12 模型目录端口（契约 `docs/spec/06-工具面.md` §6.2.5）。
    ///
    /// **同 T10：由调用方注入，不在这里构造**。目录来自宿主的模型清单接口，
    /// 是传输层的事；Router 侧只认 `ModelCatalogPort` 这个窄接口。
    ///
    /// 省略时工具面装 `AbsentModelCatalogPort`，模型调模型清单工具得到稳定码
    /// `no_port:T12`：诚实失败，不返回空目录冒充「宿主一个模型都没有」。
    ModelCatalogPort? models,
    /// T14 人物关系端口（契约 `docs/spec/06-工具面.md` §6.2.7）。
    ///
    /// **与 T10 不同：这里可以自己构造**。人物表在伙伴四库（`PartnerDatabase`）
    /// 里，装配层已经握着数据层，不需要任何传输层类型；省略时按本装配层的
    /// 数据层与伙伴键建一个真实实现，而不是装缺席端口——那会把「库里明明有
    /// 人」说成「这一侧没接上」。
    PersonPort? persons,
    /// T13 画像端口（契约 `docs/spec/06-工具面.md` §6.2.6）。
    ///
    /// **与 T14 同：省略时自己构造**。画像在伙伴四库的 `personas/` 下，
    /// 装配层握着 `MemoryStore`，不需要传输层类型。显式注入只用于测试与
    /// 需要换时钟的场合。
    PortraitPort? portraits,
    /// T11 例行任务端口（契约 `06` §6.2.4）。
    ///
    /// **同 T8/T9：由调用方注入，不在这里构造**。实现要开 `routines` 表、
    /// 排系统闹钟、派活给 T8，这三件事都在 `lib/present/` 与 `lib/worker/`；
    /// Router 侧只认 `RoutinePort` 这个窄接口（RW-2 的反向断言也禁止
    /// `lib/router/` 下出现数据层与调度层的引用）。
    ///
    /// 省略时工具面装 `AbsentRoutinePort`，模型调例行任务工具得到稳定码
    /// `no_port:T11`：诚实失败，不返回空清单冒充「一条都没有」。
    /// 构造入口见 `lib/present/routine_assembly.dart` 的 `buildRoutinePort`。
    RoutinePort? routines,
    /// T13 日记端口（契约 `06` §6.2.6）。
    ///
    /// **同 T11：由调用方注入**。它跑的是巩固管线，而 Router 侧不 import
    /// `lib/worker/`；装成缺席端口时模型调 `run_diary` 得到 `no_port:T13`。
    /// 构造入口见 `lib/present/diary_port_impl.dart` 的 `DiaryToolPortImpl`。
    DiaryPort? diaries,
    /// 投影落点的**根目录**（契约 `04` §4.5.2）。
    ///
    /// **省略时由装配层自己解析应用缓存目录**（`$APP_CACHE`），落点是
    /// `$APP_CACHE/personas/<persona_key>/projection/<generation>.json`。
    /// 显式注入是为了让调用方（生产壳层、单测）能指定别的根。
    ///
    /// **解析不到就不装 `ProjectionStore`**（如单测没有插件通道）：
    /// `RouterService` 会打一条 WARN「投影来源未持久化」——诚实缺位，
    /// 不假装已持久化。
    String? projectionCacheRoot,
    /// 会话窗口（W4-A）。**由持有会话状态的一方注入**：`SessionWindow` 是
    /// 「这一场对话里逐条进来的条目」，装配层自己造不出来——它没有条目流。
    ///
    /// 省略（或 null）时不装 `segmentDigest` / `sessionWindow`，并打 WARN
    /// `fold-wiring-missing`（原因 `no-session-window`），把原因暴露到
    /// [RouterAssembly.foldUnavailableReason] 供诊断面显示。
    SessionWindow? sessionWindow,
    /// 备份端口（W4-A）。`SegmentDigest` 用它判断某段是否已完整备份，
    /// 没备份就不许折叠（否则撕掉的原文没有落点）。
    ///
    /// 省略（或 null）时仍装 `SegmentDigest(backup: null)`——**fail-closed**：
    /// 每段都否决为 `backup-missing`，宁可折不动也不谎报「已备份」。
    /// 同时打 WARN `fold-backup-missing`（原因 `no-backup-port`）。
    BackupPort? backupPort,
    /// T5 记忆候选写入后的巩固可用性探针（`04` §4.7.10，V1.3-W5a）。
    bool Function()? consolidationGeneratorAvailable,
    /// 观察库（W2-3）：记忆候选里 `event:<segId>` 来源的查真库入口。
    ///
    /// **为什么必须由调用方注入**：观察库随观察管线存活，数据层
    /// （[PartnerDataLayer]）不持有它的句柄，装配层自己造不出来。
    /// 省略（或 null）时该来源退回「调用方自证」，不假装查过——
    /// 因此老调用点不传也不改变既有行为。
    ObsDatabase? obsDatabase,
    /// 跨轮长驻的代际状态持有者（`V1.3-W5b`：挂在 `PartnerSessionWindowSession`）。
    GenerationState? generationState,
    /// T15 上下文工作台端口（省略且提供受管 `sessionWindow` 时自动构造）。
    ContextPort? context,
    /// 只读线缆抓包观察器（`V1.3-W6b`；release 构建恒忽略）。
    WireTapObserver? wireTapObserver,
    /// 测试态上下文窗口单一真源覆盖（如 `48_000`，`V1.3-W6b` 预埋）。
    int? contextWindowOverride,
  }) async {
    if (dataLayer == null) {
      return const RouterAssembly.blocked('no-data-layer');
    }

    final configRevision = RouterSettings.changeRevision.value;
    final (config: config,apiKey: apiKey) = await settings.readModelAccess();
    if (config == null) {
      return const RouterAssembly.blocked('not-configured');
    }
    if (config.defaultModelId.isEmpty) {
      return const RouterAssembly.blocked('incomplete');
    }
    if (configRevision != RouterSettings.changeRevision.value || apiKey == null || apiKey.isEmpty) {
      return const RouterAssembly.blocked('not-configured');
    }

    final PartnerDataLayer layer = dataLayer;
    final WireTapObserver? effectiveWireTap = kReleaseMode
        ? null
        : (wireTapObserver ??
              (kDebugMode ? debugWireTapProvider?.call() : null));
    final int effectiveContextWindow =
        contextWindowOverride ??
        (kDebugMode ? debugContextWindowOverrideProvider?.call() : null) ??
        config.contextWindow ??
        ContractDefaults.contextWindow;
    final PartnerSessionWindowSession? owningSession =
        sessionWindow == null ? null : sessionOwningWindow(sessionWindow);
    if (owningSession != null) {
      owningSession.acpStore ??= AcpCompressionStore(layer.partnerDatabase);
    }
    final ContextPort? effectiveContextPort =
        context ?? owningSession?.createContextPort(
          contextWindow: effectiveContextWindow,
        );

    // The hot path reads the existing projections in memory. Only enabling
    // shared background on an owner-only snapshot requires a new read.
    final _StandingCacheHolder standingHolder = await _acquireStandingHolder(
      layer: layer,
      personaKey: personaKey,
      generationState: generationState,
    );
    FutureOr<StandingInput?> standingInputProvider(
      PartnerTurnRequest request,
      String generation,
    ) {
      // This assembler owns a single partner's data layer projection.
      if (request.personaKey != personaKey) return null;

      StandingInput? fromCurrentSnapshot() {
        final _StandingSnapshot snapshot = standingHolder.snapshot;
        final bool shared = _allowsSharedStanding(personaKey) && snapshot.hasSharedPersons;
        final List<PersonRow> persons = shared ? snapshot.persons : snapshot.ownPersons;
        if (persons.isEmpty && snapshot.focuses.isEmpty && snapshot.episodes.isEmpty) {
          return null;
        }
        return StandingInput(
          personaKey: request.personaKey,
          generation: generation,
          request: request.userText,
          now: request.now,
          // 常驻摘要的 token 预算取契约 `04` §4.6 的份额（`ContextBudget`
          // 的 standing 份额），与召回各自独立计量，不互相借用额度。
          tokenBudget: const ContextBudget().standingTokensLimit,
          alreadyInjected: request.alreadyInjected,
          injectedFingerprints: request.injectedFingerprints,
          persons: persons,
          ownPersons: shared ? snapshot.ownPersons : null,
          focuses: snapshot.focuses,
          episodes: snapshot.episodes,
          // **召回候选故意留空**：情境召回由注入的 `RecallService` 独占，
          // 而 `RouterService` 只把 `standingText` 送进提示词（常驻摘要层内部
          // 的召回项不进提示词）。再塞一份候选只会让同一批候选被排两遍、
          // 白耗预算。
          recallCandidates: const <RecallCandidate>[],
        );
      }
      return _allowsSharedStanding(personaKey) && !standingHolder.snapshot.hasSharedPersons
          ? standingHolder.refreshSharedPersons().then((_) => fromCurrentSnapshot())
          : fromCurrentSnapshot();
    }

    // **投影落点的根**（契约 `04` §4.5.2）：`$APP_CACHE/personas/<persona_key>/projection/<generation>.json`。
    //
    // **为什么装配层能解析应用缓存目录**：`lib/data/**` 是纯 Dart 域，
    // 不许调 `getApplicationCacheDirectory`（根目录由装配层注入）；
    // 装配层就是这里。`lib/router/projection_store.dart` 本身只收已解析的
    // `rootDir`，不引路径插件。
    //
    // **解析不到就不装**（单测无插件通道）：此时 `RouterService` 会打 WARN
    // 「投影来源未持久化」——诚实缺位，不假装写盘成功。
    String? cacheRoot = projectionCacheRoot;
    if (cacheRoot == null) {
      try {
        cacheRoot = (await getApplicationCacheDirectory()).path;
      } catch (error) {
        AppLogger.instance.w(
          '应用缓存目录取不到 ${AppLogger.summarizeError(error)}',
          tag: LogTag.router,
        );
        cacheRoot = null;
      }
    }
    final ProjectionStore? projectionStore = cacheRoot == null
        ? null
        : FileProjectionStore(rootDir: p.join(cacheRoot, 'personas'));

    // **提案存储在这里建，不放进 factory 里**：它是跨会话的持久事实
    // （`plans` / `plan_steps_v2` 落在 `dshpartner_partner`），而 `factory()`
    // 每次调用都新建一套服务实例。把 store 也塞进 factory 会得到
    // 「每轮对话一个新 store」——提案的认领代次因此对不上（契约 `06:107`
    // 要求代次单调递增，跨会话复用同一 store 才能保证）。
    final ProposalStore proposalStore = ProposalStore(db: layer.partnerDatabase);
    // **写链执行器在这里建一次，两个仓储共用同一个实例**（裁定 D-1）。
    //
    // 为什么不是「每个仓储各建一个 WriteChain」：`WriteChain` 只持有
    // `ProposalStore`（跨会话的持久事实），它本身无每会话状态，
    // 所以两个仓储共享一个是安全的；而各建一个会让「谁在写」在日志里
    // 分成两个对象，崩溃对账时无法确认是同一条写链。
    //
    // 为什么 `stepSpecReader` 仍留空：`execute`（有提案的模型路径）还需要
    // 一个「读 `plan_steps_v2` 行」的实现，而那个入口的调用方是确认卡之后
    // 的会话侧——本波（W0）只收口**直编路径**（`executeDirect` 不需要它，
    // 因为步骤行直接由调用方给）。留空即「有提案路径未接」，不假装接线。
    final WriteChain writeChain = WriteChain(
      store: proposalStore,
      // 同 `home_shell` 的说明（A7-06）：账本不传则 engine 步恒 `failed`。
      engineLedger: EngineActionLedger(db: layer.partnerDatabase),
    );
    // ---- 折叠注入（W4-A，D29）----
    //
    // **为什么窗口由调用方给**：`SessionWindow` 是会话里逐条进来的条目流，
    // 装配层没有它；伪造一个空窗口会让 `SegmentSelector` 永远选不到段，
    // 折叠静默永不发生——比明确缺位更坏。所以缺就是缺，如实报。
    final String? foldUnavailableReason;
    if (sessionWindow == null) {
      foldUnavailableReason = 'no-session-window';
      AppLogger.instance.w(
        'fold-wiring-missing reason=no-session-window',
        tag: LogTag.router,
      );
    } else if (backupPort == null) {
      foldUnavailableReason = 'no-backup-port';
      AppLogger.instance.w(
        'fold-backup-missing reason=no-backup-port',
        tag: LogTag.router,
      );
    } else {
      foldUnavailableReason = null;
    }

    // **审计落盘的根与投影同根**（`$APP_CACHE/personas`）：两者都是人格私有
    // 派生物，放一处便于一起备份/清理。文件由 `RouterService` 按代际写
    // `<root>/<personaKey>/fold_audit/<generation>.jsonl`——
    // **文件名里的代际只有 `RouterService` 知道**（`GenerationState` 是它的
    // 私有状态），所以这里只给根目录、不给成品 sink：
    // 否则装配层得自己维护一个和 Router 内部代际同步的副本，必然漂移。
    final String? foldAuditDir = cacheRoot == null
        ? null
        : p.join(cacheRoot, 'personas');

    // 后台自动压缩摘要端口：仅在回合后低水位触发时按需调模型，不占主对话热路径，
    // 计量归口 `TokenUsageCaller.contextSummary`；调用异常时由压缩器自动降级兜底。
    Future<String?> summaryGenerator(AcpSummaryRequest request) async {
      final RouterModelClient client = MeteredModelClient(
        inner: HttpRouterModelClient(
          baseUrl: config.baseUrl,
          modelId: config.defaultModelId,
          apiKey: apiKey,
          configRevision: configRevision,
          providerId: '',
          defaultReasoningEffort: config.reasoningEffort,
          defaultMaxOutputTokens: request.targetMaxTokens.clamp(128, 1200),
        ),
        store: TokenUsageStore(layer.partnerDatabase),
        caller: TokenUsageCaller.contextSummary,
        resolveModelId: () => config.defaultModelId,
      );
      final ModelResponse response = await client.complete(
        ModelRequest(
          messages: <ModelMessage>[
            ModelMessage.system(request.systemPrompt),
            ModelMessage.user(request.userPrompt),
          ],
          tools: const <Map<String, Object?>>[],
          maxTokens: request.targetMaxTokens.clamp(128, 1200),
        ),
      );
      final String text = response.content.trim();
      return text.isEmpty ? null : text;
    }

    GlobalWorkspaceBoardRegistry.setAsyncReader(
      (String pk) => buildGlobalWorkspaceBoardFromDb(
        db: layer.partnerDatabase,
        personaKey: pk,
        workspaceOverview: WorkspaceDigestCache.instance.textFor(
          pk,
          maxChars: kWorkspaceDigestBoardMaxChars,
        ),
      ),
    );
    return RouterAssembly.ready(
      config: config,
      proposalStore: proposalStore,
      foldUnavailableReason: foldUnavailableReason,
      summaryGenerator: summaryGenerator,
      factory: () {
        // **每次装配新建一套仓储与已读守卫**：会话边界（§12.15.3）要求
        // 已读集合随会话清空，复用一个跨会话的仓储会让「上一个会话读过」
        // 变成新会话的错觉——那正是 W1 要禁的。
        //
        // **域提交器也在这里建**：它们持有域库连接，而域库随数据层存活；
        // 每次装配重建一个 executor 只是多一个无状态壳，成本可忽略，
        // 且能让「本会话的写链实例」与「本会话的仓储」生命周期对齐。
        final TaskDomainExecutor taskExecutor = TaskDomainExecutor(
          database: layer.taskDatabase,
        );
        final RecordDomainExecutor recordExecutor = RecordDomainExecutor(
          database: layer.recordsDatabase,
        );
        final TaskRepository taskRepository = TaskRepository(
          database: layer.taskDatabase,
          // 附件引用行在记录域库（契约 `09` §9.6.3）：软删任务要连带清理它们。
          recordsDatabase: layer.recordsDatabase,
          writeChain: writeChain,
          executor: taskExecutor,
        );
        // **记录域与任务域共享同一个 `ReadGuard` 实例族**，但域号不同
        // （`ReadDomains.task` vs `ReadDomains.record`）：任务 `t-1` 与
        // 记录 `t-1` 不互相豁免（`domain_ports.dart` 的设计）。
        final RecordRepository recordRepository = RecordRepository(
          database: layer.recordsDatabase,
          writeChain: writeChain,
          executor: recordExecutor,
        );
        final ReadLedger ledger = ReadLedger();

        // ---- T4 提醒：求值器 + 端口 ----
        //
        // **账本必须新建**：`OccurrenceLedger` 是每个会话一份的内存态，
        // 复用一个跨会话的实例会让「上一会话排过的槽」变成新会话的幽灵，
        // 而清幽灵的唯一路径是重算——那正是账本本来要回答的问题。
        final OccurrenceLedger occurrenceLedger = OccurrenceLedger();
        final ReminderCoordinator reminderCoordinator = ReminderCoordinator(
          taskDatabase: layer.taskDatabase,
          ledger: occurrenceLedger,
          defaultsReader: const AbsentReminderDefaultsReader(),
          logicalDayReader: const AbsentLogicalDaySettingsReader(),
          sink: MethodChannelReminderAlarmSink(),
        );

        // **一张冷却表，两处共用**（D59-COOL；契约 `06` §6.2.5）：
        // 客户端吃到 429 时往里记一笔，`list_worker_models` 从同一个实例读出
        // `cooldownUntil`。分建两个实例等于工具面永远看到空表。
        //
        // 只活在这一次装配（= 一个会话）里：冷却证据属于这一轮运行，跨会话
        // 复用会让新会话继承上一个会话的旧断言。
        final ModelCooldownStore modelCooldowns = ModelCooldownStore();

        final RouterModelClient baseModelClient = HttpRouterModelClient(
          baseUrl: config.baseUrl,
          modelId: config.defaultModelId,
          apiKey: apiKey,
          configRevision: configRevision,
          cooldowns: modelCooldowns,
          // `RouterModelConfig` 只有 providerDisplayName，没有稳定 provider id；
          // 用空串（任务书 §3.5 允许），键仍唯一到 modelId。
          providerId: '',
          defaultReasoningEffort: config.reasoningEffort,
          defaultMaxOutputTokens: config.maxOutputTokens,
        );
        final RouterModelClient meteredModelClient = MeteredModelClient(
          inner: baseModelClient,
          store: TokenUsageStore(layer.partnerDatabase),
          caller: TokenUsageCaller.routerChat,
          resolveModelId: () => config.defaultModelId,
        );
        return RouterService(
          modelClient: meteredModelClient,
          archivePolicy: const ArchivePolicy(thresholdRatio: 0.95),
          tools: buildRouterToolRegistry(
            tasks: TaskPortImpl(
              repository: taskRepository,
              personaKey: personaKey,
              sessionId:
                  owningSession?.sessionId ??
                  PartnerSessionIds.mainConversationFor(personaKey),
            ),
            records: RecordPortImpl(repository: recordRepository),
            query: QueryPortImpl(
              repository: taskRepository,
              records: recordRepository,
              // 工作区当日活动（方案 P2-c）：执行器由**壳层**经 `workspaceActivity`
              // 参数注入。Router 侧不 import `lib/worker/`（反向断言禁止），
              // 所以这里只接收已经构造好的函数，不自己 new。
              workspaceActivity: workspaceActivity,
            ),
            reminders: ReminderPortImpl(
              taskDatabase: layer.taskDatabase,
              coordinator: reminderCoordinator,
              // **默认值持久化必须注入**：不注入就退回「只写内存」，
              // 用户改的提前量重启即失效（§0.14.7 记过这条债）。
              settingsStore: PersonaSettingsStore(
                personasRoot: p.join(layer.filesDir, 'personas'),
                jail: layer.jail,
              ),
            ),
            memory: MemoryPortImpl(
              store: layer.memoryStore,
              jail: layer.jail,
              personaKey: personaKey,
              consolidationGeneratorAvailable: consolidationGeneratorAvailable,
              // 任务/记录两库数据层在手，直接转交：`task:` / `record:` 来源查真库。
              taskDatabase: layer.taskDatabase,
              recordsDatabase: layer.recordsDatabase,
              // 观察库只有壳层持有（数据层没有它的句柄）：省略时
              // `event:` 来源退回直塞，不假装查过。
              obsDatabase: obsDatabase,
            ),
            assignments: assignments,
            // T9 触达（契约 `02` §2.2.2B；仲裁在端口侧，见 `07` §7.13）。
            // **由调用方注入而不是在这里构造**：构造它要拿呈现桥接
            // （`MethodChannelPresentBridge` 是 `main.dart` 的启动期全局），
            // 装配器拿到它会变成「装配器依赖在场层」的环。
            // 省略时工具面装 `AbsentOutreachPort`，模型调触达工具得到
            // 稳定码 `no_port:T9`：诚实失败，不假发。
            outreach: outreach,
            sessions: sessions,
            sessionMirrors: sessionMirrors ?? HostSessionMirrorStore(
              db: layer.partnerDatabase,
            ),
            sessionHostView: sessionHostView,
            models: models,
            cooldowns: modelCooldowns,
            persons:
                persons ??
                PersonToolPortImpl(
                  partnerDatabase: layer.partnerDatabase,
                  personaKey: personaKey,
                  readSharedUserScope: () => activeCompanionNotifier
                      .value
                      .profileFor(personaKey)
                      .includeSharedUserBackground,
                ),
            // T13 画像（契约 `06` §6.2.6）：同 T14，数据层在手就自己造——
            // 画像文件就在 `personas/` 下，装缺席端口会把「本地明明有画像」
            // 说成「这一侧没接上」。
            portraits:
                portraits ??
                PortraitToolPortImpl(
                  personaKey: personaKey,
                  store: layer.memoryStore,
                  readAllowSharedPortrait: () => activeCompanionNotifier
                      .value
                      .profileFor(personaKey)
                      .includeSharedUserBackground,
                ),
            // T11 / T13：例行任务与日记都由调用方注入（见 assemble 的同名形参）。
            // 两者都缺席时行为与本次改动之前一致（`no_port:T11` / `no_port:T13`）。
            routines: routines,
            diaries: diaries,
            context: effectiveContextPort,
            ledger: ledger,
          ),
          memoryStore: layer.memoryStore,

          // ---- W3 三能力 + W5b 有写即失效缓存、代际跨轮持有与真实窗口透传 ----
          recallService: RecallService(
            source: MemoryRecallCandidateSource(layer.memoryStore),
          ),
          standingSummary: StandingSummary(
            cache: standingHolder.cache,
            invalidation: standingHolder.invalidation,
          ),
          standingInputProvider: standingInputProvider,
          projectionStore: projectionStore,
          generationState: generationState,
          defaultContextWindow: effectiveContextWindow,
          wireTapObserver: kReleaseMode ? null : effectiveWireTap,

          // ---- 上下文压缩工作台单一真源（契约 `04` §4.7）----
          //
          // 生产链路退役旧 `SegmentDigest` 窗口折叠，由 `lib/router/acp_kernel/`
          // （`PostTurnAutoCompressor` + `SessionContextPort`）独占承担模型侧上下文
          // 压缩治理，避免已被折叠的残缺文本再喂给 `acp_kernel` 造成双重失真。
          segmentDigest: null,
          sessionWindow: sessionWindow,
          foldAuditDir: foldAuditDir,
        );
      },
    );
  }
}

/// 把传输层的会话端口接到工具面（T10）。
///
/// 壳层（`lib/main.dart` 与伙伴会话页）只调这个函数，不必 import 工具层的
/// [SessionPort]——两处装配点因此只多一个实参，不各引一次工具面类型。
///
/// [onArchived] 是归档成功之后的记账钩子（契约 `02` §2.8.4）：桥不 import
/// 数据库，由装配层把伙伴库的写入接进来，这里原样透传。
SessionPort sessionPortFromTransport(
  SessionToolPort port, {
  Future<void> Function(String sessionId)? onArchived,
}) => SessionToolPortBridge(port, onArchived: onArchived);

/// 常驻摘要的**事实源快照**（契约 `04` §4.5）。
///
/// **快照而不是每轮现读**：provider 是同步函数，读盘只能异步，故在装配期
/// 读一次并缓存。**空快照就整块留空**——没有事实源时返回 null，不造假。
class _StandingSnapshot {
  const _StandingSnapshot({
    required this.persons,
    required this.ownPersons,
    required this.hasSharedPersons,
    required this.focuses,
    required this.episodes,
  });

  /// 人物表里的活跃行（契约 `04` §4.6.2：人物表是「这个人是谁」的真源）。
  final List<PersonRow> persons;
  final List<PersonRow> ownPersons;
  final bool hasSharedPersons;

  /// 持续焦点（`work_context` / `environment_fact` 与 `beliefs` 区的活跃文档）。
  final List<StandingFocus> focuses;

  /// 必要经历（`episodes` 区的活跃文档）。
  final List<StandingEpisode> episodes;

}

class _StandingCacheHolder {
  _StandingCacheHolder({
    required this.layer,
    required this.personaKey,
    required this.snapshot,
  });

  final PartnerDataLayer layer;
  final String personaKey;
  final StandingSummaryCache cache = StandingSummaryCache();
  final ProjectionInvalidation invalidation = ProjectionInvalidation();
  final List<WeakReference<GenerationState>> _boundGenerations =
      <WeakReference<GenerationState>>[];
  bool _listenersAttached = false;
  Future<void>? _refreshing;
  _StandingSnapshot snapshot;

  void attachGeneration(GenerationState? state) {
    if (state == null) return;
    _boundGenerations.removeWhere((WeakReference<GenerationState> w) => w.target == null);
    if (!_boundGenerations.any((WeakReference<GenerationState> w) => identical(w.target, state))) {
      _boundGenerations.add(WeakReference<GenerationState>(state));
    }
  }

  void ensureListenersAttached() {
    if (_listenersAttached) return;
    _listenersAttached = true;
    void onWrite(String writtenPersona) {
      if (writtenPersona != personaKey) return;
      invalidation.invalidate(personaKey: personaKey, layer: 'standing');
      _scheduleReload();
    }

    layer.memoryStore.addWriteListener(onWrite);
    PersonTable.addDatabaseWriteListener(layer.partnerDatabase, onWrite);
    layer.memoryStore.addForgetListener((String forgottenPersona, String objectId) {
      if (forgottenPersona != personaKey) return;
      invalidation.invalidate(personaKey: personaKey, layer: 'standing');
      _boundGenerations.removeWhere((WeakReference<GenerationState> w) => w.target == null);
      for (final WeakReference<GenerationState> ref in _boundGenerations) {
        ref.target?.markInvalidated(reason: 'forget:$objectId');
      }
      AcpCompressionStore(layer.partnerDatabase)
          .clearByPersona(personaKey)
          .catchError((_) => 0);
      _scheduleReload();
    });
  }

  Future<void> refreshSharedPersons() async {
    final Future<void>? pending = _refreshing;
    if (pending != null) await pending;
    if (!_allowsSharedStanding(personaKey) || snapshot.hasSharedPersons) return;
    await (_refreshing ??= _readStandingPersons(layer, personaKey, shared: true)
        .then((people) {
          if (people == null) return; // Keep the valid owner-only projection.
          final _StandingSnapshot current = snapshot;
          snapshot = _StandingSnapshot(
            persons: people.scoped,
            ownPersons: people.own,
            hasSharedPersons: true,
            focuses: current.focuses,
            episodes: current.episodes,
          );
        })
        .whenComplete(() => _refreshing = null));
  }

  Future<void> _scheduleReload() {
    final Future<void>? current = _refreshing;
    if (current != null) return current;
    return _refreshing = _readStandingSnapshot(layer, personaKey)
        .then((_StandingSnapshot fresh) {
          snapshot = fresh;
        })
        .catchError((Object _) {})
        .whenComplete(() {
          _refreshing = null;
        });
  }
}

final Expando<Map<String, _StandingCacheHolder>> _standingHoldersByLayer =
    Expando<Map<String, _StandingCacheHolder>>('standingHoldersByLayer');

Future<_StandingCacheHolder> _acquireStandingHolder({
  required PartnerDataLayer layer,
  required String personaKey,
  GenerationState? generationState,
}) async {
  final Map<String, _StandingCacheHolder> perPersona =
      _standingHoldersByLayer[layer] ??= <String, _StandingCacheHolder>{};
  final _StandingCacheHolder? existing = perPersona[personaKey];
  if (existing != null) {
    existing.attachGeneration(generationState);
    existing.ensureListenersAttached();
    return existing;
  }
  final _StandingSnapshot initial = await _readStandingSnapshot(
    layer,
    personaKey,
  );
  final _StandingCacheHolder created = _StandingCacheHolder(
    layer: layer,
    personaKey: personaKey,
    snapshot: initial,
  );
  created.attachGeneration(generationState);
  created.ensureListenersAttached();
  perPersona[personaKey] = created;
  return created;
}

/// 读出常驻摘要的事实源（人物表 + 记忆区）。
///
/// **只读真实存在的东西**：人物表行、活跃的记忆文档。缺项一律**跳过**，
/// 不补假对象——常驻摘要里出现的每个人、每个焦点都必须能追回真实的一行
/// （契约 `04` §4.6.2 / 证据可回溯）。
Future<_StandingSnapshot> _readStandingSnapshot(
  PartnerDataLayer layer,
  String personaKey,
) async {
  final bool shared = _allowsSharedStanding(personaKey);
  final people = await _readStandingPersons(layer, personaKey, shared: shared);
  final List<StandingFocus> focuses = await _readFocuses(layer, personaKey);
  final List<StandingEpisode> episodes = await _readEpisodes(layer, personaKey);
  return _StandingSnapshot(
    persons: people?.scoped ?? const <PersonRow>[],
    ownPersons: people?.own ?? const <PersonRow>[],
    hasSharedPersons: shared && people != null,
    focuses: focuses,
    episodes: episodes,
  );
}


/// 持续焦点：`work_context` / `environment_fact` 与 `beliefs` 区的活跃文档。
///
/// 环境事实（`environment_fact`）由常驻摘要承载，契约 `04` §4.8.1；采样与
/// 排序沿用与 `work_context` 同一套处理，不另设分支。
///
/// **只取 `summary`**：契约 `04` §4.4 规定索引、常驻摘要、情境召回都只读
/// 一行摘要，不读正文。
Future<List<StandingFocus>> _readFocuses(
  PartnerDataLayer layer,
  String personaKey,
) async {
  final List<StandingFocus> focuses = <StandingFocus>[];
  for (final MemoryArea area in const <MemoryArea>[
    MemoryArea.workContext,
    MemoryArea.environmentFacts,
    MemoryArea.beliefs,
  ]) {
    final List<MemoryDocument> docs = await _readActiveDocs(layer, personaKey, area);
    for (final MemoryDocument doc in docs) {
      // **kind 只认三种**（`work_context` / `environment_fact` / `belief`）：
      // `StandingFocus` 的契约如此（§4.8.1 环境事实由常驻摘要承载），
      // 人格层与其它层不进折叠。
      final String kind = doc.type?.wire ?? '';
      if (kind != MemoryType.workContext.wire &&
          kind != MemoryType.environmentFact.wire &&
          kind != MemoryType.belief.wire) {
        continue;
      }
      final String? id = doc.id;
      final String? summary = doc.summary;
      final int? revision = doc.revision;
      if (id == null || id.isEmpty) continue;
      if (summary == null || summary.trim().isEmpty) continue;
      // **没有真实 revision 的文档不进摘要**：来源版本号是投影落盘与
      // 失效判定的依据，编一个 0 会让「哪一版事实」永远说不清。
      if (revision == null || revision <= 0) continue;
      focuses.add(
        StandingFocus(
          id: id,
          revision: revision,
          text: summary.trim(),
          kind: kind,
        ),
      );
    }
  }
  return focuses;
}

/// 必要经历：`episodes` 区的活跃文档。
///
/// **要求期段两端齐全**：缺起止时间的经历无法参与「按时间倒序取最近两条」
/// 的取舍，直接跳过。
Future<List<StandingEpisode>> _readEpisodes(
  PartnerDataLayer layer,
  String personaKey,
) async {
  final List<StandingEpisode> episodes = <StandingEpisode>[];
  final List<MemoryDocument> docs = await _readActiveDocs(
    layer,
    personaKey,
    MemoryArea.episodes,
  );
  for (final MemoryDocument doc in docs) {
    final String? id = doc.id;
    final String? summary = doc.summary;
    final int? revision = doc.revision;
    if (id == null || id.isEmpty) continue;
    // **人格层永不进折叠**：`ss-` 前缀与 `self_state` 来源一律不进摘要。
    if (id.startsWith('ss-')) continue;
    if (summary == null || summary.trim().isEmpty) continue;
    if (revision == null || revision <= 0) continue;
    // **正文里带 `self_state` 的也不要**：`StandingSummary` 的人格层不折叠
    // 纪律会让它整块抛错（ArgumentError），宁可这一条不进摘要。
    if (summary.contains('self_state')) continue;
    final DateTime? periodStart = DateTime.tryParse(doc.periodStart ?? '');
    final DateTime? periodEnd = DateTime.tryParse(doc.periodEnd ?? '');
    if (periodStart == null || periodEnd == null) continue;
    final List<String> sources = doc.sources ?? const <String>[];
    if (sources.any((String s) => s == 'self_state' || s.startsWith('ss-'))) {
      continue;
    }
    episodes.add(
      StandingEpisode(
        id: id,
        revision: revision,
        text: summary.trim(),
        periodStart: periodStart,
        periodEnd: periodEnd,
        sources: sources,
      ),
    );
  }
  return episodes;
}

/// 读一个记忆区里的活跃文档。
///
/// **单篇读失败只跳过那一篇**：一篇坏文档不该让整块常驻摘要消失。
Future<List<MemoryDocument>> _readActiveDocs(
  PartnerDataLayer layer,
  String personaKey,
  MemoryArea area,
) async {
  final List<MemoryDocument> docs = <MemoryDocument>[];
  List<String> paths;
  try {
    paths = await layer.memoryStore.listArea(personaKey, area);
  } catch (error) {
    AppLogger.instance.w(
      '常驻摘要读取区失败 ${AppLogger.summarizeError(error)}',
      tag: LogTag.router,
    );
    return docs;
  }
  for (final String path in paths) {
    String? raw;
    try {
      raw = await layer.memoryStore.readRaw(personaKey, path);
    } catch (error) {
      AppLogger.instance.w(
        '常驻摘要读取条目失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.router,
      );
      continue;
    }
    if (raw == null) continue;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) continue;
    // **只认活跃文档**：候选 / 过期 / 撤回 / 归档的都不进常驻摘要。
    if (doc.status != MemoryStatus.active) continue;
    // **归属必须是本人格**：别的人格目录不串味。
    final String? owner = doc.personaKey;
    if (owner != null && owner != personaKey) continue;
    docs.add(doc);
  }
  return docs;
}
