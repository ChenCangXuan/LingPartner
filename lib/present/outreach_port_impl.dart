/// `OutreachPort` 的真实实现（契约 `02` §2.2.2B T9；`07` §7.7、§7.8、§7.13）。
///
/// ## 这个文件补的是什么
///
/// 在此之前 `lib/router/tools/router_tools.dart` 给 T9 装的是
/// `AbsentOutreachPort`——三个方法一律抛 `no_port:T9`。
/// 也就是说模型**从来没有能力**发出一条主动触达：工具清单里有三个工具，
/// 调用得到的是一个稳定码。本文件把这三个方法接到真实信道。
///
/// ## 三条信道各自复用了什么（不开新通道）
///
/// | 面 | 复用的既有通道 | 落点 |
/// |---|---|---|
/// | `overlay-bubble` | `PresentBridgeWriter.appendPartnerBubble`（`dshpartner/present` 的 `APPEND_PARTNER_BUBBLE`） | 原生轻量层消息区 |
/// | `wake-card` | `ReminderAlarmSink.schedule`（`dshpartner/task_alarm`）→ `TaskAlarmChannel` → `AlarmReceiver` → `PartnerWakeActivity` | 锁屏卡 |
/// | `outreach-notification` | **无 Dart 可达通道**（见下） | 回落，不静默双发 |
///
/// ## 一个必须如实说的缺口
///
/// Kotlin 侧 `PartnerNotificationCenter.outreachNotification(...)` / `postOutreach(...)`
/// **存在但零调用点**，而 `PresentBridge.kt` 的 `when (call.method)` 里没有
/// 对应方法（只有 `applySnapshot` / `setDesiredVisible` / `expandLightweight` /
/// `collapseLightweight` / `appendPartnerBubble` / `setComposerBusy`）。
/// 本轮不得改 `android/`，所以通知信道**接不上**。
///
/// 处置按 §7.8.9：**如实回落并显示原因，不静默双发**——
/// `sendNotification` 返回 `outcome: undelivered` + `reason: no-notification-channel`，
/// 不假装成功，也不改投气泡（改投会让「NT2 不双发」判据失效：
/// 同一条 item 可能同时有通知与气泡两次投递记录）。
///
/// ## 幂等（dedupeKey）
///
/// 同一 `dedupeKey` 在窗口内只发一条。为什么必须做：Router 的一轮可能因为
/// 模型重试而两次调用同一工具，用户看到的是**两条一样的气泡**。
/// 窗口是内存态（进程重启即清），因为「同一次打扰」本身就是进程级寿命；
/// 跨重启的去重归 `outreach` 表（`insertPending` 的 id 幂等）。
library;

import '../business/reminder_coordinator.dart' show AlarmKind;
import '../business/reminder_schedule.dart' show ReminderSlot;
import '../services/reminder/reminder_service.dart' show ReminderService;
import '../core/partner/persona_keys.dart';
import '../data/db/outreach_store.dart';
import '../router/session_registry.dart';
import '../router/speak_promise_ledger.dart';
import '../router/tools/domain_ports.dart';
import 'arbitration_context_builder.dart';
import 'bridge_protocol.dart';
import 'bridge_writer.dart';
import 'bubble_action_normalizer.dart';
import 'inline_emotion_encoder.dart';
import 'outreach_arbiter.dart';
import 'pack_loader.dart';
import 'wake_scheduler.dart';

/// 队列投递口：`OutreachPort` 三方法之外，再给一个「已仲裁、直接投」的入口。
///
/// **为什么要多这一个类型**：契约 `02` §2.2.2B T9 要求「仲裁在端口侧」——
/// 工具面（模型调 `outreach_send_bubble`）进来的时候没经过队列，
/// 端口必须自己判一次。而投递管道里的 item 已经判过了，
/// 端口再判一次就是同一轮两次抑制判定：第二次可能拿到更新过的上下文
/// （用户正好开始打字），于是「仲裁说可以发、端口说压住」这种
/// 自相矛盾的结果会进效果表。分两个入口之后，判据仍然只有一套
/// （都是 `OutreachArbiter`），只是**调用点不同**。
abstract class OutreachQueuePort implements OutreachPort {
  Future<DomainRecord> deliverToSurface({
    required MergedOutreach item,
    required OutreachSurface surface,
    String? dedupeKey,
    String? sessionId,
  });
}

/// T9 端口的生产实现。
///
/// 同时实现 [OutreachQueuePort]：除契约的三方法外，多一个「已仲裁、直接投」
/// 的队列入口（理由见 `outreach_dispatcher.dart` 的类型注释）。
class OutreachPortImpl implements OutreachQueuePort {
  /// 全局可选回执钩子：投出增强气泡时通知提醒服务取消反沉默兜底。
  static void Function(MergedOutreach item)? onGlobalBubbleDelivered;

  /// 全局可选 pack 读取口（由在场装配期挂载）。
  static LoadedPack? Function()? globalPackProvider;

  OutreachPortImpl({
    required this.bridge,
    this.wakes,
    this.registry,
    this.store,
    this.contextBuilder,
    this.notifications,
    DateTime Function()? clock,
    this.dedupeWindow = const Duration(minutes: 10),
    this.personaKey = PartnerPersonaKeys.dafeiyu,
    this.promises,
    this.packProvider,
  }) : _clock = clock ?? DateTime.now;

  /// 用于把 `[[emo:...]]` 编码为 `U+FFFC + emotions`（缺省走桥接全局 packProvider）。
  final LoadedPack? Function()? packProvider;

  /// 亮屏信道（气泡）。
  final BridgeWriter bridge;

  /// **通知信道**（`07` §7.9；S16）。
  ///
  /// ## 2026-11-08 修前：这条信道不存在
  ///
  /// 修前 `sendNotification` **硬编码返回** `no-notification-channel`，注释写
  /// 「本轮无 Kotlin 方法可用」。设备实测（`MainAgent_0920_触达投递真根因.md`）：
  /// 生产端跑通、库里出现 `pending` 行，而投递端每一轮都是
  /// `delivered=false code=undelivered reason=no-notification-channel` ——
  /// **触达的通知面在生产里从未出现过一次**。
  ///
  /// 而 Kotlin 侧的 `PartnerNotificationCenter`（`ensureOutreachChannel` /
  /// `postOutreach` / `cancelOutreach` / `shouldPostOutreach`）**全部已实现**，
  /// 缺的只是「Dart 能调到它们」这一条桥接方法。
  ///
  /// null = 未装（单测与调试路径，行为与修前一致：如实回报不可用）。
  final OutreachNotificationSink? notifications;

  /// 唤醒信道（锁屏卡）。null = 没有排程 sink。
  final WakeScheduler? wakes;

  /// 会话身份（RW-21：自建会话不接管全局触达）。
  final PartnerSessionRegistry? registry;

  /// 只读取效果表（静默窗的 `lastShownAt`）。
  ///
  /// **本端口不写效果表**：展示回执归投递管道的第 5 步，理由见
  /// `deliverToSurface` 的注释。
  final OutreachStore? store;

  /// 仲裁上下文（工具面自带仲裁用）。
  final ArbitrationContextBuilder? contextBuilder;

  final DateTime Function() _clock;
  final Duration dedupeWindow;
  final String personaKey;

  /// 承诺登记表（D46）。
  ///
  /// ## 为什么是可选参数而不是必填
  ///
  /// 生产路径上本类由 `lib/present/outreach_dispatcher.dart::startOutreachDelivery`
  /// 内部构造，而那个文件不在本波白名单内——加必填参数就得改它，等于偷偷扩白名单。
  /// 可选参数 + 进程级单例默认值既不改调用点，又让「登记」和「看门狗」看同一张表。
  ///
  /// 单测可以注入自己的表，避免用例之间互相污染。
  final SpeakPromiseLedger? promises;

  SpeakPromiseLedger get _promiseLedger =>
      promises ?? SpeakPromiseLedger.instance;

  /// dedupeKey → 首次投递时刻。
  final Map<String, DateTime> _dedupe = <String, DateTime>{};
  final Map<String, Future<DomainRecord>> _inFlight = <String, Future<DomainRecord>>{};

  // =======================================================================
  // OutreachPort 三方法（**工具面入口**：先经仲裁，再投递）
  // =======================================================================

  @override
  Future<DomainRecord> sendBubble({
    required String text,
    String? sessionId,
    List<DomainRecord>? actions,
    int priority = 0,
    String? dedupeKey,
    String? category,
    String? taskId,
    String? occurrenceId,
    int? durationMs,
    bool important = false,
  }) async {
    final MergedOutreach item = _toolItem(
      kind: OutreachKind.intervention,
      sourceId: sessionId ?? 'tool-bubble',
      text: text,
      actions: actions ?? const <Map<String, Object?>>[],
      category: category,
      taskId: taskId,
      occurrenceId: occurrenceId,
      durationMs: durationMs,
      important: important,
    );
    final ArbitrationContext ctx = await _context();
    final SuppressionResult suppression = OutreachArbiter.suppressFor(
      item,
      ctx,
    );
    if (suppression.suppressed) {
      // 被压制**不是失败**（`outreach_tools.dart` 文件头：做成 fail 会诱导模型重试，
      // 而重试正是触达最不该做的事）。
      return <String, Object?>{
        'outcome': 'suppressed',
        'reason': suppression.reason,
        'surface': OutreachArbiter.routeFor(item, ctx).wire,
      };
    }
    final OutreachSurface chosen = OutreachArbiter.routeFor(item, ctx);
    return deliverToSurface(
      item: item,
      surface: chosen,
      dedupeKey: dedupeKey,
      sessionId: sessionId,
      fromTool: true,
    );
  }

  @override
  Future<DomainRecord> sendNotification({
    required String title,
    required String body,
    String? channelKey,
    String? dedupeKey,
  }) async {
    final String key = dedupeKey ?? 'notify:$title';
    if (_isDuplicate(key)) {
      return _deduped(OutreachSurface.outreachNotification);
    }
    final OutreachNotificationSink? sink = notifications;
    if (sink == null) {
      // **未装 = 缺口如实回报**（§7.8.9）。不登记 dedupe key：
      // 这一轮没投出去，不构成打扰，不该占用去重窗口。
      return <String, Object?>{
        'outcome': 'undelivered',
        'surface': OutreachSurface.outreachNotification.wire,
        'reason': 'no-notification-channel',
        'channelKey': channelKey ?? 'partner_outreach',
        'fallbackShown': false,
      };
    }
    // `itemId` 用 dedupeKey 当稳定业务键：Kotlin 侧 `tagForItem(itemId)`
    // 保证同一 item 重发是**替换**而不是堆叠（S16「同一时刻只出现一个主动面」）。
    final OutreachNotificationResult result = await sink.postOutreach(
      itemId: key,
      title: title,
      body: body,
    );
    if (!result.isPosted) {
      // **不登记 dedupe key**：没投出去不构成打扰（与上面同一条纪律）。
      return <String, Object?>{
        'outcome': 'undelivered',
        'surface': OutreachSurface.outreachNotification.wire,
        'reason': result.code == 'suppressed'
            ? 'arbiter-suppressed'
            : 'channel-unavailable:${result.detail ?? 'unknown'}',
        'channelKey': channelKey ?? 'partner_outreach',
        'fallbackShown': false,
      };
    }
    _remember(key);
    return <String, Object?>{
      'outcome': 'delivered',
      'surface': OutreachSurface.outreachNotification.wire,
      'channelKey': channelKey ?? 'partner_outreach',
      // **不声称 provenShown**：只有 `actual` 能证明显示（§7.5.2）。
      'provenShown': false,
    };
  }

  @override
  Future<DomainRecord> scheduleWake({
    required DateTime at,
    required String reason,
    String? taskId,
    DateTime? now,
  }) async {
    final WakeScheduler? scheduler = wakes;
    if (scheduler == null) {
      return <String, Object?>{
        'outcome': 'undelivered',
        'surface': OutreachSurface.wakeCard.wire,
        'reason': 'no-wake-sink',
      };
    }
    final WakeScheduleResult result = await scheduler.schedule(
      at: at,
      reason: reason,
      // 「十分钟后叫你」是**承诺**不是任务提醒：到点只发一条通知，
      // 不把锁屏卡顶到前台（那会打断用户手上正在做的事）。
      alarmKind: AlarmKind.promiseWake,
      taskId: taskId,
      now: now,
    );
    // ---- D46：排卡成功才算「承诺已立」----
    //
    // 为什么只在这一处登记：模型说「十分钟后叫你」走的就是 `outreach_send_*`
    // 的唤醒卡。排卡失败时这句话**没有兑现能力**，登记下来只会让看门狗到点
    // 去问一句「你答应过要说话」，而设备上根本不会响——那是把缺口伪装成承诺。
    //
    // 登记 id 优先用 `wakeId`（排程侧给的稳定键，重排同一张卡会拿到新 id，
    // 于是旧承诺留在表里自然过期），拿不到才退回「时刻 + 理由」拼的键。
    if (result.scheduled) {
      final String promiseId = result.wakeId.isNotEmpty
          ? 'wake:${result.wakeId}'
          : 'wake:${at.toIso8601String()}:${taskId ?? reason}';
      await _promiseLedger.register(
        id: promiseId,
        at: at,
        reason: reason,
        worklineId: taskId,
        now: now ?? _clock(),
      );
    }
    return <String, Object?>{
      'outcome': result.scheduled ? 'scheduled' : 'undelivered',
      'surface': OutreachSurface.wakeCard.wire,
      'reason': result.code,
      'wakeId': result.wakeId,
      'at': at.toIso8601String(),
    };
  }

  // =======================================================================
  // 队列投递入口（dispatcher 已仲裁过，**不再重判**）
  // =======================================================================

  /// 把一个已仲裁的 item 投到指定面。
  ///
  /// 与 `sendBubble` 的分工要说清：`sendBubble` 是**工具面**入口，
  /// 契约要求仲裁在端口侧（`02` §2.2.2B T9），所以它自带一次判定；
  /// 本方法是**队列**入口，抑制与选面已由 `OutreachDispatcher` 做完，
  /// 这里只做幂等 + 信道投递 + 效果落库。两处共用同一个
  /// `OutreachArbiter`，不存在第二套判据。
  @override
  Future<DomainRecord> deliverToSurface({
    required MergedOutreach item,
    required OutreachSurface surface,
    String? dedupeKey,
    String? sessionId,
    bool fromTool = false,
  }) async {
    final String occurrence = item.occurrenceId?.trim() ?? '';
    final String task = (item.taskId?.trim() ?? '').replaceFirst(RegExp(r'^task:'), '');
    final int? keyedTask = ReminderSlot.taskIdOfKey(occurrence);
    final bool isReminder = ReminderSlot.isLedgerKey(occurrence) &&
        (task.isEmpty || task == (keyedTask ?? 0).toString());
    // 仅当调用方明确传了实例编号才跨会话合并。不同时间/不同任务互不挡住。
    final String key = isReminder
        ? 'reminder:$occurrence'
        : occurrence.isNotEmpty ? 'event:$task:$occurrence' : dedupeKey ?? item.mergeKey;
    if (_isDuplicate(key)) return _deduped(surface);
    if (occurrence.isNotEmpty) {
      while (_inFlight.containsKey(key)) {
        await _inFlight[key];
        if (_isDuplicate(key)) return _deduped(surface);
      }
    }
    Future<DomainRecord> send() => _sendToSurface(
      item: item, surface: surface, key: key, sessionId: sessionId, fromTool: fromTool,
    );
    final ReminderService? reminders = isReminder ? ReminderService.instance : null;
    if (reminders != null) {
      DomainRecord? result;
      await reminders.presentOnce(<String>[occurrence], () async {
        final DomainRecord sent = await send();
        result = sent;
        return sent['outcome'] == 'delivered' || sent['outcome'] == 'scheduled';
      });
      return result ?? _deduped(surface);
    }
    if (occurrence.isEmpty) return send();
    try {
      return await (_inFlight[key] = send());
    } finally {
      _inFlight.remove(key);
    }
  }

  Future<DomainRecord> _sendToSurface({
    required MergedOutreach item,
    required OutreachSurface surface,
    required String key,
    required String? sessionId,
    required bool fromTool,
  }) async {

    // RW-21：自建会话不接管全局触达；按已核实伙伴收敛到其唯一主聊。
    // 归属不清时保留原范围待查，不默认塞给第一位伙伴。
    final String? target = await _resolveTargetSession(registry, sessionId);
    if (target == null) {
      return <String, Object?>{
        'outcome': 'undelivered',
        'surface': surface.wire,
        'reason': 'owner-unverified',
      };
    }

    switch (surface) {
      case OutreachSurface.overlayBubble:
        final LoadedPack? pack =
            packProvider?.call() ?? globalPackProvider?.call();
        final InlineEmotionEncoding encoded = pack == null
            ? InlineEmotionEncoding(
                text: item.text,
                emotions: const <String>[],
                textFallbackIds: const <String>[],
                droppedIds: const <String>[],
              )
            : InlineEmotionEncoder.encode(item.text, pack: pack);
        final List<BubbleActionButton> buttons =
            BubbleActionNormalizer.normalizeList(item.actions);
        final bool hasStructuredMeta =
            buttons.isNotEmpty ||
            (item.category != null && item.category!.trim().isNotEmpty) ||
            item.durationMs != null ||
            item.important ||
            (item.taskId != null && item.taskId!.trim().isNotEmpty) ||
            (item.occurrenceId != null &&
                item.occurrenceId!.trim().isNotEmpty);
        final BubbleWriteResult write = hasStructuredMeta
            ? await bridge.showEnhancedBubble(
                EnhancedBubblePayload(
                  bubbleId: 'bbl-${_clock().microsecondsSinceEpoch}',
                  text: encoded.text,
                  emotions: encoded.emotions,
                  category: item.category,
                  actions: buttons,
                  durationMs: item.durationMs,
                  important: item.important,
                  taskId: item.taskId,
                  occurrenceId: item.occurrenceId,
                ),
              )
            : await bridge.appendBubble(
                encoded.text,
                emotions: encoded.emotions,
              );
        if (!write.isIssued) {
          return <String, Object?>{
            'outcome': 'undelivered',
            'surface': surface.wire,
            'reason': write.code,
            'sessionId': target,
          };
        }
        onGlobalBubbleDelivered?.call(item);
        // **投递成功才登记去重窗口**（见 [_isDuplicate]）。
        _remember(key);
        return <String, Object?>{
          'outcome': 'delivered',
          'surface': surface.wire,
          'reason': write.code,
          'sessionId': target,
          'shownProven': write.provenShown,
          if (fromTool) 'mergedCount': item.mergedCount,
        };
      case OutreachSurface.wakeCard:
        final DomainRecord wake = await scheduleWake(
          at: item.occurrenceAt.isAfter(_clock())
              ? item.occurrenceAt
              : _clock().add(const Duration(minutes: 1)),
          reason: item.text.isEmpty ? '伙伴有话要说' : item.text,
          taskId: item.sourceId,
        );
        // 唤醒卡排程成功也算「投出去了」——锁屏到点会真的弹。
        if (wake['outcome'] == 'scheduled') {
          _remember(key);
        }
        return <String, Object?>{
          ...wake,
          'sessionId': target,
          'mergedCount': item.mergedCount,
        };
      case OutreachSurface.outreachNotification:
        final DomainRecord note = await sendNotification(
          title: '有件事要告诉你',
          body: item.text,
          dedupeKey: key,
        );
        // `sendNotification` 内部只在成功时登记（失败不占窗口）；
        // 这里不再重复登记，避免两处口径分叉。
        return <String, Object?>{
          ...note,
          'sessionId': target,
          'mergedCount': item.mergedCount,
        };
      case OutreachSurface.fullPageStrip:
      case OutreachSurface.unreadBadge:
        // 这两个面的载体是 Flutter 完整页与常驻标记，**不是这三条信道**：
        // 完整页内条归会话页渲染（W1 的界面波），未读标记归在场快照。
        // 这里如实报「未接线」，不把它折成气泡（折了就是双发）。
        return <String, Object?>{
          'outcome': 'undelivered',
          'surface': surface.wire,
          'reason': 'surface-not-wired',
          'sessionId': target,
        };
    }
  }

  /// 展示回执由**投递管道**写（`outreach_dispatcher` 的第 5 步），端口不写。
  ///
  /// 为什么收上去：`recordShown` 的语义是「这条**待决意图**展示过」，
  /// 而只有管道知道 item id 集合（归并组的 `memberIds`）。
  /// 端口写就会出现两件事：工具面入口的 `memberIds` 是占位值 `'tool'`
  /// （库里没有那条意图，回执指向一条不存在的触达），
  /// 以及同一轮里两处都在写同一列。
  Future<ArbitrationContext> _context() async {
    final ArbitrationContextBuilder? builder = contextBuilder;
    if (builder == null) {
      return ArbitrationContext(now: _clock());
    }
    final OutreachStore? s = store;
    return builder.build(
      lastInterruptionAt: s == null ? null : await s.lastShownAt(),
    );
  }

  Future<String?> _resolveTargetSession(
    PartnerSessionRegistry? reg,
    String? requested,
  ) async {
    final String explicit = requested?.trim() ?? '';
    if (explicit.isEmpty) {
      final String active = reg?.currentDispatcherSession?.trim() ?? '';
      if (active.isEmpty) {
        return PartnerSessionIds.mainConversationFor(personaKey);
      }
      return _resolveOwnedTarget(reg, active, personaKey);
    }
    return _resolveOwnedTarget(reg, explicit, personaKey);
  }

  Future<String?> _resolveOwnedTarget(
    PartnerSessionRegistry? reg,
    String sessionId,
    String fallbackPersonaKey,
  ) async {
    if (PartnerSessionIds.isMainConversation(sessionId)) return sessionId;
    if (reg == null) {
      return PartnerSessionIds.mainConversationFor(fallbackPersonaKey);
    }
    await reg.refresh();
    final String? owner = await reg.verifiedPersonaOf(sessionId);
    if (owner == null || owner.trim().isEmpty) return null;
    return PartnerSessionIds.mainConversationFor(owner.trim());
  }

  MergedOutreach _toolItem({
    required OutreachKind kind,
    required String sourceId,
    required String text,
    List<Map<String, Object?>> actions = const <Map<String, Object?>>[],
    String? category,
    String? taskId,
    String? occurrenceId,
    int? durationMs,
    bool important = false,
  }) {
    final DateTime now = _clock();
    return MergedOutreach(
      kind: kind,
      sourceId: sourceId,
      mergedCount: 1,
      occurrenceAt: now,
      firstPendingAt: now,
      text: text,
      memberIds: const <String>['tool'],
      actions: actions,
      category: category,
      taskId: taskId,
      occurrenceId: occurrenceId,
      durationMs: durationMs,
      important: important,
    );
  }

  /// 窗口内是否已经发过同一 key。
  /// 只**查**窗口内是否已投过，不登记。
  ///
  /// ## 为什么拆成「查」与「记」两步
  ///
  /// 修前 `_dupe` 在**判定时就把 key 写进表**，然后才去投递。于是：
  /// 投递失败（`undelivered`，例如通知信道未接）那一轮也把 key 登记了，
  /// 后续 10 分钟内全部命中 `dedupe-window` —— 设备实测抓到的
  /// `code=deduped` 就是这么来的。
  ///
  /// 语义上「去重」防的是**重复打扰**，不是「重复尝试」。没投出去的那次
  /// 不构成打扰，不该占用窗口。
  bool _isDuplicate(String key) {
    final DateTime now = _clock();
    _dedupe.removeWhere(
      (String _, DateTime at) => now.difference(at) > dedupeWindow,
    );
    return _dedupe.containsKey(key);
  }

  /// 投递**成功之后**才登记（见 [_isDuplicate] 的说明）。
  void _remember(String key) {
    _dedupe[key] = _clock();
  }

  DomainRecord _deduped(OutreachSurface surface) => <String, Object?>{
    'outcome': 'deduped',
    'surface': surface.wire,
    'reason': 'dedupe-window',
  };
}
