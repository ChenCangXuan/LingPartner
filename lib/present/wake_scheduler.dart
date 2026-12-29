/// 唤醒排程的薄封装（契约 `07` §7.8.8、§7.8.5 PR2、§7.8.6）。
///
/// ## 主体在哪
///
/// 唤醒链的主体**不在这份文件里**，一共三段，本文件只接第一段到第二段的翻译：
///
/// | 段 | 主体 | 干什么 |
/// |---|---|---|
/// | Dart 排程 | `ReminderAlarmSink`（`lib/services/reminder/reminder_alarm_channel.dart` 的 `MethodChannelReminderAlarmSink`） | 把「排一次闹钟」发到 `dshpartner/task_alarm` 通道 |
/// | Kotlin 物理排程 | `android/.../present/TaskAlarmChannel.kt` | `setAlarmClock`（被拒时回落 `setExactAndAllowWhileIdle`）+ 元数据落 `TaskAlarmPrefs` |
/// | 到点唤醒 | `android/.../present/AlarmReceiver.kt` → `PartnerWakeActivity.kt` | 广播 → 起锁屏卡 |
///
/// ## 不做什么
///
/// - **不开新 MethodChannel**、不重写 `setAlarmClock`、不碰 `TaskAlarmPrefs`；
/// - 不判「该不该唤醒」（那是 `OutreachArbiter` + `DeliveryGates`）；
/// - 不排提醒的**槽**（那是 `ReminderCoordinator`，`12` §12.4.2）——
///   本文件排的是「一次触达要上锁屏卡」，两者共用同一条物理通道，
///   所以 **alarmKey 必须落在与任务 id 不相交的区间**（见下）。
///
/// ## 为什么唤醒的 alarmKey 取负数
///
/// Kotlin 侧 `alarmIdFor(taskId) = 200000 + (taskId % 100000)`，
/// 任务 id 是 SQLite `AUTOINCREMENT`（从 1 起），所以任务闹钟占
/// `200000..299999`。触达唤醒没有任务 id 可用，若把字符串 `hashCode` 直接
/// 塞进去就会**落进同一个区间**——两条 PendingIntent 撞 requestCode 的后果是
/// 「取消任务提醒把锁屏卡也取消了」（那是 TaskAlarmChannel 注释里已经点过的坑）。
///
/// 取负数即可结构性避开：Kotlin 的 `Int.rem` 保留**被除数**符号，
/// `-x % 100000 == -x`，于是 `alarmId = 200000 - x`，永远小于
/// 任务区间下界。这不是「约定」，是算术上不可能撞上。
///
/// ## redaction 前置（§7.8.5 PR2）
///
/// 锁屏卡的标题与正文**必须在写入侧就脱敏**——`LockScreenRedactor` 是唯一真源，
/// 本文件调它，锁屏侧不做二次判断。
library;

import '../business/reminder_coordinator.dart';
// AlarmKind 就在上面这份 import 里（同文件定义），这里只做透传。
import 'lock_screen_redactor.dart';

/// 一次唤醒排程的结果（如实回报，不假装排上）。
class WakeScheduleResult {
  const WakeScheduleResult({
    required this.code,
    required this.alarmKey,
    required this.wakeId,
  });

  /// 稳定码：`ok` / `past-time` / `sink:<码>`。
  final String code;

  /// 派生出的 alarmKey（**负数**，见文件头）。
  final int alarmKey;

  final String wakeId;

  bool get scheduled => code == 'ok';

  Map<String, Object?> toJson() => <String, Object?>{
    'wakeOutcome': code,
    'wakeAlarmKey': alarmKey,
    'wakeId': wakeId,
  };
}

/// 唤醒排程器（**薄**：派生 key + 脱敏 + 转调既有 sink）。
class WakeScheduler {
  WakeScheduler({required this.sink, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  /// 既有 Dart 侧唤醒通道（生产是 `MethodChannelReminderAlarmSink`）。
  final ReminderAlarmSink sink;

  final DateTime Function() _clock;

  /// 已排唤醒的 key 表（取消要用同一个 key，否则取消不到）。
  final Map<String, int> _keysByWakeId = <String, int>{};

  /// 排一次锁屏唤醒。
  ///
  /// [at] 必须在未来：过去的时刻系统会**立刻**投递，用户看到一条「刚刚」的
  /// 卡而他没有在等它——`TaskAlarmChannel` 也会以 `trigger-at-past` 拒掉，
  /// 这里先判是为了给出**我们自己的**稳定码，不把原生拒绝当唯一出口。
  /// [alarmKind] 见 [AlarmKind]：决定到点起不起 Activity（本文件只透传，
  /// 不解释它）。**必填**，理由与 `ReminderAlarmSink.schedule` 同。
  Future<WakeScheduleResult> schedule({
    required DateTime at,
    required String reason,
    required String alarmKind,
    String? taskId,
    String? wakeId,
    DateTime? now,
  }) async {
    final DateTime baseline = now ?? _clock();
    final String id = wakeId ?? 'wake:${taskId ?? reason}';
    if (!at.isAfter(baseline)) {
      return WakeScheduleResult(
        code: 'past-time',
        alarmKey: keyFor(id),
        wakeId: id,
      );
    }
    final int key = keyFor(id);
    _keysByWakeId[id] = key;
    // **redaction 前置**（§7.8.5 PR2）：标题与正文在离开 Dart 之前就脱敏。
    final ({RedactedText title, RedactedText body}) redacted =
        LockScreenRedactor.redactOccurrence(
          title: reason,
          body: taskId == null ? reason : '任务 $taskId',
        );
    final String code = await sink.schedule(
      alarmKey: key,
      triggerAt: at,
      // 锁屏卡只认稳定 ID，不带正文（§7.8.6）。
      occurrenceId: id,
      title: redacted.title.text,
      body: redacted.body.text,
      alarmKind: alarmKind,
    );
    return WakeScheduleResult(
      code: code == 'ok' ? 'ok' : 'sink:$code',
      alarmKey: key,
      wakeId: id,
    );
  }

  /// 取消一次已排唤醒（没排过也无害——`sink.cancel` 的承诺）。
  Future<void> cancel(String wakeId) async {
    final int key = _keysByWakeId.remove(wakeId) ?? keyFor(wakeId);
    await sink.cancel(alarmKey: key);
  }

  /// 由 wakeId 派生**负数** alarmKey（区间证明见文件头）。
  ///
  /// Kotlin 用 `Int.rem`（保留被除数符号），故 `-x % 100000 == -x`，
  /// 得到 `alarmId = 200000 - x`，永远落在任务闹钟区间之下。
  static int keyFor(String wakeId) {
    // hashCode 可能是负的，先取绝对值再落 1..90000，保证结果严格为负。
    final int magnitude = wakeId.hashCode.abs() % 90000 + 1;
    return -magnitude;
  }
}
