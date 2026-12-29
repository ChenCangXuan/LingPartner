import 'dart:convert';

import 'local_rpc_fields.dart';
import 'local_rpc_types.dart';

const _workStages = {'open', 'done', 'cancelled'};
const _workPhases = {
  'active',
  'waiting',
  'paused',
  'stopping',
  'stopped',
  'cancelling',
  'cancelled',
};
const _workGroups = {'decisions', 'risk', 'active', 'waiting', 'history'};
const _workRequirementStates = {'missing', 'checking', 'verified', 'rejected'};
const _workOutcomes = {
  'applied',
  'duplicate',
  'stale',
  'conflict',
  'denied',
  'pending',
  'unknown',
};

bool _validWorkTopic(RpcValues row) {
  if (!row.containsKey('topic')) return true;
  final topic = row['topic'];
  final rev = row['rev'];
  return rev is int &&
      rev > 1 &&
      topic is String &&
      topic.trim().isNotEmpty &&
      topic.length <= 32 &&
      !topic.contains(RegExp(r'[\r\n]'));
}

bool _validWorkSummary(Object? raw) {
  if (raw is! RpcValues) return false;
  final bool hasDue = raw.containsKey('dueAt');
  final expected = (hasDue ? 18 : 17) + (raw.containsKey('topic') ? 1 : 0);
  if (raw.length != expected || !_validWorkTopic(raw)) return false;
  final Object? title = raw['title'];
  return validRpcId(raw['workId']) &&
      title is String &&
      title.isNotEmpty &&
      title.length <= 512 &&
      positiveRpcInt(raw['version']) &&
      positiveRpcInt(raw['rev']) &&
      _workStages.contains(raw['stage']) &&
      _workPhases.contains(raw['phase']) &&
      _workGroups.contains(raw['group']) &&
      validRpcCount(raw['updatedAt']) &&
      (!hasDue || validRpcCount(raw['dueAt'])) &&
      raw['blocked'] is bool &&
      raw['muted'] is bool &&
      raw['stopped'] is bool &&
      validRpcCount(raw['questions']) &&
      validRpcCount(raw['pendingOperations']) &&
      validRpcCount(raw['requirements']) &&
      validRpcCount(raw['missing']) &&
      validRpcCount(raw['checking']) &&
      validRpcCount(raw['rejected']);
}

bool _validWorkRequirement(Object? raw) {
  if (raw is! RpcValues || raw.length != 3) return false;
  final Object? text = raw['text'];
  return validRpcId(raw['id']) &&
      (raw['sameText'] == true || (text is String && text.length <= 32768)) &&
      _workRequirementStates.contains(raw['state']);
}

bool _validWorkVersion(Object? raw) {
  if (raw is! RpcValues || raw.length != 3) return false;
  return positiveRpcInt(raw['rev']) &&
      raw['current'] is bool &&
      validRpcCount(raw['parts']);
}

void _validateWorkList(RpcValues result, RpcValues params, bool watch) {
  final Set<String> allowed = watch
      ? const {'cursor', 'next', 'asOf', 'total', 'people', 'riskOnly', 'items'}
      : const {
          'revision',
          'asOf',
          'total',
          'people',
          'riskOnly',
          'items',
          'cursor',
        };
  if (result.keys.any((String key) => !allowed.contains(key))) {
    throw LocalRpcError.invalidResult;
  }
  final int limit = (params['limit'] as int?) ?? 30;
  final Object? items = result['items'];
  final offset = watch ? 0 : (params['cursor'] as int? ?? 0);
  final nextKey = watch ? 'next' : 'cursor';
  final total = result['total'];
  if (!validRpcCount(result[watch ? 'cursor' : 'revision']) ||
      !validRpcCount(result['asOf']) ||
      total is! int ||
      total < 0 ||
      !validRpcCount(result['people']) ||
      !validRpcCount(result['riskOnly']) ||
      items is! List ||
      items.length > limit ||
      (items.isNotEmpty && items.length > total - offset) ||
      (offset < total && items.isEmpty) ||
      (offset + items.length < total
          ? result[nextKey] is! int || result[nextKey] != offset + items.length
          : result.containsKey(nextKey)) ||
      !items.every(_validWorkSummary)) {
    throw LocalRpcError.invalidResult;
  }
}

void validateWorkDetail(RpcValues result, {bool complete = false}) {
  const allowed = {
    'found',
    'workId',
    'title',
    'topic',
    'text',
    'version',
    'rev',
    'stage',
    'phase',
    'group',
    'owner',
    'updatedAt',
    'dueAt',
    'blocked',
    'muted',
    'stopped',
    'questions',
    'pendingOperations',
    'requirements',
    'missing',
    'checking',
    'rejected',
    'requirementItems',
    'versions',
  };
  if (result.keys.any((String key) => !allowed.contains(key))) {
    throw LocalRpcError.invalidResult;
  }
  final Object? title = result['title'];
  final Object? text = result['text'];
  final Object? owner = result['owner'];
  final Object? items = result['requirementItems'];
  final Object? versions = result['versions'];
  final bool hasDue = result.containsKey('dueAt');
  if (result['found'] != true ||
      result.length !=
          (hasDue ? 23 : 22) + (result.containsKey('topic') ? 1 : 0) ||
      !_validWorkTopic(result) ||
      !validRpcId(result['workId']) ||
      title is! String ||
      title.isEmpty ||
      title.length > 512 ||
      text is! String ||
      text.length > 32768 ||
      !positiveRpcInt(result['version']) ||
      !positiveRpcInt(result['rev']) ||
      !_workStages.contains(result['stage']) ||
      !_workPhases.contains(result['phase']) ||
      !_workGroups.contains(result['group']) ||
      owner is! String ||
      owner.isEmpty ||
      owner.length > 512 ||
      !validRpcCount(result['updatedAt']) ||
      (hasDue && !validRpcCount(result['dueAt'])) ||
      result['blocked'] is! bool ||
      result['muted'] is! bool ||
      result['stopped'] is! bool ||
      !validRpcCount(result['questions']) ||
      !validRpcCount(result['pendingOperations']) ||
      !validRpcCount(result['requirements']) ||
      !validRpcCount(result['missing']) ||
      !validRpcCount(result['checking']) ||
      !validRpcCount(result['rejected']) ||
      items is! List ||
      items.length != result['requirements'] ||
      items.length > 256 ||
      !items.every(_validWorkRequirement) ||
      versions is! List ||
      versions.isEmpty ||
      (versions.length > 256 &&
          (!complete || versions.length != result['rev'])) ||
      !versions.every(_validWorkVersion) ||
      (versions.first as RpcValues)['current'] != true ||
      versions
          .skip(1)
          .any((Object? v) => (v as RpcValues)['current'] != false)) {
    throw LocalRpcError.invalidResult;
  }
}

void _validateWorkIntentResult(RpcValues params, RpcValues result) {
  const allowed = {
    'operationId',
    'action',
    'outcome',
    'version',
    'receiptId',
    'reason',
    'workId',
  };
  if (result.keys.any((String key) => !allowed.contains(key))) {
    throw LocalRpcError.invalidResult;
  }
  final Object? reason = result['reason'];
  final bool hasReason = result.containsKey('reason');
  if (result.length != (hasReason ? 7 : 6) ||
      result['operationId'] != params['operationId'] ||
      result['action'] != params['action'] ||
      result['workId'] != params['workId'] ||
      !_workOutcomes.contains(result['outcome']) ||
      !validRpcCount(result['version']) ||
      !validRpcId(result['receiptId']) ||
      (hasReason &&
          (reason is! String || reason.isEmpty || reason.length > 80))) {
    throw LocalRpcError.invalidResult;
  }
}

void validateWorkResult(String method, RpcValues params, RpcValues result) {
  if (method == 'work.read') {
    if (params.containsKey('workId')) {
      if (result.containsKey('chunkBase64')) {
        _validateWorkChunk(result, params);
        return;
      }
      if ((params['cursor'] ?? 0) != 0) throw LocalRpcError.invalidResult;
      final Object? found = result['found'];
      if (found is! bool) throw LocalRpcError.invalidResult;
      if (found) {
        if (result['workId'] != params['workId']) {
          throw LocalRpcError.invalidResult;
        }
        validateWorkDetail(result);
      } else if (result.length != 1) {
        throw LocalRpcError.invalidResult;
      }
    } else {
      _validateWorkList(result, params, false);
    }
  } else if (method == 'work.watch') {
    _validateWorkList(result, params, true);
  } else if (method == 'work.intent') {
    _validateWorkIntentResult(params, result);
  }
}

const workChunkBytes = 47 * 1024;
// 正文和最多 256 项要求按每个 UTF-16 单元最坏 6 字节转义，另留元数据空间。
const maxWorkDetailBytes = 257 * 32768 * 6 + 1024 * 1024;

void _validateWorkChunk(RpcValues page, RpcValues params) {
  final more = page.containsKey('cursor');
  final chunk = page['chunkBase64'];
  final offset = page['offset'];
  if (!params.containsKey('cursor') ||
      page.length != (more ? 5 : 4) ||
      page['workId'] != params['workId'] ||
      !positiveRpcInt(page['version']) ||
      (more && !positiveRpcInt(page['cursor'])) ||
      offset is! int ||
      offset < 0 ||
      offset % workChunkBytes != 0 ||
      (offset == 0) != ((params['cursor'] ?? 0) == 0) ||
      chunk is! String ||
      chunk.isEmpty ||
      chunk.length > ((workChunkBytes + 2) ~/ 3) * 4) {
    throw LocalRpcError.invalidResult;
  }
  try {
    final size = base64Decode(chunk).length;
    if (size == 0 ||
        size > workChunkBytes ||
        (more && size != workChunkBytes) ||
        offset + size > maxWorkDetailBytes) {
      throw LocalRpcError.invalidResult;
    }
  } on FormatException {
    throw LocalRpcError.invalidResult;
  }
}
