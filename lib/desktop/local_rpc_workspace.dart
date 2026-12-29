part of 'local_rpc_protocol.dart';

bool _validWorkspaceRoot(Object? raw) {
  if (raw is! RpcValues || raw.length != 8) return false;
  final Object? name = raw['name'];
  return validRpcId(raw['rootId']) &&
      name is String &&
      name.trim().isNotEmpty &&
      name.length <= 512 &&
      const {
        'unconnected',
        'connecting',
        'observing',
        'saving',
      }.contains(raw['state']) &&
      validRpcCount(raw['baselineCount']) &&
      raw['baselineComplete'] is bool &&
      validRpcCount(raw['savingCount']) &&
      validRpcCount(raw['blockedCount']) &&
      validRpcCount(raw['openGapCount']);
}

bool _validWorkspaceEntry(Object? raw) {
  if (raw is! RpcValues || raw.length != 6) return false;
  final Object? name = raw['name'];
  return validRpcId(raw['factId']) &&
      validRpcId(raw['rootId']) &&
      name is String &&
      name.trim().isNotEmpty &&
      name.length <= 512 &&
      positiveRpcInt(raw['at']) &&
      raw['pendingReview'] is bool &&
      raw['acrossGap'] is bool;
}

bool _validWorkspaceGap(Object? raw) {
  if (raw is! RpcValues) return false;
  final bool hasEnd = raw.containsKey('endedAt');
  if (raw.length != (hasEnd ? 6 : 5)) return false;
  return validRpcId(raw['id']) &&
      validRpcId(raw['rootId']) &&
      const {
        'overflow',
        'disconnected',
        'scanIncomplete',
        'boundaryRejected',
      }.contains(raw['kind']) &&
      positiveRpcInt(raw['startedAt']) &&
      (!hasEnd || positiveRpcInt(raw['endedAt'])) &&
      raw['open'] is bool;
}

void _validateWorkspaceResult(RpcValues result) {
  if (result.length != 6 ||
      !validRpcCount(result['cursor']) ||
      !positiveRpcInt(result['asOf']) ||
      result['gapsTruncated'] is! bool) {
    throw LocalRpcError.invalidResult;
  }
  final Object? roots = result['roots'];
  if (roots is! List ||
      roots.length > 32 ||
      !roots.every(_validWorkspaceRoot)) {
    throw LocalRpcError.invalidResult;
  }
  final Object? today = result['today'];
  if (today is! RpcValues || today.length != 7) {
    throw LocalRpcError.invalidResult;
  }
  final Object? day = today['day'];
  final Object? text = today['text'];
  final Object? entries = today['entries'];
  if (day is! String ||
      !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(day) ||
      text is! String ||
      text.length > 16384 ||
      !validRpcCount(today['newVersions']) ||
      !validRpcCount(today['pendingCount']) ||
      today['coverageComplete'] is! bool ||
      today['hasUnresolvedGaps'] is! bool ||
      entries is! List ||
      entries.length > 20 ||
      !entries.every(_validWorkspaceEntry)) {
    throw LocalRpcError.invalidResult;
  }
  final Object? gaps = result['gaps'];
  if (gaps is! List || gaps.length > 20 || !gaps.every(_validWorkspaceGap)) {
    throw LocalRpcError.invalidResult;
  }
}
