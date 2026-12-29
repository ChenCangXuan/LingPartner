part of 'speak_deadline_watch.dart';

/// 某档位的周期跟随阈值（含宽限）。默认档位下三档正好是 10 / 13 / 18 分钟；[baseMinutes]
/// 是用户档位，0（关闭）与 3–30 之外的脏值一律按 [kCycleFollowDefaultBaseMinutes] 兜底。
Duration cycleFollowThresholdFor({
  required int baseMinutes,
  required int cycleStage,
}) {
  final bool inRange =
      baseMinutes >= kCycleFollowMinBaseMinutes &&
      baseMinutes <= kCycleFollowMaxBaseMinutes;
  final int effectiveBase =
      inRange ? baseMinutes : kCycleFollowDefaultBaseMinutes;
  final int stage = cycleStage
      .clamp(0, kCycleFollowMultipliers.length - 1)
      .toInt();
  final int cap = baseMinutes > kCycleFollowBackoffCapMinutes
      ? baseMinutes
      : kCycleFollowBackoffCapMinutes;
  final int expectedMin = (effectiveBase * kCycleFollowMultipliers[stage])
      .round()
      .clamp(1, cap)
      .toInt();
  return Duration(minutes: expectedMin) + kCycleFollowGrace;
}

/// 失期巡检的下一档等待：首失且周期档未到顶给 15 分钟，其余一律 30 分钟稳态（不终止）。
Duration missedOverdueStepFor({
  required int cycleStage,
  required int missedCount,
}) {
  if (missedCount <= 1 && cycleStage < 2) return kOverdueMissedFirstStep;
  return kOverdueMissedSteadyStep;
}

/// 单条在途任务快照（供周期跟随超时兜底判断）。
class ActiveAssignmentSnapshot {
  const ActiveAssignmentSnapshot({
    required this.id,
    required this.kind,
    required this.title,
    required this.baselineAt,
    this.progressSignature,
    this.sessionId,
    this.waitingUser = false,
    this.runningConfirmed = true,
    this.stillActive,
    this.verifyWaitingChild,
    this.hasReported = false,
    this.runningSubagentCount = 0,
    this.waitingChildren = false,
  });
  final String id;

  /// `'local'`（本机任务）或 `'remote'`（远程任务）；两者同一套周期跟随表。
  final String kind;
  final String title;

  /// 最近一次真实汇报落库时刻（没汇报过就是任务创建时刻），**唯一计时锚点**。
  final DateTime baselineAt;

  /// 最近一次实质进展的稳定签名；心跳、重复报告和换说法不改变它。
  ///
  /// 为空时保留旧的按 [baselineAt] 前移计时行为，兼容既有调用方与测试。
  final String? progressSignature;

  /// 是否正在等待用户确认/答复；全部任务结案或等用户时须立即清空待触发状态。
  final bool waitingUser;
  /// 未确认远程在跑时暂停提醒，不把断线当结案，也不把重连当成新任务。
  final bool runningConfirmed;

  /// 最终取用前同步核对连接、宿主运行态和待答项，绝不在收件箱里发请求。
  final bool Function()? stillActive;

  /// 仅到期且仅有失鲜的等待标志时，才按会话只读复核。
  final Future<bool> Function()? verifyWaitingChild;


  /// 对应的根会话 id（远程任务可空；用于按会话级联撤销过期超时状态）。
  final String? sessionId;

  /// 是否已经收到过至少一次真实汇报（决定首见时的起始周期档位）。
  final bool hasReported;

  /// 宿主本次同步得到的运行中子代理数量和等待态。
  final int runningSubagentCount;
  final bool waitingChildren;
}

/// 单条任务的周期跟随状态机。
class _AssignmentCycleState {
  _AssignmentCycleState({
    required this.lastReportAt,
    required this.cycleStage,
    this.progressSignature,
  });

  /// 最近一次真实汇报到达时刻（计时锚点）。
  DateTime lastReportAt;

  /// 最近一次实质进展签名。
  String? progressSignature;

  /// 周期档位 0..2：只进不退，收到新汇报才推进。
  int cycleStage;

  /// 自上次汇报以来已投出几次失期唤醒，以及该任务累计投出的唤醒序号。
  int missedCount = 0;
  int wakeSeq = 0;
  int invalidatedThrough = 0;
  DateTime? nextChildCheck;

  /// 上一次失期唤醒的时刻（`missedCount >= 1` 时的计时锚点）。
  DateTime? lastOverdueWakeAt;
}

String _normalizedText(String? raw) =>
    (raw ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');

const Set<String> _heartbeatStates = <String>{
  'progress',
  'in_progress',
  'in-progress',
  'active',
  'running',
  'working',
};

const Set<String> _activePlanStates = <String>{
  'active',
  'in_progress',
  'in-progress',
  'running',
  'working',
};

String _normalizedProgressState(String? raw) {
  final String state = (raw ?? '').trim().toLowerCase();
  if (state.isEmpty) return '';
  return _heartbeatStates.contains(state) ? 'progress' : state;
}

String _normalizedPlanStatus(String raw) {
  final String status = raw.trim().toLowerCase();
  if (_activePlanStates.contains(status)) return 'active';
  if (status == 'complete' || status == 'completed') return 'done';
  return status;
}

String _canonicalProgressJson(Object? value) {
  if (value is Map) {
    final List<MapEntry<String, Object?>> entries =
        <MapEntry<String, Object?>>[
          for (final MapEntry<Object?, Object?> entry in value.entries)
            MapEntry<String, Object?>(entry.key.toString(), entry.value),
        ]..sort(
          (MapEntry<String, Object?> a, MapEntry<String, Object?> b) =>
              a.key.compareTo(b.key),
        );
    return '{${entries.map((MapEntry<String, Object?> entry) => '${jsonEncode(entry.key)}:${_canonicalProgressJson(entry.value)}').join(',')}}';
  }
  if (value is List) {
    return '[${value.map(_canonicalProgressJson).join(',')}]';
  }
  return jsonEncode(value);
}

({String signature, bool hasPlan}) _normalizedPlanSignature(String? raw) {
  final String text = (raw ?? '').trim();
  if (text.isEmpty || text == 'null') {
    return (signature: '', hasPlan: false);
  }
  try {
    final Object? decoded = jsonDecode(text);
    Object? plan = decoded;
    String workpad = '';
    if (decoded is Map) {
      plan = decoded['plan'];
      workpad = _canonicalProgressJson(decoded['workpad']);
    }
    final List<String> items = <String>[];
    if (plan is List) {
      for (final Object? rawItem in plan) {
        if (rawItem is! Map) continue;
        final String id = (rawItem['id'] ?? '').toString().trim();
        final String text = _normalizedText(rawItem['text']?.toString());
        final String status = _normalizedPlanStatus(
          (rawItem['status'] ?? '').toString(),
        );
        if (status.isEmpty) continue;
        items.add(
          id.isNotEmpty
              ? 'id:$id\u0001$status'
              : 'text:$text\u0001$status',
        );
      }
    }
    items.sort();
    return (
      signature: '${items.join('\u0002')}\u0003$workpad',
      hasPlan: items.isNotEmpty,
    );
  } on FormatException {
    return (signature: text, hasPlan: true);
  }
}

/// 把一条工作线的最新报告压成稳定进度签名。
///
/// 计划有稳定项标识时只比标识与状态，文字换说法不重置；没有计划时才把
/// 规范化摘要纳入比较。阻塞、凭证与目标板变化都算实质变化。
String assignmentProgressSignature({
  String? state,
  String? summary,
  String? planJson,
  String? blocker,
  String? proofJson,
  String? workpadJson,
}) {
  final ({String signature, bool hasPlan}) plan = _normalizedPlanSignature(
    planJson,
  );
  final String proof = _canonicalProgressJson(proofJson);
  final String workpad = _canonicalProgressJson(workpadJson);
  return <String>[
    _normalizedProgressState(state),
    plan.signature,
    _normalizedText(blocker),
    proof,
    workpad,
    if (!plan.hasPlan) _normalizedText(summary),
  ].join('\u001f');
}

/// 一条到期待投的任务，以及一条任务的「参考时刻 + 阈值」。
typedef _DueAssignment = ({
  ActiveAssignmentSnapshot item,
  _AssignmentCycleState state,
  Duration wait,
  Duration elapsed,
  int baseMinutes,
});
typedef _AssignmentThreshold = ({DateTime reference, Duration wait});

/// 每项只保留投递当时的事实；回队时按原工作线重新判断，不能用标题或正文猜归属。
typedef _ReminderPart = ({String id, String body, bool Function() stillDue});

String _receivedAt(DateTime at) =>
    at.toLocal().toIso8601String().substring(0, 19).replaceFirst('T', ' ');

class _OverdueNotice extends AttentionItem implements RecheckableAttentionItem {
  _OverdueNotice(String id, DateTime at, this.parts)
      : super(
          id: id,
          arrivedAt: at,
          kind: AttentionKind.promiseOrSilence,
          text: _body(at, parts),
        );

  final List<_ReminderPart> parts;

  static String _body(DateTime at, List<_ReminderPart> parts) {
    final header = '手机于 ${_receivedAt(at)} 收到核查提醒，涉及 ${parts.length} 条在途任务。'
        '以下为入箱时快照。仅按编号只读核查后简短如实同步，未收到汇报不等于停止工作。';
    final full = '$header\n${parts.map((part) => part.body).join('\n')}';
    if (full.length <= const BatchLimits().itemCharLimit) return full;
    // 过长合批先列全工作线编号，不让前几条长标题挤掉后面的核查对象。
    return '$header 如有截断请以 list_assignments 复核。'
        '工作线：${parts.map((p) => p.id).join('、')}。\n'
        '${parts.map((part) => part.body).join('\n')}';
  }

  @override
  AttentionItem? recheck() {
    final valid = parts.where((p) => p.stillDue()).toList(growable: false);
    if (valid.isEmpty) return null;
    return valid.length == parts.length ? this : _OverdueNotice(id, arrivedAt, valid);
  }
}
