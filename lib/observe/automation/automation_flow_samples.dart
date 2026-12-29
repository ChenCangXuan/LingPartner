/// 两条可直接运行的多步自动化样例，以及通知整理的纯逻辑。
///
/// 样例只定义结构与文案，不读写磁盘、不调平台通道。真正的通知、收集与
/// 执行端口由启动装配层注入，便于用合成事件验证分支、去重与次数上限。
library;

import 'automation_flow.dart';
import 'automation_flow_executor.dart';

const String kKeyReminderSampleId = 'sample_key_reminder';
const String kParcelDigestSampleId = 'sample_parcel_digest';

/// 工作日 08:20 拿钥匙：含首次最多三次，确认或离家即停。
AutomationFlow buildKeyReminderFlow({
  String flowId = kKeyReminderSampleId,
  String nowIso = '',
  int minuteOfDay = 8 * 60 + 20,
  List<int> weekdays = const <int>[1, 2, 3, 4, 5],
  bool enabled = true,
}) {
  return AutomationFlow(
    flowId: flowId,
    revision: 1,
    name: '出门前拿钥匙',
    enabled: enabled,
    targetDevice: 'local',
    timeZone: 'local',
    trigger: AutomationFlowTrigger(
      kind: AutomationFlowTriggerKinds.clock,
      minuteOfDay: minuteOfDay,
      weekdays: weekdays,
    ),
    startStepId: 'notify_key',
    // 首轮 + 两轮重试 = 最多三次。等待步骤后仍未确认就再提醒一次。
    maxLoops: 2,
    totalTimeoutSeconds: 30 * 60,
    resumeOnReboot: false,
    createdAt: nowIso,
    updatedAt: nowIso,
    origin: 'sample',
    steps: const <AutomationFlowStep>[
      AutomationFlowStep(
        stepId: 'notify_key',
        kind: AutomationFlowStepKinds.notify,
        label: '提醒拿钥匙',
        params: <String, Object?>{
          'title': '出门前拿钥匙',
          'body': '记得带上钥匙。可在手机安排里点“拿到了”或“已离家”结束今天的提醒。',
          'tag': 'key_reminder',
        },
      ),
      AutomationFlowStep(
        stepId: 'wait_key',
        kind: AutomationFlowStepKinds.wait,
        label: '等五分钟再确认',
        params: <String, Object?>{'seconds': 300},
        onSuccess: 'branch_key',
      ),
      AutomationFlowStep(
        stepId: 'branch_key',
        kind: AutomationFlowStepKinds.branch,
        label: '已确认或已离家？',
        params: <String, Object?>{
          'source': 'variable',
          'key': 'ack.confirmed',
          'op': 'isTrue',
          'onTrue': 'end_key',
          'onFalse': 'loop_key',
          'onUnknown': 'loop_key',
        },
      ),
      AutomationFlowStep(
        stepId: 'loop_key',
        kind: AutomationFlowStepKinds.loop,
        label: '还没确认就再提醒',
        params: <String, Object?>{'target': 'notify_key'},
      ),
      AutomationFlowStep(
        stepId: 'end_key',
        kind: AutomationFlowStepKinds.end,
        label: '结束',
        params: <String, Object?>{'reason': 'confirmed_or_left_home'},
      ),
    ],
  );
}

/// 工作日 07:30 汇总前一晚 20:00 以来的取件通知。
AutomationFlow buildParcelDigestFlow({
  String flowId = kParcelDigestSampleId,
  String nowIso = '',
  int minuteOfDay = 7 * 60 + 30,
  List<int> weekdays = const <int>[1, 2, 3, 4, 5],
  bool enabled = true,
}) {
  return AutomationFlow(
    flowId: flowId,
    revision: 1,
    name: '取件通知汇总',
    enabled: enabled,
    targetDevice: 'local',
    timeZone: 'local',
    trigger: AutomationFlowTrigger(
      kind: AutomationFlowTriggerKinds.clock,
      minuteOfDay: minuteOfDay,
      weekdays: weekdays,
    ),
    startStepId: 'collect_parcel',
    maxLoops: 1,
    totalTimeoutSeconds: 10 * 60,
    resumeOnReboot: false,
    createdAt: nowIso,
    updatedAt: nowIso,
    origin: 'sample',
    steps: const <AutomationFlowStep>[
      AutomationFlowStep(
        stepId: 'collect_parcel',
        kind: AutomationFlowStepKinds.collect,
        label: '整理取件通知',
        params: <String, Object?>{
          'sinceHour': 20,
          'maxItems': 8,
          'keywords': <String>['取件', '取货', '驿站', '快递柜', '丰巢', '包裹'],
        },
        onSuccess: 'branch_incomplete',
      ),
      AutomationFlowStep(
        stepId: 'branch_incomplete',
        kind: AutomationFlowStepKinds.branch,
        label: '通知记录是否完整？',
        params: <String, Object?>{
          'source': 'collected',
          'key': 'interrupted',
          'op': 'isTrue',
          'onTrue': 'notify_digest',
          'onFalse': 'branch_empty',
          'onUnknown': 'notify_digest',
        },
      ),
      AutomationFlowStep(
        stepId: 'branch_empty',
        kind: AutomationFlowStepKinds.branch,
        label: '有没有值得提醒的包裹？',
        params: <String, Object?>{
          'source': 'collected',
          'key': 'count',
          'op': 'equals',
          'value': '0',
          'onTrue': 'end_quiet',
          'onFalse': 'notify_digest',
          'onUnknown': 'notify_digest',
        },
      ),
      AutomationFlowStep(
        stepId: 'notify_digest',
        kind: AutomationFlowStepKinds.notify,
        label: '显示取件汇总',
        params: <String, Object?>{
          'title': '取件汇总',
          'body': '{{collected.summary}}',
          'tag': 'parcel_digest',
        },
        onSuccess: 'end_digest',
      ),
      AutomationFlowStep(
        stepId: 'end_digest',
        kind: AutomationFlowStepKinds.end,
        label: '结束',
        params: <String, Object?>{'reason': 'digest_sent'},
      ),
      AutomationFlowStep(
        stepId: 'end_quiet',
        kind: AutomationFlowStepKinds.end,
        label: '没有就不打扰',
        params: <String, Object?>{'reason': 'empty'},
      ),
    ],
  );
}

List<AutomationFlow> sampleAutomationFlows({String nowIso = ''}) =>
    <AutomationFlow>[
      buildKeyReminderFlow(nowIso: nowIso),
      buildParcelDigestFlow(nowIso: nowIso),
    ];

/// 把通知事实整理成一条按驿站列出的取件清单。
///
/// - 同一取件码只留一条；没有取件码时按正文归并。
/// - 今天到期的排在前面，其余按收到时间倒序。
/// - 广告与营销文案丢弃，不进入清单。
/// - 空清单返回空摘要，界面据此不打扰人。
AutomationFlowCollected organizeParcelNotifications(
  List<Map<String, Object?>> records, {
  required DateTime since,
  bool interrupted = false,
  int maxItems = 8,
}) {
  final List<_Parcel> kept = <_Parcel>[];
  final Set<String> seen = <String>{};
  int droppedAds = 0;
  for (final Map<String, Object?> record in records) {
    final String text = '${record['title'] ?? ''} ${record['text'] ?? ''}';
    final DateTime? at = DateTime.tryParse('${record['postedAt'] ?? ''}');
    if (at != null && at.toLocal().isBefore(since)) continue;
    if (_parcelKeywords.hasMatch(text) == false) continue;
    if (_adKeywords.hasMatch(text)) {
      droppedAds++;
      continue;
    }
    final String? code = _pickupCode.firstMatch(text)?.group(1);
    final String key = code ?? text.replaceAll(RegExp(r'\s+'), '').trim();
    if (key.isEmpty || !seen.add(key)) continue;
    kept.add(
      _Parcel(
        station: _stationOf(text),
        code: code,
        dueToday: _dueToday.hasMatch(text),
        postedAt: at?.toLocal(),
        title: '${record['title'] ?? ''}'.trim(),
        app: '${record['app'] ?? ''}'.trim(),
      ),
    );
  }
  kept.sort((_Parcel a, _Parcel b) {
    if (a.dueToday != b.dueToday) return a.dueToday ? -1 : 1;
    final DateTime left = a.postedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    final DateTime right = b.postedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    return right.compareTo(left);
  });
  final List<_Parcel> page = kept.take(maxItems.clamp(1, 20)).toList();
  if (page.isEmpty) {
    return AutomationFlowCollected(
      items: const <Map<String, Object?>>[],
      summary: interrupted ? '通知监听中断，无法确认是否有待取包裹。' : '',
      interrupted: interrupted,
      droppedAds: droppedAds,
    );
  }
  final StringBuffer body = StringBuffer();
  if (interrupted) {
    body.writeln('通知监听中断，内容可能不全。');
  }
  for (int index = 0; index < page.length; index++) {
    final _Parcel parcel = page[index];
    body.write('${index + 1}. ${parcel.station}');
    if (parcel.code != null) body.write(' · 取件码 ${parcel.code}');
    if (parcel.dueToday) body.write(' · 今天到期');
    if (index + 1 < page.length) body.writeln();
  }
  return AutomationFlowCollected(
    items: <Map<String, Object?>>[
      for (final _Parcel parcel in page)
        <String, Object?>{
          'station': parcel.station,
          if (parcel.code != null) 'code': parcel.code,
          'dueToday': parcel.dueToday,
          if (parcel.postedAt != null)
            'postedAt': parcel.postedAt!.toIso8601String(),
          'title': parcel.title,
          'app': parcel.app,
        },
    ],
    summary: body.toString(),
    interrupted: interrupted,
    droppedAds: droppedAds,
  );
}

class _Parcel {
  const _Parcel({
    required this.station,
    required this.code,
    required this.dueToday,
    required this.postedAt,
    required this.title,
    required this.app,
  });

  final String station;
  final String? code;
  final bool dueToday;
  final DateTime? postedAt;
  final String title;
  final String app;
}

final RegExp _pickupCode = RegExp(r'取件码[:：\s]*([0-9A-Za-z\-]{3,12})');
final RegExp _parcelKeywords = RegExp(r'取件|取货|驿站|快递柜|丰巢|包裹');
final RegExp _adKeywords = RegExp(r'广告|促销|优惠|退订|红包|折扣|营销|领券|点击购买');
final RegExp _dueToday = RegExp(r'今天|今日|当天|到期|务必');

String _stationOf(String text) {
  for (final String station in const <String>[
    '菜鸟驿站',
    '丰巢',
    '快递柜',
    '驿站',
    '门卫',
    '前台',
    '超市',
  ]) {
    if (text.contains(station)) return station;
  }
  return '驿站';
}
