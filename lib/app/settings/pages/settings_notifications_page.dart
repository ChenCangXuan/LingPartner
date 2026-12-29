/// Settings → 通知与提醒. Four existing controls with different scopes.
library;

import '../../../widgets/common/app_date_time_picker.dart';

import 'dart:async';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../../business/logical_day.dart';
import '../../../business/task_time.dart' show ReminderDefaults;
import '../../../core/extensions/context_extension.dart';
import '../../../core/partner/companion_profile.dart';
import '../../../core/providers/app_providers.dart' show SharedPreferencesCache;
import '../../../core/settings/logical_day_settings_provider.dart'
    show kLogicalDayStartHourPrefKey;
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/settings_home_tokens.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../data/memory/persona_settings_store.dart';
import '../../../data/outreach_quiet_hours_store.dart';
import '../../../data/partner_data_layer.dart' show PartnerDataLayer;
import '../../../devtest/automation_keys.dart';
import '../../../observe/redaction.dart' show ExcludedTimeWindow;
import '../../../present/overlay_presence_control.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_input.dart';
import '../../runtime/app_runtime_container.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';
import 'quick_chat_wake_card.dart';
import 'todo_creation_row.dart';
import '../../../bootstrap/edition_ports.dart';
import 'wake_preview_card.dart';

part 'settings_notification_parts.dart';

/// 改完提醒默认值之后的重排结果。
///
/// 三值而不是布尔：`skipped` 是**正确的跳过**（服务还没装好，或者写入与重排
/// 之间切了伙伴），把它和 `failed` 混成一个 false，日志里就分不出「没轮到」
/// 与「试了没成」。
enum ReminderRescheduleOutcome {
  /// 已经按新设置重排完既有提醒。
  ok,

  /// 没有重排（没有可用服务，或当前绑定的已不是写入的那位伙伴）。
  skipped,

  /// 试过但没成：设置已落库，提醒要等下一次冷启动才跟上。
  failed,
}

class SettingsNotificationsPage extends StatefulWidget {
  const SettingsNotificationsPage({
    super.key,
    this.personaSettingsStore,
    this.quietHoursStore,
    this.personaKey,
    this.overlayController,
    this.clock,
    this.reminderReschedule,
  });

  final PersonaSettingsStore? personaSettingsStore;
  final OutreachQuietHoursStore? quietHoursStore;
  final String? personaKey;
  final OverlayPresenceController? overlayController;
  final DateTime Function()? clock;

  /// 写入成功后的重排入口：给写入的那位伙伴键，返回结果码。
  ///
  /// 提醒默认值改了却不重排，已经排进系统的那条闹钟还按旧提前量响——
  /// 用户看到「已保存」，实际要到下一次冷启动才生效。测试注入替身，
  /// 生产默认走进程级提醒服务。
  final Future<ReminderRescheduleOutcome> Function(String personaKey)?
  reminderReschedule;

  @override
  State<SettingsNotificationsPage> createState() =>
      SettingsNotificationsPageState();
}

/// Only this screen uses this FIFO. A write accepted by a page may finish
/// after its route is gone; a new page must read after it, not race it.
Future<void>? _acceptedSettingsWrite;

Future<T> _afterNotificationSettings<T>(Future<T> Function() action) async {
  // Only an in-flight write holds this short page-local lease. Never retain
  // a completed future just to coordinate the next page.
  while (true) {
    final earlier = _acceptedSettingsWrite;
    if (earlier == null) break;
    await earlier;
  }
  final release = Completer<void>.sync();
  _acceptedSettingsWrite = release.future;
  try {
    return await action();
  } finally {
    _acceptedSettingsWrite = null;
    release.complete();
  }
}

class SettingsNotificationsPageState extends State<SettingsNotificationsPage> {
  static const List<int> _leadOptions = <int>[0, 5, 10, 15, 30, 60];
  static const List<String> _alldayOptions = <String>[
    '08:00',
    '09:00',
    '10:00',
    '12:00',
    '18:00',
    '20:00',
  ];

  ReminderDefaults _defaults = ReminderDefaults.standard;
  OverlayPresenceState? _overlay;
  List<ExcludedTimeWindow>? _windows;
  DateTime? _checkedAt;
  String? _leadNotice;
  String? _alldayNotice;
  String? _quietNotice;
  String? _overlayNotice;
  String? _dayNotice;
  bool _ready = false;
  bool _reminderKnown = false;
  bool _busy = false;
  bool _picking = false;
  int _loadEpoch = 0;
  int _overlayEpoch = 0;

  PersonaSettingsStore? get _store {
    final injected = widget.personaSettingsStore;
    if (injected != null) return injected;
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return null;
    return PersonaSettingsStore(
      personasRoot: p.join(layer.filesDir, 'personas'),
      jail: layer.jail,
    );
  }

  OutreachQuietHoursStore get _quietStore =>
      widget.quietHoursStore ?? OutreachQuietHoursStore();

  OverlayPresenceController get _presence =>
      widget.overlayController ?? overlayPresenceController;

  DateTime _now() => widget.clock?.call() ?? DateTime.now();

  String? get _personaKey {
    final explicit = widget.personaKey;
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null || layer.personaKeys.isEmpty) return null;
    return CompanionProfileStore.resolveActiveKey(layer.personaKeys);
  }

  @override
  void initState() {
    super.initState();
    _presence.listenable.addListener(_onPresence);
    activeCompanionNotifier.addListener(_onPersona);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant SettingsNotificationsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.overlayController != oldWidget.overlayController) {
      (oldWidget.overlayController ?? overlayPresenceController).listenable
          .removeListener(_onPresence);
      _presence.listenable.addListener(_onPresence);
    }
    if (widget.personaKey != oldWidget.personaKey ||
        widget.overlayController != oldWidget.overlayController ||
        widget.personaSettingsStore != oldWidget.personaSettingsStore ||
        widget.quietHoursStore != oldWidget.quietHoursStore) {
      _onPersona();
    }
  }

  @override
  void dispose() {
    activeCompanionNotifier.removeListener(_onPersona);
    _presence.listenable.removeListener(_onPresence);
    super.dispose();
  }

  void _onPersona() {
    if (!mounted) return;
    setState(() {
      _ready = false;
      _leadNotice = null;
      _alldayNotice = null;
      _dayNotice = null;
    });
    unawaited(_load());
  }

  void _onPresence() {
    if (!mounted) return;
    ++_overlayEpoch;
    setState(
      () => _overlay = OverlayPresenceController.asReportedSettingsState(
        _presence.value,
      ),
    );
  }

  Future<void> _load({bool refreshQuiet = false, bool retry = false}) async {
    if ((refreshQuiet || retry) && mounted) setState(() => _ready = false);
    final epoch = ++_loadEpoch;
    final key = _personaKey;
    final store = _store;
    final quiet = _quietStore;
    if (_acceptedSettingsWrite case final earlier?) {
      await earlier;
    }
    if (!mounted || epoch != _loadEpoch) return;
    ReminderDefaults? defaults;
    List<ExcludedTimeWindow>? windows;
    try {
      if (key != null && store != null) {
        defaults = await store.readReminderDefaults(key);
      }
    } catch (_) {
      // Ordinary store-level default fallbacks keep their old meaning.
    }
    try {
      windows = await quiet.readForSettings(refresh: refreshQuiet);
    } catch (_) {
      // A broken table is unknown, never an empty table to overwrite.
    }
    if (!mounted || epoch != _loadEpoch || key != _personaKey) return;
    setState(() {
      _defaults = defaults ?? ReminderDefaults.standard;
      _reminderKnown = defaults != null;
      _windows = windows;
      _checkedAt = windows == null ? null : _now();
      if (refreshQuiet && windows != null) _quietNotice = null;
      _ready = true;
    });
    unawaited(_refreshOverlay());
  }

  Future<void> _refreshOverlay() async {
    final epoch = ++_overlayEpoch;
    OverlayPresenceState? value;
    try {
      value = await _presence.readForSettings();
    } catch (_) {
      // This optional native read never blocks the other settings.
    }
    if (mounted && epoch == _overlayEpoch) setState(() => _overlay = value);
  }

  Future<T?> _choose<T>(Future<T?> Function() open) async {
    if (_busy || _picking || !_ready) return null;
    _picking = true;
    try {
      return await open();
    } finally {
      _picking = false;
    }
  }

  Future<void> _transact(Future<VoidCallback> Function() work) async {
    if (!mounted || _busy || !_ready) return;
    setState(() => _busy = true);
    try {
      final apply = await _afterNotificationSettings(work);
      if (mounted) setState(apply);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveReminder(
    String? target, {
    int? lead,
    String? allDay,
  }) async {
    final store = _store;
    if (!mounted ||
        !_reminderKnown ||
        target == null ||
        target != _personaKey ||
        store == null) {
      return;
    }
    await _transact(() async {
      ReminderDefaults? written;
      String result;
      try {
        final live = await store.readReminderDefaults(target);
        final next = ReminderDefaults(
          timedLeadMinutes: lead ?? live.timedLeadMinutes,
          alldayTime: allDay ?? live.alldayTime,
        );
        result = await store.writeReminderDefaults(target, next);
        if (result == 'ok') written = next;
      } catch (_) {
        result = 'io-error';
      }
      // **重排只跟着「真的写进去了」走**：写失败时按旧设置重排一遍，只会把
      // 已经排好的闹钟按同一份旧默认值重算一次，白折腾还可能碰掉在屏的卡。
      ReminderRescheduleOutcome reschedule = ReminderRescheduleOutcome.skipped;
      if (written != null) {
        reschedule = await _rescheduleReminders(target);
      }
      // 两件事分开说：写失败是「没保存」，重排失败是「保存了但这轮没跟上」。
      // 后者绝不能报成保存失败——用户会以为设置没生效而反复点，而库里其实
      // 已经是新值了。
      final notice = switch (result) {
        'ok' =>
          reschedule == ReminderRescheduleOutcome.failed
              ? '已保存，提醒会在下次打开时按新设置重排。'
              : '已保存',
        'invalid' => '这个时间不能保存，请重新选择。',
        'path-denied' => '当前伙伴的设置暂时不可写。',
        _ => '保存失败，请重试。',
      };
      return () {
        if (target != _personaKey) return;
        if (written != null) _defaults = written;
        if (lead != null) {
          _leadNotice = notice;
        } else {
          _alldayNotice = notice;
        }
      };
    });
  }

  /// 按写入的那位伙伴重排既有提醒。
  ///
  /// **伙伴是在这里重新读的**，不是用进入页面时的那份：写入是异步的，期间
  /// 用户可能已经切到别的伙伴。拿旧键去重排等于用甲的新设置改乙的闹钟，
  /// 而单条任务的自定义提前量属于任务本身，重排只重建「该排哪些」，不改它。
  ///
  /// 进程级单例按活跃人格装配（见启动装配），所以绑定对不上时**什么都不做**
  /// 比「照着重排一遍」安全：那会把另一个伙伴的账本按这一份设置洗一遍。
  Future<ReminderRescheduleOutcome> _rescheduleReminders(String written) async {
    if (written != _personaKey) return ReminderRescheduleOutcome.skipped;
    final override = widget.reminderReschedule;
    if (override != null) {
      try {
        return await override(written);
      } catch (_) {
        return ReminderRescheduleOutcome.failed;
      }
    }
    final service = AppRuntimeContainer.instance.reminderService;
    if (service == null) return ReminderRescheduleOutcome.skipped;
    // **绑定核对交给服务**：页面读到的活跃伙伴与装配那一刻可能已经不同，
    // 而只有服务知道自己是按谁装配的。两边各判一次会出现「页面认为该重排、
    // 服务却按别人算」的空档。这里把**写入时捕获的**伙伴交上去，让它对。
    try {
      final report = await service.onSettingsChanged(
        now: _now(),
        personaKey: written,
      );
      // 绑定对不上时服务原样返回（不排不撤），这一轮就是正确的跳过。
      if (report.skipped.containsKey('persona-mismatch')) {
        return ReminderRescheduleOutcome.skipped;
      }
      // 两种失败都要算没重排成功：账本没写成，或者账本写了但系统闹钟没排上。
      // 只看前者会让「保存成功」在系统拒绝排闹钟时照样报好——用户以为改好了。
      return report.ok
          ? ReminderRescheduleOutcome.ok
          : ReminderRescheduleOutcome.failed;
    } catch (_) {
      return ReminderRescheduleOutcome.failed;
    }
  }

  /// Existing test and automation helper; UI users open the full choices.
  Future<void> writeLead() => _saveReminder(
    _personaKey,
    lead:
        _leadOptions[(_leadOptions.indexOf(_defaults.timedLeadMinutes) + 1) %
            _leadOptions.length],
  );

  Future<void> writeAllday() => _saveReminder(
    _personaKey,
    allDay:
        _alldayOptions[(_alldayOptions.indexOf(_defaults.alldayTime) + 1) %
            _alldayOptions.length],
  );

  Future<void> _pickLead() async {
    final origin = _personaKey;
    final picked = await _choose(
      () => _optionDialog<int>(context, '提醒提前量', '选中即保存。', <int, String>{
        for (final value in _leadOptions) value: _leadText(value),
      }, selected: _defaults.timedLeadMinutes),
    );
    if (mounted && picked != null) await _saveReminder(origin, lead: picked);
  }

  Future<TimeOfDay?> _clockDialog(TimeOfDay initial, String title) {
    final size = MediaQuery.sizeOf(context);
    final shortLandscape =
        MediaQuery.orientationOf(context) == Orientation.landscape &&
        size.height < AppSpacing.space16 * 7;
    final body = PartnerTypography.bodySmall;
    final narrowLargeText =
        size.width <= 360 &&
        MediaQuery.textScalerOf(context).scale(body) >= body * 1.5;
    if (shortLandscape || narrowLargeText) {
      // A short AppShell branch loses the tab bar's height as well as the
      // keyboard. Keep this dialog only at the existing root dialog level.
      final root = Navigator.of(context, rootNavigator: true);
      return AppCenterDialog.showBuilder<TimeOfDay>(
        root.context,
        builder: (_) => _CompactClockPicker(initial, title),
      );
    }
    return AppTimePicker.show(context, initialTime: initial, title: title);
  }

  Future<void> _pickAllday() async {
    final origin = _personaKey;
    final parts = _defaults.alldayTime.split(':');
    final picked = await _choose(
      () => _clockDialog(
        TimeOfDay(hour: int.parse(parts.first), minute: int.parse(parts.last)),
        '全天任务几点提醒',
      ),
    );
    if (mounted && picked != null) {
      await _saveReminder(
        origin,
        allDay: _clock(picked.hour * 60 + picked.minute),
      );
    }
  }

  Future<void> _addWindow() async {
    if (_windows == null) return;
    final interval = await _choose(() async {
      final start = await _clockDialog(
        const TimeOfDay(hour: 22, minute: 0),
        '免打扰从几点开始',
      );
      if (!mounted || start == null) return null;
      final end = await _clockDialog(
        const TimeOfDay(hour: 8, minute: 0),
        '免打扰到几点结束',
      );
      if (!mounted || end == null) return null;
      return ExcludedTimeWindow(
        startMinutesOfDay: start.hour * 60 + start.minute,
        endMinutesOfDay: end.hour * 60 + end.minute,
      );
    });
    if (!mounted || interval == null) return;
    if (!interval.isValid) {
      setState(() => _quietNotice = '开始与结束不能是同一时间。');
      return;
    }
    await _saveWindow(interval, add: true);
  }

  Future<void> _removeWindow(ExcludedTimeWindow interval) async {
    final accepted = await _choose(
      () => AppConfirmDialog.show(
        context,
        title: '删除免打扰时段',
        content: '删除 ${_windowText(interval)}？',
        confirmLabel: '删除',
        destructive: true,
        irreversible: true,
      ),
    );
    if (mounted && accepted == true) await _saveWindow(interval, add: false);
  }

  Future<void> _saveWindow(
    ExcludedTimeWindow interval, {
    required bool add,
  }) async {
    final store = _quietStore;
    await _transact(() async {
      try {
        final live = await store.readForSettings(refresh: true);
        bool matches(ExcludedTimeWindow w) =>
            w.startMinutesOfDay == interval.startMinutesOfDay &&
            w.endMinutesOfDay == interval.endMinutesOfDay;
        final exists = live.any(matches);
        if (add == exists) {
          return () {
            _windows = live;
            _checkedAt = _now();
            _quietNotice = add ? '这一段已经设过了。' : '该时段已不在列表中。';
          };
        }
        final next = add
            ? <ExcludedTimeWindow>[...live, interval]
            : live.where((w) => !matches(w)).toList();
        if (await store.writeForSettings(next)) {
          return () {
            _windows = next;
            _checkedAt = _now();
            _quietNotice = add ? '已添加时段' : '已删除时段';
          };
        }
      } catch (_) {
        // The native disk/cache state is not known; do not retry a mutation.
      }
      return () {
        _windows = null;
        _checkedAt = null;
        _quietNotice = '未能确认保存，请重新读取时段。';
      };
    });
  }

  Future<void> _pickOverlayQuiet() async {
    final picked = await _choose(
      () => _optionDialog<_QuietPreset>(
        context,
        '暂停悬浮气泡',
        '仍可打开对话，暂停不会修改任务提醒。',
        <_QuietPreset, String>{
          _QuietPreset.halfHour: '30 分钟',
          _QuietPreset.hour: '1 小时',
          _QuietPreset.twoHours: '2 小时',
          _QuietPreset.morning: '到下一次早上 8 点',
          _QuietPreset.resume: '立即恢复冒泡',
        },
      ),
    );
    if (!mounted || picked == null) return;
    final controller = _presence;
    ++_overlayEpoch;
    await _transact(() async {
      final requestEpoch = _overlayEpoch;
      OverlayPresenceState? observed;
      bool confirmed = false;
      try {
        final now = _now();
        final minutes = picked.minutes(now);
        observed = await controller.requestQuietForSettings(minutes);
        if (minutes == null) {
          confirmed = observed?.mode == OverlayPresenceMode.companion;
        } else {
          final expected = now.add(Duration(minutes: minutes));
          final deadline = observed?.untilEpochMs;
          confirmed =
              observed?.mode == OverlayPresenceMode.quiet &&
              deadline != null &&
              deadline.difference(expected).inSeconds.abs() <= 30;
        }
      } catch (_) {
        // Do not claim a state change on an absent or malformed native reply.
      }
      return () {
        if (requestEpoch == _overlayEpoch) _overlay = observed;
        _overlayNotice = confirmed ? null : '已发出请求，暂未确认悬浮气泡状态。';
      };
    });
  }

  /// Runtime changes first (existing semantics). Report persistence separately.
  Future<void> writeLogicalDayStartHour(int hour) async {
    if (hour < 0 || hour > 23) return;
    final store = _store;
    final key = _personaKey;
    await _transact(() async {
      bool prefsSaved = false;
      bool personaSaved = false;
      try {
        LogicalDay.setCurrentStartHour(hour);
        AppRuntimeContainer.instance.dayCloseCoordinator?.reschedule();
        final prefs = SharedPreferencesCache.instance;
        if (prefs != null) {
          prefsSaved =
              await prefs.setInt(kLogicalDayStartHourPrefKey, hour) &&
              prefs.getInt(kLogicalDayStartHourPrefKey) == hour;
        }
        if (store != null && key != null) {
          personaSaved =
              (await store.writeLogicalDay(
                    key,
                    LogicalDaySettings(dayStartHour: hour),
                  )) ==
                  'ok' &&
              (await store.readLogicalDay(key)).effectiveStartHour == hour;
        }
      } catch (_) {
        // Existing sequence. Do not roll back a running change on a disk error.
      }
      return () {
        if (key != _personaKey) return;
        _dayNotice = prefsSaved && personaSaved
            ? '已保存，只影响之后的日期归属。'
            : !prefsSaved
            ? '运行值如上，暂未确认重启后会保留。'
            : '已保存设备设置，但未确认写入当前伙伴的文件。';
      };
    });
  }

  Future<void> _pickLogicalDay() async {
    final origin = _personaKey;
    final picked = await _choose(
      () => _optionDialog<int>(
        context,
        '每天几点换日',
        '改变之后的日期归属，不重排历史。',
        <int, String>{
          for (int hour = 0; hour <= 8; hour++) hour: _dayText(hour),
        },
        selected: LogicalDay.currentSettings.effectiveStartHour,
      ),
    );
    if (mounted && picked != null && origin == _personaKey) {
      await writeLogicalDayStartHour(picked);
    }
  }

  @override
  Widget build(BuildContext context) => _buildNotificationPage(this);
}
