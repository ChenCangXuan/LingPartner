import 'dart:convert';

import '../core/partner/todo_batch.dart';
import 'desktop_note_file.dart';
import 'local_rpc_fields.dart';
import 'local_rpc_office.dart';
import 'local_rpc_types.dart';
import 'local_rpc_work.dart';

part 'local_rpc_checks.dart';
part 'local_rpc_library.dart';
part 'local_rpc_methods.dart';
part 'local_rpc_notes.dart';
part 'local_rpc_partner_link.dart';
part 'local_rpc_todo.dart';
part 'local_rpc_workspace.dart';

void _validateLeadChange(RpcValues params) {
  final action = params['action'];
  final hasLeadId = params.containsKey('leadId');
  final hasProfile = _leadProfile.any(params.containsKey);
  final hasAvatar = _leadAvatar.any(params.containsKey);
  if (action == 'create') {
    if (hasLeadId ||
        params.containsKey('avatarRev') ||
        !params.containsKey('name') ||
        !params.containsKey('mandate') ||
        (params.containsKey('avatarSource') &&
            !params.containsKey('avatarKey'))) {
      throw LocalRpcError.invalidParams;
    }
    return;
  }
  if (!hasLeadId) {
    throw LocalRpcError.invalidParams;
  }
  if (action == 'update') {
    if (params.containsKey('avatarKey')) {
      if (hasProfile) {
        throw LocalRpcError.invalidParams;
      }
      return;
    }
    if (params.containsKey('avatarSource') ||
        params.containsKey('avatarRev') ||
        !params.containsKey('name') ||
        !params.containsKey('mandate')) {
      throw LocalRpcError.invalidParams;
    }
    return;
  }
  if (hasProfile || hasAvatar) {
    throw LocalRpcError.invalidParams;
  }
  if (action != 'retire' && params.containsKey('handoverItems')) {
    throw LocalRpcError.invalidParams;
  }
}

void validateRpcRequest(String method, RpcValues params) {
  final rule = _rules[method];
  if (rule == null) {
    throw LocalRpcError.forbidden;
  }
  if (!params.keys.toSet().containsAll(rule.required)) {
    throw LocalRpcError.invalidParams;
  }
  if (method == 'office.request' && validateOfficeManagement(params)) return;
  if (method == 'library.add') {
    return _validateCollectionWrite(params);
  }
  for (final entry in params.entries) {
    final key = entry.key;
    final value = entry.value;
    if (!rule.required.contains(key) && !rule.optional.contains(key)) {
      throw LocalRpcError.invalidParams;
    }
    final valid = switch (key) {
      'request' when method == 'discussion.groups' =>
        value is RpcValues && value.length <= 12 && value['action'] is String,
      'path' when method == 'office.request' =>
        value is String && value.isNotEmpty && value.length <= 4096,
      'request'
          when method == 'office.request' && params['action'] == 'profiles' =>
        value is RpcValues &&
            value.isNotEmpty &&
            value.length <= 32 &&
            value.values.every(
              (item) =>
                  item is RpcValues &&
                  item['at'] is int &&
                  item.length == 2 &&
                  item.containsKey('value'),
            ),
      'writable' when method == 'office.request' => value is bool,
      'revision' when method == 'office.request' => validRpcCount(value),
      'identity' || 'digest' when method == 'office.request' =>
        value is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(value),
      'root' ||
      'external' ||
      'id' ||
      'operation' ||
      'provider' ||
      'model' ||
      'effort' ||
      'request' ||
      'kind' ||
      'option' when method == 'office.request' =>
        value is String && value.isNotEmpty && value.length <= 512,
      'path' when method == 'checks.folders' => DesktopCheckRpc.validPath(
        value,
      ),
      'relatedOnly' when method == 'practice.read' => value is bool,
      'confirmed' when method == 'checks.grant' => value == true,
      'previewId' when method == 'checks.grant' => DesktopCheckRpc.validId(
        value,
      ),
      'grantId' when method == 'checks.revoke' => DesktopCheckRpc.validId(
        value,
      ),
      'files' when method == 'selected.begin' =>
        value is List &&
            value.isNotEmpty &&
            value.length <= 8 &&
            value.every(
              (item) =>
                  item is RpcValues &&
                  item.length == 3 &&
                  item['name'] is String &&
                  item['size'] is int &&
                  item['sha256'] is String,
            ),
      'assets' when method == 'note.save' => DesktopNoteFile.validList(value),
      'digest' when method == 'note.assets.read' =>
        value is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(value),
      'uploadDigest' when method == 'chat.send' =>
        value is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(value),
      'data'
          when method == 'chat.attach' ||
              method == 'selected.chunk' ||
              method == 'note.assets.stage' =>
        value is String && value.isNotEmpty && value.length <= 43692,
      'index' when method == 'checks.chunk' => positiveRpcInt(value),
      'index' when method == 'selected.chunk' =>
        value is int && value >= 0 && value < 8,
      'preferences'
          when method == 'chat.send' || method == 'companion.preferences' =>
        value is String && value.length <= 8192,
      'slot' when method == 'agenda.shown' =>
        value is String && value.length <= 512 && value.isNotEmpty,
      'seconds' when method == 'companion.setTodoSettings' => positiveRpcInt(
        value,
      ),
      'mode' when method == 'companion.setTodoSettings' => const {
        'manual',
        'quick',
        'all',
      }.contains(value),
      'items' when method == 'companion.reviseTodo' => _validTodoItems(value),
      'topic' when method == 'discussion.send' =>
        value is String && value.trim().isNotEmpty && value.length <= 512,
      'mode' when method == 'discussion.send' => const {
        'group',
        'directed',
        'private',
      }.contains(value),
      'memberIds' || 'recipientIds' when method == 'discussion.send' =>
        value is List &&
            value.isNotEmpty &&
            value.length <= 64 &&
            value.every(validRpcId),
      'materialIds' when method == 'discussion.send' =>
        value is List && value.length <= 8 && value.every(validRpcId),
      'text' || 'sourceText' => value is String && value.length <= 32768,
      'sessionId' when method == 'tools.bind' =>
        value is String && value.isNotEmpty && value.length <= 512,
      'provider' when method == 'tools.bind' => const {
        'codex',
        'dsh',
        'agy',
      }.contains(value),
      'workspaceId' when method == 'assignment.change' =>
        value is String && value.isNotEmpty && value.length <= 240,
      'name' || 'title' => value is String && value.length <= 512,
      'mandate' || 'exclusions' => value is String && value.length <= 1200,
      'defaultEngine' =>
        value == null || (value is String && value.length <= 80),
      'workspaces' || 'skills' => validRpcStringList(value),
      'avatarSource' => value == 'suggested' || value == 'picked',
      'action' => _actions[method]?.contains(value) == true,
      'from' ||
      'to' ||
      'at' ||
      'expectedVersion' ||
      'avatarRev' ||
      'cursor' ||
      'offset' => validRpcCount(value),
      'fileIds' =>
        value is List &&
            value.isNotEmpty &&
            value.length <= 8 &&
            value.every(validRpcId),
      'length' => value is int && value > 0 && value <= 32768,
      'limit' => value is int && value > 0 && value <= 200,
      'art' =>
        value == null || (value is String && _coverWires.contains(value)),
      'handoverItems' =>
        value is List &&
            value.length <= 64 &&
            value.every(
              (Object? item) =>
                  item is Map &&
                  (item['kind'] == 'work' || item['kind'] == 'inquiry') &&
                  item['ref'] is String &&
                  (item['ref'] as String).trim().isNotEmpty &&
                  (item['ref'] as String).length <= 240,
            ),
      'variant' => value is String && _iconWires.contains(value),
      _ => validRpcId(value),
    };
    if (!valid) {
      throw LocalRpcError.invalidParams;
    }
  }
  if (method == 'partnerLink.control' &&
      params.containsKey('cursor') &&
      (params['action'] != 'begin' || (params['cursor'] as int) >= 32)) {
    throw LocalRpcError.invalidParams;
  }
  _validateTodoRpc(method, params);
  if (method == 'lead.change') {
    _validateLeadChange(params);
  }
}

bool _validLeadPayload(Object? value) {
  if (value is! RpcValues) {
    return false;
  }
  final workspaces = value['workspaceRefs'];
  final skills = value['skillRefs'];
  final handover = value['handoverItems'];
  return validRpcId(value['id']) &&
      value['name'] is String &&
      value['mandate'] is String &&
      value['exclusions'] is String &&
      validRpcStringList(workspaces) &&
      validRpcStringList(skills) &&
      (value['defaultEngine'] == null || value['defaultEngine'] is String) &&
      positiveRpcInt(value['mandateRev']) &&
      const {
        'active',
        'paused',
        'transferPending',
        'retired',
      }.contains(value['status']) &&
      value['avatarKey'] is String &&
      (value['avatarSource'] == 'suggested' ||
          value['avatarSource'] == 'picked') &&
      positiveRpcInt(value['avatarRev']) &&
      handover is List &&
      handover.every(
        (Object? item) =>
            item is RpcValues &&
            (item['kind'] == 'work' || item['kind'] == 'inquiry') &&
            item['ref'] is String,
      ) &&
      value['createdAt'] is int &&
      value['updatedAt'] is int;
}

void _validateLeadChangeResult(RpcValues params, RpcValues result) {
  if (result['operationId'] != params['operationId']) {
    throw LocalRpcError.invalidResult;
  }
  final outcome = result['outcome'];
  if (outcome is! String ||
      !const {
        'applied',
        'duplicate',
        'stale',
        'conflict',
        'denied',
      }.contains(outcome)) {
    throw LocalRpcError.invalidResult;
  }
  final success = outcome == 'applied' || outcome == 'duplicate';
  if (success) {
    if (!positiveRpcInt(result['version']) ||
        !validRpcId(result['receiptId']) ||
        !_validLeadPayload(result['lead']) ||
        result['leadId'] != (result['lead'] as RpcValues)['id']) {
      throw LocalRpcError.invalidResult;
    }
  } else {
    if (result.containsKey('receiptId')) {
      throw LocalRpcError.invalidResult;
    }
    if (result.containsKey('version') && !validRpcCount(result['version'])) {
      throw LocalRpcError.invalidResult;
    }
    if (result.containsKey('lead') && !_validLeadPayload(result['lead'])) {
      throw LocalRpcError.invalidResult;
    }
    if (result.containsKey('reason') &&
        (result['reason'] is! String ||
            (result['reason'] as String).isEmpty ||
            (result['reason'] as String).length > 80)) {
      throw LocalRpcError.invalidResult;
    }
  }
}

void validateRpcResult(String method, RpcValues params, RpcValues result) {
  if (method == 'partnerLink.control') {
    _validatePairResult(params['action'] as String, result);
    return;
  }
  if (method == 'lead.change') {
    _validateLeadChangeResult(params, result);
  } else if (params.containsKey('operationId') &&
      (params['operationId'] != result['operationId'] ||
          !validRpcCount(result['version']) ||
          !validRpcId(result['receiptId']))) {
    throw LocalRpcError.invalidResult;
  }
  _validateTodoRpcResult(method, params, result);
  if (DesktopCheckRpc.methods.contains(method)) {
    _validateCheckResult(method, params, result);
    return;
  }
  if (method.startsWith('work.')) {
    validateWorkResult(method, params, result);
  }
  if (method == 'note.read') {
    _validateNoteReadResult(params, result);
  }
  if (method == 'note.cover.write') {
    final Object? cover = result['cover'];
    if (result.length != 2 ||
        result['noteId'] != params['noteId'] ||
        (cover != null && (cover is! String || !_coverWires.contains(cover))) ||
        cover != params['art']) {
      throw LocalRpcError.invalidResult;
    }
  }
  if (method == 'appearance.icon.read') {
    if (result.length != 2 ||
        result['version'] is! int ||
        (result['version'] as int) < 0 ||
        !_iconWires.contains(result['variant'])) {
      throw LocalRpcError.invalidResult;
    }
  }
  if (method == 'appearance.icon.set' &&
      (result.length != 4 ||
          result['operationId'] != params['operationId'] ||
          result['receiptId'] != params['operationId'] ||
          result['version'] is! int ||
          (result['version'] as int) < 0 ||
          result['variant'] != params['variant'])) {
    throw LocalRpcError.invalidResult;
  }
  if (method == 'workspace.read' || method == 'workspace.watch') {
    _validateWorkspaceResult(result);
  }
  if (method == 'lead.list') {
    final items = result['items'];
    if (items is! List ||
        items.length > ((params['limit'] as int?) ?? 200) ||
        !items.every(_validLeadPayload) ||
        (result.containsKey('cursor') && !validRpcCount(result['cursor']))) {
      throw LocalRpcError.invalidResult;
    }
  }
  if (method == 'lead.read') {
    final found = result['found'];
    if (found is! bool) {
      throw LocalRpcError.invalidResult;
    }
    if (found) {
      if (!_validLeadPayload(result)) {
        throw LocalRpcError.invalidResult;
      }
    } else if (result.length != 1) {
      throw LocalRpcError.invalidResult;
    }
  }
  if (method == 'note.assets.list' &&
      (result.length != 3 ||
          result['noteId'] != params['noteId'] ||
          result['version'] != params['expectedVersion'] ||
          !DesktopNoteFile.validList(result['assets'], missing: true))) {
    throw LocalRpcError.invalidResult;
  }
  if (method == 'note.assets.stage' &&
      (result.length != 1 ||
          !positiveRpcInt(result['received']) ||
          (result['received'] as int) <= (params['offset'] as int) ||
          (result['received'] as int) > DesktopNoteFile.maxBytes)) {
    throw LocalRpcError.invalidResult;
  }
  _validateCollectionResult(method, params, result);
}
