part of 'night_sleep_binding.dart';

const _control = MethodChannel('dshpartner/night_sleep_control');

class _NightControl extends StatefulWidget {
  const _NightControl();
  @override
  State<_NightControl> createState() => _NightControlState();
}

class _NightControlState extends State<_NightControl>
    with WidgetsBindingObserver {
  NightPlan _draft = NightPlan(
    numberIds: const [],
    restoreTime: const TimeOfDay(hour: 7, minute: 0),
    remindMissed: true,
  );
  late final _state = ValueNotifier(
    NightSleepView(revision: '', plan: _draft, phase: NightPhase.checking),
  );
  var _epoch = 0;
  Timer? _expiry;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _expiry?.cancel();
    _state.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refresh());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      ++_epoch;
      _state.value = NightSleepView(revision: '', plan: _draft);
    }
  }

  Future<Map<Object?, Object?>> _call(String name, [Object? args]) async {
    final response = await _control
        .invokeMapMethod<Object?, Object?>(name, args)
        .timeout(const Duration(seconds: 8));
    if (response == null) throw StateError('未收到手机的确认');
    return response;
  }

  Future<void> _fix(String name) async {
    final response = await _call(name);
    if (mounted &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      await _refresh(
        notice: response['ok'] == false ? '没能打开系统设置，请手动核对权限。' : null,
      );
    }
  }

  Future<void> _apply(NightSleepView current, {required bool end}) async {
    if (!identical(current, _state.value) || !current.unlocked) return;
    final revision = current.revision;
    final args = <String, Object>{'revision': revision};
    if (!end) {
      if (!current.ready) return;
      final time = current.plan.restoreTime!;
      final now = DateTime.now();
      var expiry = DateTime(
        now.year,
        now.month,
        now.day,
        time.hour,
        time.minute,
      );
      if (!expiry.isAfter(now)) {
        expiry = DateTime(
          now.year,
          now.month,
          now.day + 1,
          time.hour,
          time.minute,
        );
      }
      args.addAll({
        'ids': current.plan.numberIds.toList(),
        'restoreAtMillis': expiry.millisecondsSinceEpoch,
        'remindMissed': current.plan.remindMissed,
      });
    }
    try {
      final reply = await _call(end ? 'end' : 'start', args);
      if (!mounted) return;
      await _refresh(
        notice: reply['problem'] as String?,
        ending: end ? revision : null,
        starting: end ? null : revision,
      );
    } on Object {
      if (mounted) {
        await _refresh(
          ending: end ? revision : null,
          starting: end ? null : revision,
          notice: '手机未返回结果，已重新核对当前状态。',
        );
      }
    }
  }

  Future<void> _refresh({
    String? notice,
    String? ending,
    String? starting,
  }) async {
    final epoch = ++_epoch;
    final old = _state.value;
    bool current() => mounted && epoch == _epoch;
    _expiry?.cancel();
    try {
      final checks = await _inspect().timeout(const Duration(seconds: 5));
      if (!current()) return;
      if (checks['unlocked'] != true) {
        _state.value = NightSleepView(revision: '', plan: _draft);
        return;
      }
      final data = await _call('status');
      if (!current()) return;
      if (data['ok'] != true) throw StateError('无法读取安睡状态');
      final active = data['active'] == true;
      final role = data['role'] as Map?;
      final hasRole = role?['held'] == true;
      final contacts = data['contacts'] == true;
      final restore = data['restoreAtMillis'] as int?;
      final planId = data['revision'] as String?;
      if (active && (restore == null || planId == null)) {
        throw StateError('安排不完整');
      }
      final ended = data['lastEnded'] as Map?;
      final wasActive =
          old.phase == NightPhase.active ||
          old.phase == NightPhase.recoveryNeeded;
      final endedId = ending ?? (wasActive ? old.revision : null);
      final restored =
          !active &&
          endedId != null &&
          (ended?['revision'] == endedId ||
              (planId == endedId &&
                  restore != null &&
                  restore <= DateTime.now().millisecondsSinceEpoch));
      if (active) {
        final until = DateTime.fromMillisecondsSinceEpoch(restore!);
        _draft = NightPlan(
          numberIds: (data['ids'] as List).cast<String>(),
          restoreTime: TimeOfDay.fromDateTime(until),
          remindMissed: data['remindMissed'] == true,
        );
        _expiry = Timer(
          until.difference(DateTime.now()) + const Duration(seconds: 1),
          () => unawaited(_refresh()),
        );
      }
      final selected =
          (data['choices'] as List?)?.whereType<Map>() ?? const <Map>[];
      final records = (data['records'] as List?)?.whereType<Map>();
      NightFinding fact(bool? ok, [String? detail]) => NightFinding(
        ok == null
            ? NightVerdict.unknown
            : ok
            ? NightVerdict.passed
            : NightVerdict.blocked,
        detail: detail,
      );
      _state.value = NightSleepView(
        unlocked: true,
        plan: _draft,
        revision: active
            ? planId!
            : restored
            ? endedId
            : const Uuid().v4(),
        phase: active
            ? NightPhase.active
            : restored
            ? NightPhase.restored
            : NightPhase.draft,
        choices: [
          for (final row in selected)
            NightFamilyNumber(
              id: row['id'] as String,
              name: row['name'] as String,
              suffix: row['suffix'] as String,
            ),
        ],
        missed: records == null
            ? null
            : [
                for (final r in records)
                  NightMissedCall(
                    id: r['id'] as String,
                    numberId: r['numberId'] as String,
                    occurredAt: DateTime.fromMillisecondsSinceEpoch(
                      r['occurredAtMillis'] as int,
                    ),
                    reminderNote: r['note'] as String?,
                  ),
              ],
        findings: {
          NightCheck.calls: fact(
            checks['voiceCapable'] == true && checks['airplaneMode'] == false,
            '请检查通话和飞行模式，安睡不会更改网络。',
          ),
          NightCheck.family: fact(contacts, '仅在手机上核对号码，不改变联系人星标。'),
          NightCheck.ringing: fact(
            checks['ringAudible'] == true && data['unfiltered'] == true,
            '请保留可听铃声并检查勿扰。安睡不会改动音量。',
          ),
          NightCheck.exceptions: fact(
            hasRole,
            role?['available'] == true
                ? '选择灵伙伴会替换当前的来电筛选服务。结束后可在系统设置里切换。'
                : '此设备不支持按号码筛选来电。',
          ),
          NightCheck.vibration: fact(hasRole, '向系统请求静音。部分机型仍可能振动，部分隐藏号码仍会响铃。'),
          NightCheck.missedCalls: fact(
            data['callLogAccess'] == true && data['phoneStateAccess'] == true,
            '仅为核对未接来电使用通话记录和电话状态。',
          ),
          NightCheck.notifications: fact(data['notifications'] as bool?),
          NightCheck.timer: fact(data['exactAlarms'] as bool?),
          NightCheck.offline: fact(true),
        },
        notice:
            notice ??
            (starting != null && planId != starting
                ? '未能确认这次开启，请核对当前安排。'
                : null),
        restoreNote: restored ? '已停止筛选。手机的网络和铃声音量保持原样。' : null,
      );
    } on Object {
      if (!current()) return;
      _state.value = NightSleepView(
        unlocked: old.unlocked,
        plan: _draft,
        revision: old.revision,
        phase: ending != null || old.phase == NightPhase.active
            ? NightPhase.recoveryNeeded
            : NightPhase.startUnconfirmed,
        notice: '未能读取手机状态，请解锁后再检查。',
      );
    }
  }

  @override
  Widget build(BuildContext context) => NightSleepPage(
    state: _state,
    actions: NightSleepActions(
      onCheck: (_) => _refresh(),
      onUnlock: (_) => _refresh(),
      onSaveAndCheck: (_, plan) async {
        _draft = plan;
        await _refresh();
      },
      onRefreshMissed: (_) => _refresh(),
      onVerifyRecovery: (_) => _refresh(),
      onEnable: (view) => _apply(view, end: false),
      onEnd: (view) => _apply(view, end: true),
      fixes: {
        NightCheck.family: (_) => _fix('contacts'),
        NightCheck.ringing: (_) => _fix('sound'),
        NightCheck.exceptions: (_) => _fix('role'),
        NightCheck.missedCalls: (_) => _fix('requestCallLog'),
        NightCheck.notifications: (_) => _fix('openSettings'),
        NightCheck.timer: (_) => _fix('timer'),
      },
    ),
  );
}
