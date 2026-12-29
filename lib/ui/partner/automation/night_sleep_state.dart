import 'package:flutter/material.dart';

/// 只承载这一次安睡的设备回读。未知的检查项和没有接入的动作都不可用。
enum NightPhase {
  draft,
  checking,
  starting,
  startUnconfirmed,
  active,
  restoring,
  recoveryNeeded,
  restored,
}

enum NightCheck {
  calls,
  family,
  ringing,
  exceptions,
  vibration,
  missedCalls,
  notifications,
  timer,
  offline,
}

enum NightVerdict { unknown, passed, blocked, needsConsent }

@immutable
final class NightFinding {
  const NightFinding(this.verdict, {this.detail});

  final NightVerdict verdict;

  /// 设备返回的可展示说明。申请临时响铃时须说明原模式、调整和影响。
  final String? detail;
}

@immutable
final class NightFamilyNumber {
  const NightFamilyNumber({
    required this.id,
    required this.name,
    required this.suffix,
    this.label,
  });

  /// 不含电话号码的本机标识。一个人有多个号码时逐号勾选。
  final String id;
  final String name;
  final String suffix;

  /// 同名、同尾号时供本人辨认的简短备注。
  final String? label;

  bool get usable =>
      id.trim().isNotEmpty &&
      name.trim().isNotEmpty &&
      RegExp(r'^[0-9]{4}$').hasMatch(suffix);

  String get hint => [
    if (label?.trim().isNotEmpty == true) label!.trim(),
    if (usable) '尾号 $suffix' else '号码待核对',
  ].join(' · ');
}

@immutable
final class NightPlan {
  NightPlan({
    required Iterable<String> numberIds,
    required this.restoreTime,
    required this.remindMissed,
  }) : numberIds = Set.unmodifiable(numberIds);

  final Set<String> numberIds;

  /// 目标手机的早晨时间。所属日期、时区和能否按时恢复由手机核实。
  final TimeOfDay? restoreTime;
  final bool remindMissed;
}

@immutable
final class NightMissedCall {
  const NightMissedCall({
    required this.id,
    required this.numberId,
    required this.occurredAt,
    this.canSnooze = false,
    this.reminderNote,
  });

  /// 只接收已匹配的家人未接。每通来电一个标识，提醒状态由手机维护。
  final String id;
  final String numberId;
  final DateTime occurredAt;
  final bool canSnooze;
  final String? reminderNote;
}

@immutable
final class NightSleepView {
  NightSleepView({
    required this.revision,
    required this.plan,
    this.phase = NightPhase.draft,
    this.unlocked = false,
    Iterable<NightFamilyNumber> choices = const [],
    Map<NightCheck, NightFinding> findings = const {},
    Iterable<NightMissedCall>? missed,
    this.notice,
    this.restoreNote,
  }) : choices = List.unmodifiable(choices),
       findings = Map.unmodifiable(findings),
       missed = missed == null ? null : List.unmodifiable(missed);

  /// 由上层绑定设备、规则版本和本次检查。版本变化后旧确认失效。
  final String revision;
  final NightPlan plan;
  final NightPhase phase;
  final bool unlocked;
  final List<NightFamilyNumber> choices;
  final Map<NightCheck, NightFinding> findings;

  /// null 表示没有拿到记录，空列表才表示已确认没有家人未接。
  final List<NightMissedCall>? missed;

  /// 仅限用户能直接阅读的说明，禁止放原始异常、联系人或号码。
  final String? notice;

  /// 设备核实的恢复范围或结果，含手动修改、其他规则和回退未完成的项。
  final String? restoreNote;

  bool get inProgress => switch (phase) {
    NightPhase.checking || NightPhase.starting || NightPhase.restoring => true,
    _ => false,
  };

  bool get showRecords => switch (phase) {
    NightPhase.active ||
    NightPhase.restoring ||
    NightPhase.recoveryNeeded ||
    NightPhase.restored => true,
    _ => false,
  };

  /// 只有本人能核对的唯一号码才可作为选择项，不能按名字猜测。
  late final List<NightFamilyNumber> selectable = _uniqueNumbers(choices);

  static List<NightFamilyNumber> _uniqueNumbers(
    List<NightFamilyNumber> choices,
  ) {
    final ids = <String, int>{};
    final labels = <(String, String), int>{};
    for (final number in choices) {
      final key = (number.name.trim(), number.hint);
      ids[number.id] = (ids[number.id] ?? 0) + 1;
      labels[key] = (labels[key] ?? 0) + 1;
    }
    return List.unmodifiable(
      choices.where(
        (n) =>
            n.usable && ids[n.id] == 1 && labels[(n.name.trim(), n.hint)] == 1,
      ),
    );
  }

  late final List<NightFamilyNumber> selected = List.unmodifiable(
    selectable.where((number) => plan.numberIds.contains(number.id)),
  );

  String? get familyProblem {
    if (plan.numberIds.isEmpty) return '请选出允许响铃的家人和号码。';
    if (selected.length != plan.numberIds.length) {
      return '部分号码缺失或无法区分，请重新核对名单。';
    }
    return null;
  }

  bool get validTime => (plan.restoreTime?.hour ?? 24) < 12;

  Iterable<NightCheck> get requiredChecks => NightCheck.values.where(
    (check) =>
        plan.remindMissed ||
        (check != NightCheck.missedCalls && check != NightCheck.notifications),
  );

  NightFinding finding(NightCheck check) {
    if (check == NightCheck.family && familyProblem != null) {
      return NightFinding(NightVerdict.blocked, detail: familyProblem);
    }
    if (check == NightCheck.timer && !validTime) {
      return const NightFinding(NightVerdict.blocked, detail: '请选择早晨的恢复时间。');
    }
    return findings[check] ?? const NightFinding(NightVerdict.unknown);
  }

  NightCheck? get firstProblem {
    final gaps = requiredChecks.where(
      (c) => finding(c).verdict != NightVerdict.passed,
    );
    return gaps
            .where((c) => finding(c).verdict != NightVerdict.unknown)
            .firstOrNull ??
        gaps.firstOrNull;
  }

  bool get ready =>
      unlocked &&
      revision.trim().isNotEmpty &&
      phase == NightPhase.draft &&
      firstProblem == null;

  /// 未接记录只匹配本次核对过的本机标识，不按尾号或联系人名字查找。
  List<NightMissedCall>? get familyMissed {
    if (!unlocked || !showRecords || missed == null || familyProblem != null) {
      return null;
    }
    final numbers = selected.map((number) => number.id).toSet();
    final seen = <String>{};
    final calls = [
      for (final call in missed!)
        if (numbers.contains(call.numberId) &&
            call.id.trim().isNotEmpty &&
            seen.add(call.id))
          call,
    ]..sort((a, b) => b.occurredAt.compareTo(a.occurredAt));
    return List.unmodifiable(calls);
  }
}

typedef NightAction = Future<void> Function(NightSleepView current);
typedef NightPlanAction = Future<void> Function(
  NightSleepView current,
  NightPlan draft,
);
typedef NightCallAction = Future<void> Function(
  NightSleepView current,
  NightMissedCall call,
);

/// 回调只发起对应动作。上层负责版本校验、权限和防重，结果通过新的视图发布。
/// 未接通的动作保持 null。回调完成本身不证明手机已完成操作。
@immutable
final class NightSleepActions {
  NightSleepActions({
    this.onUnlock,
    this.onCheck,
    this.onSaveAndCheck,
    this.onConsentAndCheck,
    this.onEnable,
    this.onEnd,
    this.onVerifyRecovery,
    this.onRefreshMissed,
    this.onOpenDialer,
    this.onSnooze,
    Map<NightCheck, NightAction> fixes = const {},
  }) : fixes = Map.unmodifiable(fixes);

  final NightAction? onUnlock;
  final NightAction? onCheck;
  final NightPlanAction? onSaveAndCheck;
  final NightAction? onConsentAndCheck;
  final NightAction? onEnable;
  final NightAction? onEnd;
  final NightAction? onVerifyRecovery;
  final NightAction? onRefreshMissed;

  /// 仅打开预填号码的系统拨号页，不直接拨号。
  final NightCallAction? onOpenDialer;

  /// 请求为指定的这一通未接来电延后 10 分钟提醒。
  final NightCallAction? onSnooze;

  /// 仅进入对应检查或权限处理。不可自动修改网络、星标或声音设置。
  final Map<NightCheck, NightAction> fixes;
}
