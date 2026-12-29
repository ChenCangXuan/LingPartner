/// Native execution lookup used before declaring a stopped assignment.
library;

enum LookupVerdict { provenStopped, stillActive, indeterminate }

/// One native execution scope. Request ids identify the exact deliveries whose
/// effects must be settled before the scope can be called stopped.
class ActionKey {
  const ActionKey({
    required this.sessionId,
    this.assignmentId,
    this.handoffSessionId,
    this.requestIds = const <String>[],
    this.hasUncertainDelivery = false,
  });

  final String sessionId;
  final String? assignmentId;
  final String? handoffSessionId;
  final List<String> requestIds;
  final bool hasUncertainDelivery;
}

class LookupResult {
  const LookupResult({
    required this.verdict,
    required this.reason,
    this.rootRunning,
    this.queueEmpty,
    this.toolsRunning,
    this.childrenRunning,
    this.requestTraceFound = false,
    this.activeChildSessionIds = const <String>[],
    this.verifiedActiveChildSessionIds = const <String>[],
  });

  const LookupResult.provenStopped({String reason = 'native-idle'})
    : this(
        verdict: LookupVerdict.provenStopped,
        reason: reason,
        rootRunning: false,
        queueEmpty: true,
        toolsRunning: false,
        childrenRunning: false,
      );

  const LookupResult.stillActive(
    String reason, {
    List<String> activeChildSessionIds = const <String>[],
    List<String> verifiedActiveChildSessionIds = const <String>[],
  }) : this(
         verdict: LookupVerdict.stillActive,
         reason: reason,
         activeChildSessionIds: activeChildSessionIds,
         verifiedActiveChildSessionIds: verifiedActiveChildSessionIds,
       );

  const LookupResult.indeterminate(String reason)
    : this(verdict: LookupVerdict.indeterminate, reason: reason);

  final LookupVerdict verdict;
  final String reason;
  final bool? rootRunning;
  final bool? queueEmpty;
  final bool? toolsRunning;
  final bool? childrenRunning;
  final bool requestTraceFound;
  final List<String> activeChildSessionIds;

  /// 已由原生会话列表的父子血缘确认属于本次范围的活跃后代。没有这项
  /// 证明的编号只能用于保留待核，不能据此直接取消会话。
  final List<String> verifiedActiveChildSessionIds;

  bool get provenStopped => verdict == LookupVerdict.provenStopped;

  Map<String, Object?> toJson() => <String, Object?>{
    'verdict': verdict.name,
    'reason': reason,
    if (rootRunning != null) 'rootRunning': rootRunning,
    if (queueEmpty != null) 'queueEmpty': queueEmpty,
    if (toolsRunning != null) 'toolsRunning': toolsRunning,
    if (childrenRunning != null) 'childrenRunning': childrenRunning,
    if (requestTraceFound) 'requestTraceFound': true,
    if (activeChildSessionIds.isNotEmpty)
      'activeChildSessionIds': activeChildSessionIds,
    if (verifiedActiveChildSessionIds.isNotEmpty)
      'verifiedActiveChildSessionIds': verifiedActiveChildSessionIds,
  };
}

abstract interface class ExecutionPort {
  Future<LookupResult> lookup(ActionKey action);
}

Future<LookupResult> lookupStopScope(
  ExecutionPort? execution,
  ActionKey action,
) async {
  if (execution == null) {
    return const LookupResult.indeterminate('execution-lookup-unavailable');
  }
  try {
    return await execution.lookup(action);
  } catch (_) {
    return const LookupResult.indeterminate('execution-lookup-failed');
  }
}

class UnverifiedExecutionPort implements ExecutionPort {
  const UnverifiedExecutionPort();

  @override
  Future<LookupResult> lookup(ActionKey action) async =>
      const LookupResult.indeterminate('execution-lookup-unavailable');
}
