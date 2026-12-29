/// 提醒服务（契约 `12` §12.4.1 三路入口；验收 T4/T6）。
///
/// ## 这一层存在的唯一理由：把「账本活过重启」接上
///
/// `OccurrenceLedger` 是纯内存的（好测试），`ReminderOccurrenceStore` 是落库的，
/// 而 `ReminderCoordinator` 只认账本。三者之间缺的就是本文件：
///
/// ```
/// 读库（窗口内全部行）→ ledger.hydrate() → recompute → 落库 → 排物理闹钟
/// ```
///
/// **漏掉 `hydrate` 的后果**：进程重启后内存账本是空的，`recompute` 算不出
/// 「旧有新无」的键，于是旧槽永远清不掉 → 同一触发点在系统里堆两条闹钟。
/// 这个缺陷不会报错，只会让用户在某个早晨被叫两次。
///
/// ## 三路入口（§12.4.1 幂等纪律的原文枚举）
///
/// `RecomputeEntry` 的闭集就是那三路：冷启动、改设置、改任务。
/// 三路都走 [recompute]，因此「只有两路先清旧槽」这类缺陷在结构上不可能出现。
library;

import 'dart:async';

import '../../business/reminder_coordinator.dart';
import '../../business/reminder_plan_identity.dart';
import '../../business/reminder_occurrence.dart';
import '../../business/task_time.dart';
import '../../business/reminder_schedule.dart'
    show DeliveryDisposition, ReminderSlot;
import '../../core/logging/app_logger.dart';
import '../../data/db/reminder_occurrence_store.dart';
import '../../data/db/databases.dart';
import '../../data/db/task_tables_v2.dart';
import '../../data/partner_data_layer.dart';
import '../../present/attention_turn_trigger.dart';
import '../../present/bridge_protocol.dart';
import '../../present/lock_screen_redactor.dart';
import '../../present/bubble_action_normalizer.dart';
import '../../router/attention_inbox.dart';
import '../../router/event_batch.dart' show AttentionKind;
import 'reminder_alarm_channel.dart';
import 'snooze_recovery.dart';
import 'snooze_source_guard.dart';

part 'reminder_service_snooze.dart';
part 'reminder_physical_schedule_check.dart';

/// 同一扇悬浮窗正被使用，系统通知也被关闭；这一实例只临时等当前卡收起。
class ReminderSurfaceBusy implements Exception {
  const ReminderSurfaceBusy(this.interactions);
  final Stream<Object?> interactions;
}

/// 提醒服务的运行态（一次重算的结果摘要，供设置页/诊断显示）。
class ReminderServiceState {
  const ReminderServiceState({
    this.lastEntry,
    this.lastScheduled = 0,
    this.lastCancelled = 0,
    this.lastSkipped = const <String, int>{},
    this.lastError,
    this.cancelErrors = const <String, String>{},
    this.alreadyAbsent = 0,
    this.lastRunAt,
  });

  final RecomputeEntry? lastEntry;
  final int lastScheduled;
  final int lastCancelled;
  final Map<String, int> lastSkipped;
  final String? lastError;
  final Map<String, String> cancelErrors;
  final int alreadyAbsent;
  final DateTime? lastRunAt;

  bool get everRan => lastEntry != null;

  Map<String, Object?> toJson() => <String, Object?>{
    if (lastEntry != null) 'entry': lastEntry!.wire,
    'scheduled': lastScheduled,
    'cancelled': lastCancelled,
    'skipped': lastSkipped,
    if (lastError != null) 'error': lastError,
    if (cancelErrors.isNotEmpty) 'cancelErrors': cancelErrors,
    if (alreadyAbsent > 0) 'alreadyAbsent': alreadyAbsent,
    if (lastRunAt != null) 'ranAt': lastRunAt!.toIso8601String(),
  };
}

/// 提醒服务（**生产唯一入口**）。
class ReminderService {
  ReminderService({
    required this.store,
    required this.personaKey,
    required this.ledger,
    required this.coordinator,
    this.lookback = const Duration(days: 2),
    this.lookahead = const Duration(days: 30),
    this.fallbackDelay = const Duration(seconds: 5),
    this.onFallbackBubble,
  });

  /// 从数据层装配一套**完整可用**的提醒服务（生产构造配方）。
  ///
  /// ## 这个工厂为什么存在（2026-11-08 审核发现）
  ///
  /// 实测 `grep -n "ReminderService(" lib/` **零命中**：本类此前从未被生产构造过。
  /// 连带后果是 `ReminderCoordinator.recomputeAndApply`（**唯一会真的排物理闹钟
  /// 的方法**）在 `lib/` 内也没有生产调用点——生产只走 `ReminderPortImpl` 的
  /// `recompute`（只算不排）。于是 S4 的「插一条带 `planned_start` 的任务 →
  /// 等闹钟触发」**永远不会触发**。
  ///
  /// 本工厂把「四个依赖怎么拼」这件容易拼错的事收在一处，让接线剩下的只是
  /// **一个调用点**（见 [assemblyNote]）。它**不是**接线本身：
  /// 工厂没人调，闹钟照样不会排。
  ///
  /// ## 一条不能拼错的约束
  ///
  /// [coordinator] 的 `ledger` **必须**就是本对象的 [ledger]：
  /// `_hydrate` 灌的是本对象的账本，而 `recomputeAndApply` 读的是编排器那个。
  /// 两个不同实例的表现是「账本永远灌不进去」→ 旧槽清不掉 → 用户被叫两次
  /// （见文件头）。所以这里**在工厂内部建账本并同时交给两边**，
  /// 不接受调用方各传一个。
  ///
  /// [sink] 可注入：生产缺省是 [MethodChannelReminderAlarmSink]（真通道），
  /// 单测传 `RecordingReminderAlarmSink`。**不给 null 兜底假实现**——
  /// 那会让「没接通道」在测试里看起来像成功。
  factory ReminderService.forDataLayer({
    required PartnerDataLayer layer,
    ReminderAlarmSink? sink,
    required String personaKey,
    ReminderDefaultsReader? defaultsReader,
    LogicalDaySettingsReader? logicalDayReader,
    Duration lookback = const Duration(days: 2),
    Duration lookahead = const Duration(days: 30),
    Duration fallbackDelay = const Duration(seconds: 5),
    Future<void> Function(EnhancedBubblePayload payload)? onFallbackBubble,
  }) {
    // **账本只建一次**，两边共用（见上面「一条不能拼错的约束」）。
    final OccurrenceLedger ledger = OccurrenceLedger();
    return ReminderService(
      personaKey: personaKey,
      store: ReminderOccurrenceStore(database: layer.partnerDatabase),
      ledger: ledger,
      coordinator: ReminderCoordinator(
        taskDatabase: layer.taskDatabase,
        ledger: ledger,
        // 缺省读者是「如实返回契约缺省值」的两个空实现：读不到用户设置时
        // 按准点 + 09:00 批量（`ReminderDefaults.standard`），**不猜**。
        defaultsReader: defaultsReader ?? const AbsentReminderDefaultsReader(),
        logicalDayReader:
            logicalDayReader ?? const AbsentLogicalDaySettingsReader(),
        sink: sink ?? MethodChannelReminderAlarmSink(),
        personaKey: personaKey,
      ),
      lookback: lookback,
      lookahead: lookahead,
      fallbackDelay: fallbackDelay,
      onFallbackBubble: onFallbackBubble,
    );
  }

  /// 进程级单例（**只允许 `main` 写**）。
  ///
  /// ## 为什么需要它
  ///
  /// 提醒的触发点有两处，位置差得很远：
  /// - 冷启动重排：`main.dart` 的启动闭包（每进程一次）；
  /// - 任务写成功后重排：`ui/partner_write_flow.dart`（每次确认卡提交）。
  ///
  /// 后者拿不到前者的局部变量。而**账本必须全局唯一**（见
  /// [forDataLayer] 的「一条不能拼错的约束」），所以不能各建一个实例——
  /// 两个账本会让旧槽清不掉、用户被叫两次。
  ///
  /// 因此：`main` 建好后赋给 [instance]，写入侧只读它。**读不到就什么都不做**
  /// （提醒是派生能力，不是写入的前提）。
  static ReminderService? instance;

  /// 接线还差什么（**如实记录，不假装已接**）。
  ///
  /// 本工厂存在之后，让 S4 真的成立只剩三步，且**三步都不在** W2b 任务的
  /// 路径白名单内（白名单只含 `services/reminder/`、`business/reminder_coordinator.dart`、
  /// `ui/partner_conversation_page.dart`）：
  ///
  /// 1. 在启动路径（`lib/main.dart` 的启动闭包）建一次：
  ///    `final ReminderService reminders = ReminderService.forDataLayer(layer: layer);`
  ///    —— 必须**每进程一份**：两份账本 = 同一触发点排两条闹钟。
  /// 2. 数据层就绪后立刻 `onColdStart(now: DateTime.now())`（三路入口之一）。
  /// 3. 任务写**成功之后**调 `onTaskChanged(now: DateTime.now())`。
  ///    位置必须是写链返回 ok 之后，**不能在写事务里**：事务里排闹钟会在回滚时
  ///    留下一条没有账本行的系统闹钟，冷启动重算查不到它 → 用户被叫两次。
  ///
  /// 候选落点（第 3 步）与它们的障碍：
  ///
  /// | 候选 | 障碍 |
  /// |---|---|
  /// | `business/task_repository.dart` 写成功后 | 不在白名单；且仓储不持有 sink / partner 库 |
  /// | `business/task_ui/.../task_sheet.dart` | 不在白名单；表单层刻意不隐式触发（见该文件 `_TaskSheetState`） |
  /// | `router/router_assembler.dart` | 不在白名单；**每会话重建**一套，会重复排 |
  /// | `present/outreach_dispatcher.dart` | 已有自己的唤醒链（`wake_scheduler`），混进来会两条链各排一次 |
  ///
  /// **不得**把 `recomputeAndApply` 挂到 `ReminderCoordinator.recompute` 上：
  /// 那条路径的调用方是 `ReminderPortImpl.planOccurrences`（模型问「接下来会提醒
  /// 什么」），它用 `now: from`（任意查询窗口起点）求值——在只读查询里排闹钟
  /// 既会按错误时刻排，也会让「看一眼排程」变成副作用。
  static const String assemblyNote =
      '需要一处 main 启动期的 ReminderService.forDataLayer + onColdStart，'
      '以及任务写成功后的 onTaskChanged；两者都在 W2b 路径白名单之外。';

  /// 本服务归属的人格键（W2-1：显式持有，不在实例内部兜底取首键）。
  ///
  /// 提醒是**进程级单例**（见 [instance] 的说明：两份账本会让同一条提醒
  /// 排两次闹钟），所以这里记的是装配那一刻的活跃人格；它同时被传进
  /// [coordinator]，落库与排闹钟都按它走。
  final String personaKey;

  /// 账本落库（伙伴库）。
  final ReminderOccurrenceStore store;

  /// 内存账本。
  final OccurrenceLedger ledger;

  /// 求值编排。
  final ReminderCoordinator coordinator;

  /// 灌账本时往回读多久。
  ///
  /// 2 天足够覆盖「昨天排的、今天还没响」的槽；更长会让账本里塞满已过期的
  /// 历史槽，而每轮重算都要给它们判一次 `not_needed`（纯浪费）。
  final Duration lookback;

  /// 灌账本时往前读多久。要比求值的预看窗口更宽，否则「本轮不排但库里还有」
  /// 的槽读不回来，取消不掉。
  final Duration lookahead;

  /// 亮屏到点若 Router 未能在该时长内开口，由程序按性格模板保底发气泡。
  final Duration fallbackDelay;

  /// 保底气泡投递器（由装配层注入，未注入时不做离线直投）。
  Future<void> Function(EnhancedBubblePayload payload)? onFallbackBubble;

  StreamSubscription<TaskAlarmFiredEvent>? _alarmSub;
  final Map<String, Timer> _fallbackTimers = <String, Timer>{};

  ReminderServiceState _state = const ReminderServiceState();

  /// 幂等挂载系统闹钟回调流。
  void attachAlarmStream(Stream<TaskAlarmFiredEvent> events) {
    _alarmSub?.cancel();
    _alarmSub = events.listen((TaskAlarmFiredEvent event) {
      unawaited(handleAlarmFired(event));
    });
  }

  /// 释放内部定时器与监听（测试隔离使用）。
  Future<void> dispose() async {
    _disposed = true;
    await _alarmSub?.cancel();
    _alarmSub = null;
    for (final Timer timer in _fallbackTimers.values) {
      timer.cancel();
    }
    _fallbackTimers.clear();
  }

  /// 三处竞争的是一条**外部呈现**，不是整轮模型回复：模型正常作答、
  /// 工具显式投递、超时本地兜底。先成功的一处独占；失败会让后来的继续。
  /// 不改变会话落库、语音、审批、普通消息或其它触发点。
  bool _disposed = false;
  final Set<String> _shown = <String>{};
  final Map<String, Future<bool>> _presenting = <String, Future<bool>>{};
  final Map<String, String> _legacyIds = <String, String>{};
  final Set<int> _snoozing = <int>{};
  final Set<String> _admitting = <String>{};

  void markBubbleDelivered({String? taskId, String? occurrenceId}) {
    final String raw = occurrenceId?.trim() ?? '';
    if (raw.isEmpty) return;
    final bool versioned = ReminderSlot.isLedgerKey(raw);
    final String base = versioned ? ReminderSlot.ledgerKeyOf(raw) : raw;
    final String identity = raw;
    final String task = (taskId ?? '').trim().replaceFirst(
      RegExp(r'^task:'),
      '',
    );
    if (task.isNotEmpty &&
        versioned &&
        task != (ReminderSlot.taskIdOfKey(base) ?? 0).toString()) {
      return;
    }
    final String key =
        _legacyIds['$task:$raw'] ??
        _legacyIds['$task:${ReminderSlot.ledgerKeyOf(raw)}'] ??
        identity;
    _fallbackTimers.remove(key)?.cancel();
    final String? mapped =
        _legacyIds['$task:$identity'] ?? _legacyIds['$taskId:$key'];
    if (mapped != null) _fallbackTimers.remove(mapped)?.cancel();
    _shown.add(key);
    _shown.add(identity);
    if (mapped != null) _shown.add(mapped);
    while (_shown.length > 256) {
      _shown.remove(_shown.first);
    }
  }

  Future<bool> presentOnce(
    List<String> occurrenceIds,
    Future<bool> Function() show,
  ) async {
    // 一个模型答案可能对应同批多个到点事件。若其中一条已显示，整段不再重复，
    // 其它尚未确认的提醒各自保留原倒计时，不会被第一条吞掉。
    while (occurrenceIds.any(_presenting.containsKey)) {
      await _presenting[occurrenceIds.firstWhere(_presenting.containsKey)];
    }
    if (occurrenceIds.any(_shown.contains)) return false;
    final Completer<bool> done = Completer<bool>();
    for (final String key in occurrenceIds) {
      _presenting[key] = done.future;
    }
    bool success = false;
    try {
      success = await show();
      if (success) {
        for (final String key in occurrenceIds) {
          markBubbleDelivered(occurrenceId: key);
        }
      }
      return success;
    } finally {
      for (final String key in occurrenceIds) {
        _presenting.remove(key);
      }
      done.complete(success);
    }
  }

  /// 返回 true 代表这一轮的外部呈现已由提醒路径接管（包含迟到回复）。
  Future<bool> presentModelReminder({
    required List<String> occurrenceIds,
    required String text,
    required List<String> emotions,
  }) async {
    if (occurrenceIds.isEmpty ||
        text.trim().isEmpty ||
        onFallbackBubble == null) {
      return false;
    }
    final String key = occurrenceIds.first;
    await presentOnce(
      occurrenceIds,
      () => _showReminder(
        taskId: occurrenceIds.length == 1
            ? ReminderSlot.taskIdOfKey(key) ?? 0
            : 0,
        occurrenceId: key,
        title: '',
        modelText: text,
        emotions: emotions,
      ),
    );
    return true;
  }

  /// 闹钟与重算复用同一个入口。占位在首次 await 之前，防止读库时并发重入。
  Future<bool> handleAlarmFired(
    TaskAlarmFiredEvent event, {
    DateTime? now,
  }) async {
    if (event.alarmKind != AlarmKind.taskReminder) return false;
    final DateTime at = now ?? DateTime.now();
    final int taskId = event.taskId;
    final String raw = event.occurrenceId.trim();
    final bool rawIsLedger = ReminderSlot.isLedgerKey(raw);
    final String? callbackVersion = rawIsLedger
        ? ReminderSlot.scheduleVersionOf(raw)
        : null;
    final String key = rawIsLedger
        ? ReminderSlot.ledgerKeyOf(raw)
        : ReminderSlot.keyForAt(taskId: taskId > 0 ? taskId : null, at: at);
    if (ReminderSlot.taskIdOfKey(key) != (taskId > 0 ? taskId : null)) {
      return false;
    }
    final String identity = ReminderSlot.withScheduleVersion(
      key,
      callbackVersion,
    );
    // 同一稳定账本键无论经过哪一次原生排程，都只能认作一次触发。版本用于
    // 原生撤销身份，不参与业务去重，否则同槽被替换后新旧回调会各投一次。
    if (_shown.contains(key)) return true;

    // 锁屏卡已交给原生；不能再强制模型开口。也叫停先到的重算保底。
    if (event.isLockScreen) markBubbleDelivered(occurrenceId: identity);
    if (!_admitting.add(identity)) return true;
    try {
      final ReminderOccurrence? saved = await store.readOccurrence(key);
      if (saved != null) ledger.hydrate(<ReminderOccurrence>[saved]);
      final ReminderOccurrence? current = ledger.rows[key];
      if (current?.disposition != null || saved?.disposition != null) {
        return true;
      }
      String title = event.title.trim();
      if (taskId > 0) {
        final TaskRow? task = await _pendingTask(taskId);
        if (task == null) return false;
        if (saved != null &&
            !await coordinator.matchesTrigger(
              task,
              key,
              expectedScheduleVersion: callbackVersion,
            )) {
          return false;
        }
        if (task.title.trim().isNotEmpty) title = task.title.trim();
      }
      if (title.isEmpty) title = '有一件事到点了';
      final DeliveryDisposition disposition = ledger.markTriggered(
        occurrenceKey: key,
        now: at,
      );
      await _persistDisposition(key, at);
      if (disposition != DeliveryDisposition.delivered ||
          _shown.contains(identity)) {
        return true;
      }
      final bool accepted = AttentionInbox.instance.offerText(
        id: 'reminder_due:$key',
        kind: AttentionKind.reminderDue,
        text: taskId > 0 ? '待办到点了（task:$taskId）：$title' : '待办到点了：$title',
        arrivedAt: at,
      );
      if (!accepted) return true;
      _legacyIds['$taskId:$identity'] = identity;
      _legacyIds['$taskId:$key'] = identity;
      if (raw.isNotEmpty) {
        _legacyIds['$taskId:$raw'] = identity;
      }
      while (_legacyIds.length > 128) {
        _legacyIds.remove(_legacyIds.keys.first);
      }
      if (onFallbackBubble != null) {
        _fallbackTimers[key] = Timer(fallbackDelay, () {
          _fallbackTimers.remove(key);
          unawaited(
            presentOnce(
              <String>[key],
              () => _showReminder(
                taskId: taskId,
                occurrenceId: key,
                title: title,
              ),
            ),
          );
        });
      }
      unawaited(AttentionTurnTrigger.shared?.poke() ?? Future<void>.value());
      return true;
    } finally {
      _admitting.remove(identity);
    }
  }

  Future<TaskRow?> _pendingTask(int id) async {
    final TaskRow? row = await (coordinator.taskDatabase.select(
      coordinator.taskDatabase.tasks,
    )..where((Tasks t) => t.id.equals(id))).getSingleOrNull();
    return row != null && row.deletedAt == null && row.status == 'pending'
        ? row
        : null;
  }

  Future<bool> _showReminder({
    required int taskId,
    required String occurrenceId,
    required String title,
    String? modelText,
    List<String> emotions = const <String>[],
    int waitsLeft = 2,
  }) async {
    final String baseKey = ReminderSlot.ledgerKeyOf(occurrenceId);
    final String? scheduleVersion = ReminderSlot.scheduleVersionOf(
      occurrenceId,
    );
    if (baseKey.isEmpty) return false;
    final String identity = ReminderSlot.withScheduleVersion(
      baseKey,
      scheduleVersion,
    );
    try {
      BubbleSchedule? schedule;
      if (taskId > 0) {
        final TaskRow? task = await _pendingTask(taskId);
        if (task == null) return false;
        // 交给模型后用户仍然能改期。上屏前再核对一次，不把旧闹钟配上新的时间。
        if (scheduleVersion != null) {
          if (ledger.rows[baseKey] == null) {
            final ReminderOccurrence? saved = await store.readOccurrence(
              baseKey,
            );
            if (saved != null) ledger.hydrate(<ReminderOccurrence>[saved]);
          }
          if (!await coordinator.matchesTrigger(
            task,
            baseKey,
            expectedScheduleVersion: scheduleVersion,
          )) {
            return false;
          }
        } else if (await store.readOccurrence(baseKey) != null &&
            !await coordinator.matchesTrigger(task, baseKey)) {
          return false;
        }
        if (task.title.trim().isNotEmpty) title = task.title.trim();
        final DateTime? start = task.plannedStart?.toLocal();
        if (start != null && task.title.trim().isNotEmpty) {
          schedule = BubbleSchedule(
            title: title,
            start: start,
            compactBody: modelText == null ? '你的待办提醒到了，现在方便开始吗？' : null,
            allDay: TaskTime(
              plannedStart: start.toIso8601String(),
              plannedEnd: task.plannedEnd?.toLocal().toIso8601String(),
            ).isAllDay,
          );
        }
      }
      final Future<void> Function(EnhancedBubblePayload)? sender =
          onFallbackBubble;
      if (sender == null) return false;
      final List<BubbleActionButton> actions = taskId > 0
          ? BubbleActionNormalizer.taskReminderActions(
              taskId: '$taskId',
              taskTitle: title,
              occurrenceId: identity,
            )
          : BubbleActionNormalizer.normalizeList(<Object?>[
              <String, Object?>{
                'id': 'ack',
                'label': '知道了',
                'kind': BubbleActionKind.dismiss.wire,
              },
            ]);
      await sender(
        EnhancedBubblePayload(
          bubbleId: 'alarm-$identity',
          text: modelText ?? '时间到了：$title，现在方便开始吗？',
          schedule: schedule,
          emotions: emotions,
          category: '待办提醒',
          actions: actions,
          important: true,
          taskId: taskId > 0 ? '$taskId' : null,
          occurrenceId: identity,
        ),
      );
      return true;
    } on ReminderSurfaceBusy catch (busy) {
      // 只有本实例等待，不锁其它任务。点击、滑走、原卡超时都会立即唤醒；
      // 原生窗被系统撤掉无回调时，最多等一次常规动作卡的展示时长再复核。
      if (waitsLeft <= 0) return false;
      try {
        await busy.interactions.timeout(const Duration(seconds: 32)).first;
      } catch (_) {
        // 桥关闭或回调丢失时只再复核一次，绝不反复探测。
        waitsLeft = 1;
      }
      if (_shown.contains(identity) || _disposed) {
        return false;
      }
      return _showReminder(
        taskId: taskId,
        occurrenceId: identity,
        title: title,
        modelText: modelText,
        emotions: emotions,
        waitsLeft: waitsLeft - 1,
      );
    } catch (error) {
      AppLogger.instance.w(
        '提醒外部触达失败 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
      return false;
    }
  }

  ReminderServiceState get state => _state;

  /// 冷启动入口：把账本从库里灌回来，再按当前事实重算。
  ///
  /// 这是「App 被杀后重开」时唯一该走的入口。它同时承担两件事：
  /// 1. 把上次排的槽读回来（不然清不掉）；
  /// 2. 按**现在的**任务事实重排（用户可能在别处改过数据）。
  Future<ReminderRecomputeReport> onColdStart({required DateTime now}) =>
      recompute(entry: RecomputeEntry.coldStart, now: now);

  /// 任务事实变了（新建/改期/完成/删除）后重算。
  Future<ReminderRecomputeReport> onTaskChanged({required DateTime now}) =>
      recompute(entry: RecomputeEntry.taskChanged, now: now);

  /// 设置变了（提醒默认值/逻辑日）后重算。
  ///
  /// [personaKey] 必填：设置是**按伙伴**存的，改完设置到重排落地之间用户可能
  /// 已经切走，那一轮就必须按新伙伴重来，而不是拿旧的默认值去洗新伙伴的账本。
  Future<ReminderRecomputeReport> onSettingsChanged({
    required DateTime now,
    required String personaKey,
  }) => recompute(
    entry: RecomputeEntry.settingsChanged,
    now: now,
    personaKey: personaKey,
  );

  /// 三路共用的重算实现。
  ///
  /// [personaKey] 是**发起这一刻**的活跃伙伴。服务本身按装配时的人格建好，
  /// 而活跃伙伴可以在运行中被切换：两者不一致时，这一轮重排会按 A 的默认值
  /// 去洗 B 的账本、撤 B 的闹钟——所以必须先核对再动手。
  ///
  /// 不传表示「调用方确认就是本服务绑定的人格」（冷启动、任务写入两条路径）。
  Future<ReminderRecomputeReport> recompute({
    required RecomputeEntry entry,
    required DateTime now,
    String? personaKey,
  }) async {
    // ---- 0. 绑定核对（切换伙伴后不得改他人的闹钟）----
    if (personaKey != null && personaKey != this.personaKey) {
      return ReminderRecomputeReport(
        entry: entry,
        scheduled: const <String, PlannedReminder>{},
        cancelledKeys: const <String>{},
        notNeededKeys: const <String>{},
        skipped: const <String, int>{'persona-mismatch': 1},
        rejectedDuplicates: 0,
        persistError: null,
      );
    }
    // ---- 0.1. 灌账本（唯一性成立的前提，见文件头）----
    await _hydrate(now);
    if (entry == RecomputeEntry.coldStart) {
      await verifyPhysicalSchedules(now);
    }

    // ---- 0.5. 到点投递（`AttentionKind.reminderDue` 的唯一生产点）----
    //
    // **必须在账本重算之前**，这不是顺序偏好而是正确性要求：重算会把
    // 「已经过了触发点、又不在未来窗口里」的旧行判成不再是候选并取消
    // （从未投递过的还会被记成 `not_needed`）。先重算再投，等于先把要叫的
    // 那条划掉、再去找它——投递永远落空。
    //
    // 反过来「先投再重算」还顺带把契约 §12.4.2 那条「已经送达过的取消不能
    // 改写」落到了实处：这一拍先把它标成 `delivered`，重算再取消时就不会
    // 记 `not_needed`——用户确实看到过这条提醒，账本里不该写「从不需要」。
    await _offerDueReminders(now);

    // ---- 1..4. 求值 → 账本 → 落库 → 排物理闹钟 ----
    final ReminderRecomputeReport report = await coordinator.recomputeAndApply(
      entry: entry,
      now: now,
      persist: (OccurrencePlan plan) async {
        final OccurrencePersistResult result = await store.persistPlan(
          plan,
          now: now,
        );
        return result.error;
      },
    );

    _state = ReminderServiceState(
      lastEntry: entry,
      lastScheduled: report.scheduledCount,
      lastCancelled: report.cancelledCount,
      lastSkipped: report.skipped,
      lastError: report.persistError,
      cancelErrors: report.cancelErrors,
      alreadyAbsent: report.alreadyAbsentKeys.length,
      lastRunAt: now,
    );

    // **只记计数与稳定码**，不记任务正文（`AGENTS` §9 证据纪律）。
    AppLogger.instance.i(
      '提醒重算 entry=${entry.wire} scheduled=${report.scheduledCount} '
      'cancelled=${report.cancelledCount} notNeeded=${report.notNeededKeys.length} '
      'alreadyAbsent=${report.alreadyAbsentKeys.length} '
      'cancelErrors=${report.cancelErrors.length} '
      'skipped=${report.skipped.length} '
      'error=${report.persistError ?? 'none'}',
      tag: LogTag.ui,
    );
    return report;
  }

  /// 到点投递（`AttentionKind.reminderDue` 的**唯一生产点**）。
  ///
  /// ## 为什么在这里而不是新起一个定时器
  ///
  /// 提醒的「到点」不是墙钟事件，而是**账本事实**：只有重算之后账本里才
  /// 存在「已到点、未投递」的行。再起一个进程级定时器会引入第二个时钟，
  /// 与三路入口的 `now` 分叉（文件头那条纪律：没有任何无参的现在）。
  ///
  /// ## 判据与投递
  ///
  /// 取 `isActive && disposition == null && !triggerAt.isAfter(now)`：
  /// - `isActive` 排除 `not_needed`（规则已取消的槽不该响）；
  /// - `disposition == null` 只投**从未处置过**的行（已 delivered/coalesced/
  ///   dismissed/snoozed 的都算处置过，不重复打扰）；
  /// - `!triggerAt.isAfter(now)` 是「已到点」（含恰好等于）。
  ///
  /// 逐条先 `markTriggered` 再按它的返回值决定投不投：`coalesced` 表示
  /// 同一任务同一时刻已有一条未处理提醒，再投就是叫两次（§12.4.2 末段）。
  ///
  /// **不改 `markTriggered` 的语义**：它「绝不产出 `not_needed`」是既有纪律，
  /// 这里只是第一次在它之前接上消费者。
  ///
  /// id 用 `reminder_due:<occurrenceKey>`：稳定可重放，同 id 会被
  /// `AttentionInbox.offer` 去重——那正是「同一个提醒只叫一次」的实现。
  Future<void> _offerDueReminders(DateTime now) async {
    // 账本可能被并发改（写入侧也会触发重算）：先取快照再遍历。
    final List<ReminderOccurrence> due = <ReminderOccurrence>[
      for (final ReminderOccurrence row in ledger.rows.values)
        if (row.isActive &&
            row.disposition == null &&
            !row.triggerAt.isAfter(now))
          row,
    ];
    for (final ReminderOccurrence row in due) {
      final int taskId = row.taskId ?? 0;
      final ReminderAlarmSink sink = coordinator.sink;
      final String identity = ReminderSlot.withScheduleVersion(
        row.occurrenceKey,
        row.scheduleVersion,
      );
      final ReminderVersionedAlarmSink? versioned =
          sink is ReminderVersionedAlarmSink
          ? sink as ReminderVersionedAlarmSink
          : null;
      final bool alreadyPresented =
          row.scheduleVersion != null && versioned != null
          ? await versioned.isPresentedVersioned(
              occurrenceId: row.occurrenceKey,
              scheduleVersion: row.scheduleVersion!,
            )
          : sink is MethodChannelReminderAlarmSink &&
                await sink.isPresented(row.occurrenceKey);
      await handleAlarmFired(
        TaskAlarmFiredEvent(
          taskId: taskId,
          alarmId: taskId,
          occurrenceId: identity,
          title: taskId > 0 ? '一条提醒' : '今天的安排',
          content: '',
          alarmKind: AlarmKind.taskReminder,
          // 原生无 Flutter 进程时已经出过通知，按相同的“外部已承接”路径登记事实。
          isLockScreen: alreadyPresented,
        ),
        now: now,
      );
    }
  }

  /// 把账本里这一行的处置写回库（**投递侧唯一的落库点**）。
  ///
  /// 失败不抛：投递已经发生，库写不进去是诊断事实（记在
  /// [ReminderOccurrenceStore.lastWriteError] 与日志稳定码里），不该让一次
  /// 提醒因为落库异常变成一轮失败。
  Future<void> _persistDisposition(String occurrenceKey, DateTime now) async {
    final ReminderOccurrence? row = ledger.rows[occurrenceKey];
    if (row == null) return;
    await store.writeDisposition(
      occurrenceKey: occurrenceKey,
      disposition: row.disposition,
      attemptCount: row.attemptCount,
      firstPendingAt: row.firstPendingAt,
      now: now,
    );
    final String? error = store.lastWriteError;
    if (error != null) {
      AppLogger.instance.w(
        '提醒处置写回失败 occurrence=$occurrenceKey type=$error',
        tag: LogTag.ui,
      );
    }
  }

  /// 把窗口内的账本行读进内存账本。
  Future<void> _hydrate(DateTime now) async {
    final List<ReminderOccurrence> rows = await store.readWindow(
      from: now.subtract(lookback),
      to: now.add(lookahead),
    );
    ledger.hydrate(rows);
  }
}
