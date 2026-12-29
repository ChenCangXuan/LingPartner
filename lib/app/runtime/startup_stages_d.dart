import 'dart:async';
import 'dart:io' show Directory, File;

import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 导航注入点（批 G14）：`navigate` / `pop` 的语义由 app 的路由表与内层
import 'package:dshpartner/app/runtime/app_runtime_container.dart';
import 'package:dshpartner/app/runtime/consolidation_bootstrap.dart'
    as consolidation_bootstrap;
import 'package:dshpartner/app/runtime/day_close_pipeline_coordinator.dart';
import 'package:dshpartner/app/runtime/memory_reads.dart' as memory_reads;
import 'package:dshpartner/app/runtime/partner_state_sanitizer.dart';
import 'package:dshpartner/app/runtime/portrait_backfill.dart';
import 'package:dshpartner/app/runtime/probes.dart' as probes;
// Navigator 定义，devtest 只认注入。main 是唯一同时认识两边的地方。
import 'package:dshpartner/core/config/keystore_secret_store.dart';
import 'package:dshpartner/core/config/router_settings.dart';
import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/core/providers/app_providers.dart'
    show SharedPreferencesCache;
import 'package:dshpartner/core/time/testable_clock.dart';
import 'package:dshpartner/data/db/acp_compression_store.dart';
import 'package:dshpartner/data/db/db_names.dart'; // 产品根（`PartnerPaths`）：巡检记录落 `exports/巡检/`。
import 'package:dshpartner/data/db/token_usage_store.dart';
import 'package:dshpartner/data/partner_data_layer.dart';
import 'package:dshpartner/data/session_history_store.dart';
import 'package:dshpartner/devtest/debug_switch.dart'; // 造数开关（批 G13：D127 画像没接上模型）。
import 'package:dshpartner/bootstrap/edition_ports.dart';
// `selectSentMailbox` 带 `@visibleForTesting`：发信归档与探针必须是同一份选择
// 逻辑（另写一份会让「探针说选它」与「归档真写它」脱钩）。唯一调用点在 debug-only
// 的探针读数里，生产路径不上这里，故就地压掉这条 lint。
// ignore: invalid_use_of_visible_for_testing_member
import 'package:dshpartner/present/backup_scheduler.dart'; // 统一日结兜底备份（§5.1）。
import 'package:dshpartner/present/inspector_record.dart'; // 记忆巡检记录（M7）。
import 'package:dshpartner/present/memory_inspector.dart'; // 记忆巡检七项（M7）。
import 'package:dshpartner/present/memory_inspector_scheduler.dart'; // 巡检节奏（M7）。
import 'package:dshpartner/worker/consolidation_assembly.dart';
import 'package:dshpartner/worker/conversation_memory_extractor.dart';
import 'package:dshpartner/worker/event_episode_source.dart';
import 'package:dshpartner/worker/portrait_generator.dart';
import 'package:dshpartner/worker/shared_prefs_watermark_kv.dart';
import 'package:dshpartner/router/metered_model_client.dart';
import 'package:dshpartner/router/consolidation.dart';
import 'package:dshpartner/router/watermark.dart';
import 'package:dshpartner/data/memory/candidate_promoter.dart';
import 'package:dshpartner/data/memory/memory_store.dart';
import 'package:dshpartner/partner/write_permissions.dart';
import 'package:dshpartner/data/memory/episode_store.dart';
import 'package:dshpartner/data/memory/index_renderer.dart';
import 'package:dshpartner/data/memory/person_table.dart';
import 'package:dshpartner/data/memory/portrait_store.dart';
import 'package:dshpartner/data/memory/portrait_types.dart'
    show kSharedPortraitPersonaKey;
import 'package:dshpartner/data/memory/rollup_store.dart';
import 'package:dshpartner/data/memory/rollup_rebuild.dart'; // rollup 缓存被清后的回填入口（条目 14）。
import 'package:dshpartner/data/memory/rollup_root_migrator.dart';
import 'package:dshpartner/partner/soul_renderer.dart'; // 巩固装配（W2）。
// 会话窗口在进程内的持有者（契约 `04` §4.7.9）：窗口进程内只建一次，
// 两个装配点（轻量层提交、伙伴会话页）共用同一个单例。
import 'package:dshpartner/router/process_model_client.dart'; // 进程级模型通道（W1-2）。
import 'package:dshpartner/router/model_client.dart'
    show RouterModelClient, HttpRouterModelClient;
import 'package:dshpartner/worker/archive_assembly.dart'; // 归档装配（W1-1a）。
import 'package:dshpartner/router/session_registry.dart';
import 'package:dshpartner/router/session_window_session.dart'
    show partnerSessionWindowCache;

import 'package:path/path.dart' as p;

/// 巩固管线当前实际用的模型 id（用量统计用）。
///
/// `ProcessModelClient.cached` 只在配置齐全时非空，且类型是抽象
/// `RouterModelClient`——真实实现 `HttpRouterModelClient` 才带 `modelId`。
/// 拿不到就回空串：`token_usage_daily` 的主键含 `model_id`，空串是合法键
/// （见 `TokenUsageStore` 注释），比编一个假模型名安全。
String _consolidationModelId() {
  final RouterModelClient? cached = ProcessModelClient.cached;
  if (cached is HttpRouterModelClient) return cached.modelId;
  return '';
}

Future<void> stageConsolidation() async {
  try {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return;
    final MemoryStore store = layer.memoryStore;
    final String personaKey = memory_reads.activePersonaKeyOrGlobal(layer);
    final List<String> allPersonas = layer.personaKeys.isNotEmpty
        ? (layer.personaKeys.toSet().toList()..sort())
        : <String>[personaKey];

    // ---- W2/W3 一次性幂等无损净化与压缩块恢复迁移（先于段索引重建与巩固调度执行）----
    // 清理已知单次工程排障污染的 L1 自述段与最新共享画像陈述，解锁存量
    // candidate 并立即重算持久化各伙伴的 L2 self_state.md；同时经独立幂等门
    // `acp_block_recovery_v1` 无损恢复历史上被前台盲编号错折的高层压缩块。
    try {
      final PartnerStateSanitizeReport sanitizeReport =
          await PartnerStateSanitizer(
            store: store,
            personaKeys: allPersonas,
            prefs: SharedPreferencesCache.instance,
            markerFile: File(
              p.join(
                layer.filesDir,
                PartnerPaths.exportsDir,
                'audit',
                'partner_state_sanitizer.marker',
              ),
            ),
            acpCompressionStore: AcpCompressionStore(layer.partnerDatabase),
            acpRecoveryMarkerFile: File(
              p.join(
                layer.filesDir,
                PartnerPaths.exportsDir,
                'audit',
                'acp_block_recovery.marker',
              ),
            ),
            clock: TestableClock.now,
          ).runOnce();
      if (sanitizeReport.recoveredAcpGenerations > 0) {
        for (final String pk in allPersonas) {
          partnerSessionWindowCache.evict(
            PartnerSessionIds.mainConversationFor(pk),
          );
        }
      }
    } catch (error) {
      AppLogger.instance.w(
        '伙伴状态升级净化失败 type=${error.runtimeType}（不阻断启动）',
        tag: LogTag.db,
      );
    }
    // **M3 第一段：三层索引 + 日汇总 + 人物表**（契约 `04`
    // §4.1.3 / §4.4 / §4.6）。
    //
    // **M3B：`rollups.json` 落真应用缓存目录**（契约 `04` §4.2.1：
    // `$APP_CACHE/personas/<persona_key>/rollups.json`）。此前根目录
    // 落在 `filesDir/cache`，换根后旧数据不可见，所以启动期做一次
    // **单向**迁移：旧根整目录搬进新根，旧根不删。
    //
    // 取缓存目录的平台通道留在装配层（数据层零 import `path_provider`）。
    // 取不到时不写任何东西、索引留空，只记稳定原因码。
    final String legacyRollupsRoot = p.join(layer.filesDir, 'cache');
    String? cacheRollupsRoot;
    try {
      final Directory cacheDir = await getApplicationCacheDirectory();
      final String cachePath = cacheDir.path;
      if (cachePath.isNotEmpty) {
        cacheRollupsRoot = cachePath;
      }
    } catch (error) {
      AppLogger.instance.w(
        '应用缓存目录取不到 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
    final RollupRootMigration rollupMigration = await migrateRollupRoot(
      legacyRoot: legacyRollupsRoot,
      targetRoot: cacheRollupsRoot ?? '',
    );
    AppLogger.instance.i(
      'rollups 根迁移 code=${rollupMigration.code.name} moved=${rollupMigration.movedFiles}',
      tag: LogTag.db,
    );
    // 缓存目录不可用时没有可写的 rollup 根：索引留空（契约 `04`
    // §4.5.5「索引渲染失败该段留空并记审计」），日汇总照跑，
    // 只是不落 rollup。
    final bool rollupUsable =
        cacheRollupsRoot != null && rollupMigration.targetUsable;
    final RollupStore? rollups = !rollupUsable
        ? null
        : RollupStore(rollupsRoot: cacheRollupsRoot);
    memory_reads.memoryIndexRenderer = rollups == null
        ? null
        : IndexRenderer(rollupStore: rollups, memoryStore: store);
    memory_reads.personTable = PersonTable(
      partnerDatabase: layer.partnerDatabase,
    );
    // 存量误抽脏数据的一次性温和清理（问题 F）：只撤回闭集精确命中的
    // 行（邮箱域名、「同事/领导」这类泛称），不猜「像不像人名」。
    //
    // 闸放在 SharedPreferences：清理本身幂等（已撤回的行不再进 active
    // 集合），但「幂等」不等于「不用扫」——没有闸就是每次启动全表扫一遍。
    // 读不到 prefs 实例时直接跳过：启动期不该为一个可选清理失败。
    unawaited(
      cleanupObviousBadPersonsOnce(memory_reads.personTable!, personaKey),
    );
    final EpisodeStore dailyStore = EpisodeStore(
      store: store,
      taskDatabase: layer.taskDatabase,
      recordsDatabase: layer.recordsDatabase,
      obsDatabase: AppRuntimeContainer.instance.obsStoreHandle,
      rollupStore: rollups,
    );
    memory_reads.episodeStore = dailyStore;
    // **缓存被清之后把日层索引长回来**（条目 14）：`rollups.json` 落在
    // 应用缓存目录，系统清缓存或换机会把它整份丢掉，而 episode 还在
    // 私有目录里——真源在，索引就该能重建。只在「一天都没有」时重建，
    // 有数据就一个字都不动，不是每次启动都重算。
    if (rollups != null) {
      for (final String pk in allPersonas) {
        try {
          final List<DayRollup> existing = await rollups.days(pk);
          if (existing.isEmpty) {
            final int rebuilt = await rebuildRollups(
              store: store,
              rollups: rollups,
              personaKey: pk,
            );
            if (rebuilt > 0) {
              AppLogger.instance.i(
                'rollups 缓存为空，已从 episode 重建 days=$rebuilt persona=$pk',
                tag: LogTag.db,
              );
            }
          }
        } catch (error) {
          // 回填失败不挡启动：索引照常按空 rollup 渲染，下次再试。
          AppLogger.instance.w(
            'rollups 回填失败 persona=$pk type=${error.runtimeType}',
            tag: LogTag.db,
          );
        }
      }
    }
    // 持久化水位线与对话抽取器（V1.3-W5a：契约 04 §4.7.10 + 03 §3.9.8）。
    final WatermarkKv persistentWatermarkKv = SharedPrefsWatermarkKv();
    final WatermarkStore persistentWatermarks = WatermarkStore(
      kv: persistentWatermarkKv,
    );
    final PartnerSessionHistoryStore partnerHistoryStore =
        PartnerSessionHistoryStore(layer.partnerDatabase);
    final Map<String, ConversationMemoryExtractor> conversationExtractors =
        <String, ConversationMemoryExtractor>{};
    ConversationMemoryExtractor extractorFor(String pk) =>
        conversationExtractors.putIfAbsent(
          pk,
          () => ConversationMemoryExtractor(
            store: store,
            historyStore: partnerHistoryStore,
            watermarks: persistentWatermarks,
            personaKey: pk,
            personTable: memory_reads.personTable,
            clientProvider: () => AppRuntimeContainer
                .instance
                .consolidationAssembly
                ?.generator
                .client,
          ),
        );
    final DailyConsolidationCatchup consolidationCatchup =
        DailyConsolidationCatchup(
          kv: persistentWatermarkKv,
          configReader: AppRuntimeContainer.instance.consolidationConfigReader,
        );
    // 归档装配（W1-1a）：装上后 `RouterService.archiveSink` 非空，「会话达到
    // 轮换阈值」时先触发对话记忆抽取再归档写入。
    installArchiveAssembly(
      store: store,
      partnerDatabase: layer.partnerDatabase,
      personaKeys: layer.personaKeys,
      sessionId: memory_reads.activeMainConversationId(layer),
      sessionIdForPersona: PartnerSessionIds.mainConversationFor,
      beforeArchive: (String pk, DateTime _) =>
          extractorFor(pk).extractPending(),
    );
    // 为所有已装伙伴预写 SOUL / MEMORY / self_state 副本，确保独立伙伴切换即时可用。
    for (final String pk in layer.personaKeys) {
      unawaited(
        memory_reads.rebuildMemoryIndex(
          store: store,
          personaKey: pk,
          renderer: memory_reads.memoryIndexRenderer,
        ),
      );
      unawaited(memory_reads.rebuildSelfState(store: store, personaKey: pk));
      unawaited(
        persistSoulRendered(
          store: store,
          personaKey: pk,
          readAsset: (String path) async {
            try {
              return await rootBundle.loadString(path);
            } catch (_) {
              return null;
            }
          },
        ),
      );
    }

    // ---- 候选提升启动自检（W2-2 第 4 条）----
    //
    // 现状缺口：`candidate` 态此前只有巩固管线的 promote 首步会提升，
    // 而巩固调度要先过抑制时段 / 空闲窗口 / 事件量三道闸，长期不命中的
    // 部署里候选会无限期趴在候选态（不可召回，等于只写不读）。
    //
    // 这里的自检**不是第二套提升逻辑**：调用的就是管线首步同一个
    // [CandidatePromoter]，同一套独立来源计数与同一套文件锁写回；
    // 幂等（第二次跑 promoted 恒为 0），所以每次启动跑一遍只花一次
    // 目录枚举。判据是**盘上状态**而不是版本号，故不加版本门、不建
    // 迁移表——记忆对象是盘上 markdown，没有需要事务化的库结构。
    //
    // 逐人跑、逐人兜：一个伙伴的候选坏了不该拦住其他伙伴，更不该
    // 拦住启动首帧（unawaited + 内部 catch 记稳定码）。
    for (final String pk in layer.personaKeys) {
      unawaited(() async {
        try {
          final CandidatePromotionResult result = await CandidatePromoter(
            store: store,
          ).promote(pk);
          if (result.promoted > 0 || result.failed > 0) {
            AppLogger.instance.i(
              '候选提升完成 persona=$pk promoted=${result.promoted} '
              'failed=${result.failed} skipped=${result.skipped}',
              tag: LogTag.db,
            );
          }
        } catch (error) {
          AppLogger.instance.w(
            '候选提升失败 persona=$pk type=${error.runtimeType}'
            '（不阻断启动与下一轮）',
            tag: LogTag.db,
          );
        }
      }());
    }
    final NarrativeSectionIndex sectionIndex =
        await rebuildSectionIndexForPersonas(
          store: store,
          personaKeys: allPersonas,
        );
    // **模型通道只建一次**（W1-2）：`ProcessModelClient.ensure` 只在
    // 首次读一次壳侧配置（`RouterSettings`）并建 client，之后返回同一
    // 实例；配置不全返回 null 并记稳定码 `model-client-unavailable`。
    // L1 候选生成与 L4 画像生成共用一个 client——它们同属巩固管线。
    final RouterModelClient? baseConsolidationModelClient =
        await ProcessModelClient.ensure(
          RouterSettings(secrets: KeystoreSecretStore()),
        );
    RouterModelClient? consolidationModelClient = baseConsolidationModelClient;
    if (baseConsolidationModelClient != null) {
      // `layer.partnerDatabase` 是非空 `PartnerDatabase`（无空值形态），
      // 原稿的空判断是死代码（analyze: unnecessary_null_comparison）。
      final db = layer.partnerDatabase;
      consolidationModelClient = MeteredModelClient(
        inner: baseConsolidationModelClient,
        store: TokenUsageStore(db),
        caller: TokenUsageCaller.consolidation,
        resolveModelId: _consolidationModelId,
      );
    }
    // **跨伙伴共享 L4 画像两大件**（契约 `05` §5.3/§5.4，`03` §3.8.1）：
    // 落盘于共享目录 `user/portrait/<YYYY-MM-DD>.md`，每日仅从全伙伴
    // active L3 原始证据池单次提炼，不再因切换活跃人格触发假阻断。
    final String sharedPortraitKey = store.hasSharedUserRoot
        ? kSharedPortraitPersonaKey
        : personaKey;
    final File portraitAuditFile = File(
      p.join(
        layer.filesDir,
        PartnerPaths.exportsDir,
        'audit',
        sharedPortraitKey,
        'portrait_audit.jsonl',
      ),
    );
    final PortraitStore portraitStore = PortraitStore(
      personaKey: sharedPortraitKey,
      store: store,
      audit: FilePortraitAuditSink(file: portraitAuditFile),
    );
    // 批 G13（D127）：`debugForceNoModelChannel` 只在调试构建生效（assert
    // 门，release 恒假）。**只断画像阶段**——下面的 `modelClient:` 仍拿同一个
    // client，L1 候选生成与整轮巩固照跑，只是画像落 `no-model-channel`。
    final PortraitGenerator portraitGenerator = PortraitGenerator(
      personaKey: sharedPortraitKey,
      client: debugForceNoModelChannel ? null : consolidationModelClient,
    );
    AppRuntimeContainer.instance.consolidationAssembly =
        buildConsolidationAssembly(
          memoryStore: store,
          sectionIndex: sectionIndex,
          configReader: AppRuntimeContainer.instance.consolidationConfigReader,
          modelClient: consolidationModelClient,
          watermarkStore: persistentWatermarks,
          portraitStore: portraitStore,
          portraitGenerator: portraitGenerator,
          portraitPersonaKeys: allPersonas,
          // 人物表（条目 9）：身份一致性校验要查用户真名，
          // 不能只认 L0 正文里那句可能是昵称的名字。
          personTable: memory_reads.personTable,
          auditFile: File(
            p.join(
              layer.filesDir,
              PartnerPaths.exportsDir,
              'audit',
              personaKey,
              'consolidation_audit.jsonl',
            ),
          ),
          // 事件型 episode（W1-1a2）：把任务完成/观察段/触达回应补写成
          // 心智对象，否则证据源只能看到「预先存在的对象」——真实使用里
          // 那些几乎为零，巩固仍然空转。
          eventEpisodeSource: EventEpisodeSource(
            store: store,
            taskDatabase: layer.taskDatabase,
            partnerDatabase: layer.partnerDatabase,
            obsDatabase: AppRuntimeContainer.instance.obsStoreHandle,
            // D39：episode 落盘后把其中被提到的人写进 `person_relations`
            // （契约 `04` §4.6.6）。不传这张表就只剩读链。
            personTable: memory_reads.personTable,
          ),
          beforeCollect: (String pk) => extractorFor(pk).extractPending(),
          // **三库给齐即自动接上「落库侧活动读取器」**（2026-11-08，
          // 链 2 / A4-03 的收尾）。
          //
          // 背景：巩固闸原先恒拒，根因是每个 tick 把 `lastActivityAt`
          // 写成 `clock.now()`（空闲恒 0 < 180 分钟）。修法分两路：
          // - **内存钟**（`PartnerActivityClock`）：进程内已生效，
          //   解决「同一次运行里闸恒拒」；
          // - **落库侧**（`buildLastActivityReader`）：查
          //   `tasks` / `records_v2` / `partner_sessions` 三张已有表，
          //   解决「进程重启后仍按库里真实时间判定」。
          //
          // 第二路必须在这里注入三库——`buildConsolidationAssembly`
          // 的设计是「三库给齐就自动建 reader，缺一就不建」（缺库时
          // 退回内存钟，不猜）。**不新建表**：最后活动时间是派生量，
          // 建表就是造第二真源。
          taskDatabase: layer.taskDatabase,
          recordsDatabase: layer.recordsDatabase,
          partnerDatabase: layer.partnerDatabase,
          // 净差观察点②「巩固开始前」（G6-3）：装配层持观察器，
          // 巩固真跑的那一轮由 runConsolidationOnce 采一次基线。
          netDiffObserver: buildNetDiffObserver(
            memoryStore: store,
            partnerDatabase: layer.partnerDatabase,
          ),
        );
    AppLogger.instance.i(
      '巩固装配就绪 personas=${allPersonas.join(',')} '
      'generator=${AppRuntimeContainer.instance.consolidationAssembly!.generator.canGenerate ? 'model' : 'none'} '
      'interval=${kConsolidationInterval.inMinutes}m',
      tag: LogTag.router,
    );
    // ---- 记忆巡检与同日幂等备份实例装配（不自建独立日界定时器，统一由日结协调器调度）----
    MemoryInspectorScheduler? inspectorScheduler;
    try {
      final Directory personaDir = Directory(
        p.join(layer.filesDir, PartnerPaths.personasDir, personaKey),
      );
      final MemoryInspector inspector = MemoryInspector(
        personaKey: personaKey,
        store: store,
        personaDir: personaDir,
        personTable: memory_reads.personTable!,
        portraitStore: portraitStore,
        backfill: InspectorPortraitBackfill(
          personaKey: personaKey,
          store: store,
          portraitStore: portraitStore,
          generator: portraitGenerator,
        ),
        contextProvider: () => inspectorContext(
          layer: layer,
          store: store,
          personaKey: personaKey,
          personaDir: personaDir,
        ),
      );
      final InspectorRecordStore inspectorRecords = InspectorRecordStore(
        exportsRoot: Directory(p.join(layer.filesDir, PartnerPaths.exportsDir)),
      );
      inspectorScheduler = MemoryInspectorScheduler(
        inspector: inspector,
        records: inspectorRecords,
        personaKey: personaKey,
        startBoundaryTimer: false,
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.w(
            '记忆巡检一轮失败 type=${error.runtimeType}（不阻断启动与下一轮）',
            tag: LogTag.db,
          );
        },
      );
      EditionPorts.owner?.setInspectorProbe(
        (String command, String? scope) => probes.inspectorProbeReading(
          scheduler: inspectorScheduler!,
          records: inspectorRecords,
          personaKey: personaKey,
          command: command,
          scope: scope,
        ),
      );
      AppLogger.instance.i(
        '记忆巡检就绪 persona=$personaKey backfill=carry mode=day_close_coordinator',
        tag: LogTag.db,
      );
    } catch (error) {
      AppLogger.instance.w(
        '记忆巡检装配失败 type=${error.runtimeType}（本轮不跑巡检）',
        tag: LogTag.db,
      );
    }
    await BackupScheduler.ensureStarted(
      layer: layer,
      startBoundaryTimer: false,
      runImmediately: false,
    );

    // ---- 全应用唯一单串行日结协调器（§5.1）----
    // 废除旧 30 分钟周期轮询与 3 个并行 DayBoundaryTimer，统一由单协调器驱动。
    for (final ConsolidationScheduleHandle handle
        in consolidation_bootstrap.consolidationScheduleHandles.values) {
      handle.stop();
    }
    consolidation_bootstrap.consolidationScheduleHandles.clear();
    AppRuntimeContainer.instance.dayCloseCoordinator?.dispose();
    final DayClosePipelineCoordinator coordinator = DayClosePipelineCoordinator(
      personaKeys: allPersonas,
      clock: TestableClock.now,
      checkpointKv: persistentWatermarkKv,
      extractPendingBatch:
          (String pk, {required DateTime beforeExclusive}) async {
            final ConversationExtractReport report = await extractorFor(
              pk,
            ).extractPending(beforeExclusive: beforeExclusive);
            return DayCloseExtractStepResult(
              scannedTurns: report.scannedTurns,
              reason: report.reason,
            );
          },
      promoteCandidates: (String pk) async {
        await CandidatePromoter(store: store).promote(pk);
      },
      runDailyRollup: (String pk, {required DateTime triggeredAt}) async {
        await memory_reads.runDailyRollupOnce(
          dailyStore: dailyStore,
          indexRenderer: memory_reads.memoryIndexRenderer,
          personaKey: pk,
          triggeredAt: triggeredAt,
        );
      },
      runPersonaConsolidation: (String pk) async {
        final ConsolidationAssembly? assembly =
            AppRuntimeContainer.instance.consolidationAssembly;
        if (assembly == null) return false;
        final ConsolidationRunResult? result = await runConsolidationOnce(
          assembly: assembly,
          personaKey: pk,
          runPortrait: false,
        );
        return isConsolidationDayProduced(result);
      },
      rebuildSelfState: (String pk) async {
        await memory_reads.rebuildSelfState(store: store, personaKey: pk);
      },
      rebuildMemoryIndex: (String pk) async {
        await memory_reads.rebuildMemoryIndex(
          store: store,
          personaKey: pk,
          renderer: memory_reads.memoryIndexRenderer,
        );
      },
      runSharedPortrait:
          ({
            required List<String> personaKeys,
            required DateTime targetDay,
          }) async {
            final ConsolidationAssembly? assembly =
                AppRuntimeContainer.instance.consolidationAssembly;
            if (assembly == null) {
              throw StateError('shared_portrait_unavailable');
            }
            final result = await assembly.runSharedPortraitOnce(
              personaKeys: personaKeys,
              targetDay: targetDay,
            );
            if (!isSharedPortraitStageSettled(result)) {
              final String code =
                  result?.failureCode ??
                  (result?.reason.isNotEmpty == true
                      ? result!.reason
                      : 'unavailable');
              throw StateError('shared_portrait_$code');
            }
          },
      runCatchupForPersona:
          ({
            required String personaKey,
            required DateTime now,
            required Future<bool> Function(
              DateTime boundary, {
              required int catchUpIndex,
            })
            runDay,
          }) => consolidationCatchup.runCatchup(
            personaKey: personaKey,
            now: now,
            runDay: runDay,
          ),
      markDayCompleted: (String pk, DateTime boundary) =>
          consolidationCatchup.markDayCompleted(pk, boundary),
      runInspector: inspectorScheduler == null
          ? null
          : (DateTime now) async {
              await inspectorScheduler!.runForBoundary(now);
            },
      runBackupIfMissing: (DateTime now) async {
        await BackupScheduler.shared?.runIfMissingForDay(now: now);
      },
      onMorningCatchupLanded: (String todayKey) async {
        final IndexRenderer? renderer = memory_reads.memoryIndexRenderer;
        if (renderer != null) {
          for (final String pk in allPersonas) {
            await renderer.warm(pk);
            renderer.invalidateFrozenCaches(pk);
          }
        }
        partnerSessionWindowCache.silentHotRefreshAllForDay(todayKey);
      },
    );
    AppRuntimeContainer.instance.dayCloseCoordinator = coordinator;
    consolidation_bootstrap.installConsolidationResumeCatchup(
      onResumed: () => coordinator.onAppResumed(),
      clock: TestableClock.now,
    );
    coordinator.start();
  } catch (error) {
    AppLogger.instance.w(
      '巩固装配失败 type=${error.runtimeType}',
      tag: LogTag.router,
    );
  }
}

/// 存量误抽人物的清理闸键（SharedPreferences）。
///
/// 语义是「这台设备上这一次清理已经跑过」，不是「以后永远不跑」：用户清数据
/// 会连带清掉它，下一次启动自然会再扫一遍——那正是想要的。
///
/// **为什么一个全局键就够，不需要按人格分开**：人物表是用户共享域
/// （[PersonTable.sharedUserScope] 默认 true，契约 `04` §4.6：客观人物事实跨
/// 伙伴共享，personaKey 只作来源归属）。清理扫的是整张表的 active 行，不按人格
/// 切分——第一人格那次启动已经把所有人格的脏行清完，再按人格各跑一遍纯属重复
/// 全表扫。
const String kPersonCleanupDoneKey = 'w2_person_cleanup_done';

/// 一次性撤回历史误抽的人物行（问题 F 的存量部分）。
///
/// 三层保护，缺一不可：
/// 1. 闸：跑过就跳过，否则每次启动全表扫一遍（清理幂等，但扫描不免费）；
/// 2. 闭集：只撤回 [kObviousBadPersonNames] 里的精确名字，不做模糊匹配——
///    「像不像人名」没有可靠阈值，猜错就是把真实的人删掉；
/// 3. 不阻塞、不抛：清理是启动期可选动作，失败只记类型，下次启动再试。
///
/// 成功才置位闸：中途失败（比如库被别的进程锁着）不置位，下次还能补上。
Future<void> cleanupObviousBadPersonsOnce(
  PersonTable table,
  String personaKey,
) async {
  final SharedPreferences? prefs = SharedPreferencesCache.instance;
  if (prefs == null) {
    // 启动链还没预热 prefs：跳过而不是抛。少清一次不致命，把启动打断才是。
    AppLogger.instance.w('人物脏数据清理跳过 reason=prefs-unavailable', tag: LogTag.db);
    return;
  }
  if (prefs.getBool(kPersonCleanupDoneKey) ?? false) return;
  try {
    final int retracted = await table.retractObviousBadRows(personaKey);
    await prefs.setBool(kPersonCleanupDoneKey, true);
    AppLogger.instance.i('人物脏数据清理完成 count=$retracted', tag: LogTag.db);
  } catch (error) {
    // 不置位闸：失败下次再试。只记类型，名字与正文都不进日志。
    AppLogger.instance.w('人物脏数据清理失败 type=${error.runtimeType}', tag: LogTag.db);
  }
}
