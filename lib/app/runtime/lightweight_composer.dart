/// 轻量层上行的消费者接线（W5-1 第 3 笔 3b 从 lib/main.dart 下沉）。
///
/// 本文件只承载「把桥接的上行事件接到谁身上」这件事：轻量层提交、请求展开完整
/// 对话、锁屏卡动作三条订阅。展开触发（wireComposerExpandTrigger 那四行）与
/// 历史回填与展开触发已在 3f1 下沉到本文件，main.dart 只保留必要的调用点。
///
/// **不许两处各自订阅同一条流**：main.dart 的 _wireLightweightLinks 调本文件的
/// wireLightweightLinks，只在这里注册一次。
library;

import 'dart:async';

import '../../app/bootstrap.dart' as boot;
import '../../business/reminder_schedule.dart';
import '../../core/logging/app_logger.dart';
import '../../core/partner/session_entry_projection.dart';
import '../../data/partner_data_layer.dart';
import '../../present/bridge_impl.dart' show MethodChannelPresentBridge;
import '../../present/bridge_protocol.dart'
    show
        ComposerRestoreMessage,
        ComposerSubmitReport,
        ExpandFullRequest,
        WakeActionReport;
import '../../present/composer_expand_trigger.dart';
import '../../present/routine_scheduler.dart';
import '../../router/session_window_session.dart';
import '../../services/reminder/reminder_service.dart';

import './app_runtime_container.dart';
import './home_shell_drafts.dart' as home_shell_drafts;
import './lightweight_runner.dart' as lightweight_runner;
import './memory_reads.dart' as memory_reads;

/// 轻量层提交的落点由 main.dart 注入（真体在 lightweight_runner.dart）。
typedef LightweightSubmitHandler = Future<void> Function(String text);

/// 承诺到点补投的落点由 main.dart 注入（实现仍在 main.dart）。
typedef DuePromiseOfferer = Future<void> Function(String action);

/// 锁屏「稍后」沿用原任务号；批量提醒沿用 0 号槽，不虚构任务。
/// 兼容早期 `task:<id>`，无法归属的旧广播不向任意任务排闹钟。
int? lockScreenSnoozeTaskId(String occurrenceId) {
  final String key = occurrenceId.trim();
  if (ReminderSlot.isLedgerKey(key)) {
    return ReminderSlot.taskIdOfKey(key) ?? 0;
  }
  final Match? legacy = RegExp(r'^task:(\d+)(?:$|[:@])').firstMatch(key);
  if (legacy == null) return null;
  return int.tryParse(legacy.group(1)!);
}

/// 把轻量层的三条上行链路接上消费者（`07` §7.3.2、§7.3.4、§7.8.6）。
///
/// ## 不接会怎样
///
/// 三条链在协议层、在 Kotlin 侧都是完整的，唯独 Dart 侧没有 `.listen`：
///
/// - 用户在原生轻量层打字并按发送 → `onComposerSubmit` 到达 Dart →
///   `_composerSubmits.add(...)` → **没有听众，消息蒸发**。
///   界面上的观感是「气泡上屏了，伙伴永远不回」。
/// - 用户点「展开完整对话」→ `onRequestExpandFull` 到达 Dart →
///   **switch 里连 case 都没有** → 按钮像坏了一样。
/// - 锁屏卡上回话 / 例行任务到点 / 承诺到点 → `onWakeActionRequest` 到达 Dart →
///   除了原生层画个气泡，没有任何去向。
///
/// 提交与补投两个回调由调用方注入：提交真体已下沉到 lightweight_runner.dart，
/// 这一层只负责把上行流接到消费者身上。
void wireLightweightLinks(
  MethodChannelPresentBridge bridge, {
  required LightweightSubmitHandler onSubmit,
  required DuePromiseOfferer onOfferDuePromises,
}) {
  // 轻量层提交 → 走与完整页同一条对话链。
  //
  // 注意：这里**不落库也不复述**，只把文字交给 Router。
  // 轻量层自己已经在原生侧画了用户气泡（`PartnerComposer.addMessage`），
  // 再回灌一次会在屏幕上出现两条一样的话。
  bridge.composerSubmits.listen((ComposerSubmitReport report) {
    final String text = report.text.trim();
    if (text.isEmpty) return;
    AppLogger.instance.i(
      '轻量层提交 len=${text.length}',
      tag: LogTag.router,
    );
    unawaited(onSubmit(text));
  });

  bridge.expandFullRequests.listen((ExpandFullRequest request) {
    AppLogger.instance.i(
      '请求展开完整对话 draftLen=${request.draft.length}',
      tag: LogTag.ui,
    );
    home_shell_drafts.openFullConversationFromNative(request.draft);
  });

  // ---- 锁屏卡的动作（W3-3 第 4 条；`07` §7.8.6）----
  //
  // **修前这条链在 Dart 侧是断的**：Kotlin 一直在发 `onWakeActionRequest`，
  // switch 里只有一行「上行未接线」日志。于是三件事同时不成立：
  //
  // 1. 用户在锁屏卡上回了一句话，那句话除了原生层画了个气泡之外没有任何去向；
  // 2. 例行任务排的唤醒到点之后，**没有任何东西会让它真跑**——「到点该跑」的
  //    触发源就是这里；
  // 3. 「十分钟后叫你」到点之后点「展开」，也只是把卡片收起来。
  //
  // 分流按 `occurrenceId` 前缀做（排程时定死的格式，见 `WakeScheduler.wakeId`
  // 与 `RoutineAssembly` 的 `routine:<id>`）：不在本层猜，也不新增第二套判据。
  bridge.onTaskSnooze = (WakeActionReport report, String title, String? limit) async {
    final taskId = lockScreenSnoozeTaskId(report.occurrenceId);
    final reminders = ReminderService.instance;
    if (taskId == null || reminders == null) return false;
    final int minutes = (int.tryParse(report.payload.trim()) ?? 10).clamp(1, 180);
    try {
      final result = await reminders.scheduleSnooze(
        taskId: taskId,
        occurrenceId: report.occurrenceId.trim(),
        title: title.trim().isEmpty ? '待办提醒' : title,
        previewTier: limit,
        delay: Duration(minutes: minutes),
      );
      return result == 'ok';
    } catch (error) {
      AppLogger.instance.w(
        '锁屏延后失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return false;
    }
  };
  bridge.wakeActions.listen((WakeActionReport report) {
    // 整段吞异常：这条链的失败不能让轻量层通道回调抛出去（那会把后续事件一起带走）。
    try {
      final String id = report.occurrenceId;
      if (id.startsWith('routine:')) {
        // 例行任务到点：让调度器跑一拍。**不直接 runNow**——到点是否该跑、
        // 停用与退避的过滤都在调度器里，绕过它就等于第二套判据。
        final String? personaKey = memory_reads.resolveActivePersonaKey(
          AppRuntimeContainer.instance.partnerDataLayer,
        );
        final RoutineScheduler? scheduler = personaKey == null
            ? null
            : RoutineScheduler.forPersona(personaKey);
        if (scheduler == null) {
          AppLogger.instance.i(
            '锁屏动作无调度器 action=${report.action}',
            tag: LogTag.router,
          );
          return;
        }
        unawaited(scheduler.tick());
        return;
      }
      if (id.startsWith('wake:')) {
        // 承诺到点：把未兑现的承诺投进收件箱，由 Router 决定怎么开口。
        unawaited(onOfferDuePromises(report.action));
        return;
      }
      // snooze 由上方单次回执处理，不能在此重复排程。
      if (report.action == 'dismiss') {
        return;
      }
      AppLogger.instance.i(
        '锁屏动作待接线 action=${report.action} idLen=${id.length}',
        tag: LogTag.router,
      );
    } catch (error) {
      AppLogger.instance.w(
        '锁屏动作处理失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
  });

  // ---- 路线 B：原生侧触发统一快聊（外应用透明窗 / 本应用内毛玻璃遮罩）----
  final bool? pendingQuickChat = bridge.takePendingOpenQuickChatExternal();
  if (pendingQuickChat != null) {
    AppRuntimeContainer.instance.openQuickChat(external: pendingQuickChat);
  }
  bridge.openQuickChatRequests.listen((bool external) {
    AppRuntimeContainer.instance.openQuickChat(external: external);
  });
  bridge.quickChatClosedEvents.listen((_) {
    AppRuntimeContainer.instance.closeQuickChat();
  });

  // ---- 重新唤起轻量层：回填历史（BLK-1 判据①）----
  //
  // 接线本体在 lib/present/composer_expand_trigger.dart（顺序与去重由它保证），
  // 这里只把生产用的桥接流和回填函数接上。回填真体在本文件下方。
  wireComposerExpandTrigger(
    expands: bridge.composerExpands,
    epochOf: () => bridge.composerExpandEpoch,
    onExpand: () => unawaited(_restoreLightweightComposerHistory()),
  );
}

/// 从会话窗口回填轻量层消息区（BLK-1 判据①）。
///
/// 状态只读 AppRuntimeContainer.instance 这一份真源；窗口取进程级单例，不在本层重建。
Future<void> restoreLightweightComposerHistory() async {
  try {
    final MethodChannelPresentBridge? presentBridge = boot.presentBridge;
    final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) {
      AppLogger.instance.w(
        'lightweight-restore-skipped reason=no-data-layer',
        tag: LogTag.router,
      );
      return;
    }
    final PartnerSessionWindowSession session = await partnerSessionWindowCache
        .acquire(
          db: layer.partnerDatabase,
          sessionId: memory_reads.activeMainConversationId(layer),
        );
    // 行内表情不再设独立闭集，与席位/悬浮窗共用同一集合：出图只取决于
    // 当前 LoadedPack 能否解析出路径（语义池 → ActionPath.resolveSemanticPath
    // / ActionPath.of / manifest.emotionAssets 直查）。
    // 本处只有 LoadedPack（presenceCoordinator.pack），拿不到显示模型
    // PartnerPackManifest（唯一构造点在完整对话页，禁改），故 partnerEmotionIds
    // 的 pack 参数传 null；显示模型侧键集只影响投影时裸标记是否进 segments，
    // 而 toComposerRestoreMessages 丢片段、按原文重编码，故可观测口径一致。
    // 基础表情键集不是行内判据；拿不到包时这一调用处仍按空集合保留裸标记。
    final loadedPack = AppRuntimeContainer.instance.presenceCoordinator?.pack;
    final Set<String> emotionIds = loadedPack == null
        ? const <String>{}
        : partnerEmotionIds(loadedPack: loadedPack, pack: null);
    final List<SessionProjectedMessage> messages = projectSessionEntries(
      session.window.entries,
      emotionIds: emotionIds,
    );
    final List<ComposerRestoreMessage> payload = toComposerRestoreMessages(
      messages,
      pack: AppRuntimeContainer.instance.presenceCoordinator?.pack,
    );
    // **必须看返回值**（BLK-1 可证伪性缺口）：`Future<void>` 时代这里
    // 无条件打「回填 messages=N」，而 Kotlin 回 `{ok:false, code:'no-surface'}`
    // 时 Dart 侧完全不知情——日志说回填了，屏上其实是空的，任何判据都
    // 无法证伪。现在只有原生真的替换了消息区才记成功。
    //
    // **空历史也是成功**：0 条 = 一次成功的清空（清零残留气泡是有语义的
    // 操作），ok=true 时照打 messages=0。
    final bool applied =
        await presentBridge?.restoreComposerMessages(payload) ?? false;
    if (!applied) {
      // 稳定 reason 供设备取证 grep：原生没换 → 屏幕可能仍是旧气泡或空白。
      // 只记条数与 reason，不记正文（`09` 证据纪律）。
      AppLogger.instance.w(
        'lightweight-restore-rejected messages=${payload.length}',
        tag: LogTag.router,
      );
      return;
    }
    // 只记条数不记正文（`09` 证据纪律）。
    AppLogger.instance.i(
      '轻量层历史回填 messages=${payload.length}',
      tag: LogTag.router,
    );
    final String activePersonaKey = memory_reads.activePersonaKeyOrGlobal(layer);
    await lightweight_runner.syncLightweightConfirmSummary(
      layer,
      personaKey: activePersonaKey,
      sessionId: memory_reads.activeMainConversationId(layer),
    );
  } catch (error) {
    AppLogger.instance.w(
      'lightweight-restore-failed type=${error.runtimeType}',
      tag: LogTag.router,
    );
  }
}

/// 源码级测试逐字钉着旧名字；公开函数承载真体，这里只保留最小别名。
Future<void> _restoreLightweightComposerHistory() async =>
    restoreLightweightComposerHistory();
