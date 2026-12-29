/// 应用数据同步的变化类型、优先级与敏感内容过滤。
///
/// 规则：
/// * 停止、撤回、更正、原问题作答与排程变化优先于普通正文与历史；
/// * 同步信封只允许携带安全字段，手机原始观察区间、屏幕原图与主机绝对路径
///   在入队前过滤，在发出前再核对一次；
/// * `supersedes` 是明确后续更正的引用，可直接采用。
library;

import 'dart:convert';

/// 待送内容含有禁止外传的字段或值。
final class SyncPayloadRejected implements Exception {
  const SyncPayloadRejected(this.reason);

  final String reason;
}

const String kLeadProfileChangedKind = 'lead.profile.changed';
const String kWorkChangedKind = 'work.changed';
const String kWorkScheduleChangedKind = 'work.schedule.changed';
const String kWorkCorrectedKind = 'work.corrected';
const String kDialogueMessageKind = 'dialogue.message';
const String kDialogueReplyDeltaKind = 'dialogue.reply.delta';
const String kReceiptChangedKind = 'receipt.changed';
const String kRecordRetractedKind = 'record.retracted';
const String kControlStopKind = 'control.stop';
const String kQuestionAnsweredKind = 'question.answered';

/// 单条变化的正文上限，与单批 256 KiB 上限一致。
const int kSyncMaxChangeBytes = 256 * 1024;

/// 应用数据类变化（不含既有负责人头像选色，以便旧测试保持原口径）。
const List<String> kAppSyncKinds = <String>[
  kLeadProfileChangedKind,
  kWorkChangedKind,
  kWorkScheduleChangedKind,
  kWorkCorrectedKind,
  kDialogueMessageKind,
  kDialogueReplyDeltaKind,
  kReceiptChangedKind,
  kRecordRetractedKind,
  kControlStopKind,
  kQuestionAnsweredKind,
];

/// 两端同步协议支持的全部变化类型。
const List<String> kDeviceSyncKinds = <String>[
  'lead.avatar.changed',
  ...kAppSyncKinds,
];

const Set<String> _priorityKinds = <String>{
  kControlStopKind,
  kRecordRetractedKind,
  kWorkCorrectedKind,
  kQuestionAnsweredKind,
  kWorkScheduleChangedKind,
  kDialogueReplyDeltaKind,
};

/// 帧调度优先级：数值越小越先送。
int syncKindPriority(
  String kind, {
  bool supersedes = false,
  String? action,
}) {
  if (supersedes) return 0;
  if (_priorityKinds.contains(kind)) return 0;
  if (action == 'cancel' ||
      action == 'complete' ||
      action == 'retract' ||
      action == 'delete' ||
      action == 'stop') {
    return 0;
  }
  if (kind == kWorkChangedKind || kind == kDialogueMessageKind) return 2;
  return 1;
}

/// 信封 data 里允许出现的顶层键（其余在入队前丢弃）。
const Set<String> _allowedDataKeys = <String>{
  'fields',
  'recordId',
  'baseVersion',
  'version',
  'supersedes',
  'action',
  'status',
  'reason',
  'zone',
  'deleted',
  'retracted',
  'targetKind',
  'targetSubject',
  'stopId',
  'messageId',
  'replyId',
  'offset',
  'text',
  'final',
  'quoteRef',
  'quote',
  'workRef',
  'replyTo',
  'originalQuestion',
  'answer',
  'actionId',
  'state',
  'occurredAt',
  'observedAt',
  'occurred',
  'observed',
  'leadId',
  'baseMandateRev',
  'mandateRev',
  'baseAvatarRev',
  'avatarRev',
  'paletteKey',
  'name',
  'mandate',
  'exclusions',
  'workspaceRefs',
  'skillRefs',
  'defaultEngine',
  'title',
  'stage',
  'due',
  'date',
  'nextAction',
  'nextCheck',
  'owner',
  'sourceDevice',
  'targetDevice',
  'retentionFloor',
};

const Set<String> _forbiddenKeyFragments = <String>{
  'interval',
  'screenshot',
  'screenframe',
  'originalimage',
  'frameimage',
  'imagebyte',
  'imagebase64',
  'absolutepath',
  'hostpath',
  'localpath',
  'filepath',
  'directorypath',
  'rootpath',
  'fullpath',
};

final RegExp _windowsAbsolute = RegExp(r'^[A-Za-z]:[\\/]');
final RegExp _uncAbsolute = RegExp(r'^\\\\[^\\]+\\');
final RegExp _posixAbsolute = RegExp(
  r'^/(?:Users|home|root|var|tmp|etc|mnt|opt|private|Volumes|sdcard|data)/',
);

String _normalizeKey(String key) => key
    .toLowerCase()
    .replaceAll(RegExp(r'[_\- ]'), '');

bool isForbiddenSyncKey(String key) {
  final String normalized = _normalizeKey(key);
  return _forbiddenKeyFragments.any(normalized.contains);
}

bool isSensitiveSyncValue(String value) {
  final String trimmed = value.trim();
  if (trimmed.contains('data:image/')) return true;
  if (_windowsAbsolute.hasMatch(trimmed)) return true;
  if (_uncAbsolute.hasMatch(trimmed)) return true;
  if (_posixAbsolute.hasMatch(trimmed)) return true;
  if (trimmed.length > 128 &&
      (trimmed.startsWith('iVBORw0KGgo') || trimmed.startsWith('/9j/'))) {
    return true;
  }
  return false;
}

/// 过滤掉敏感字段与敏感值；不修改入参。
Map<String, Object?> sanitizeSyncData(
  String kind,
  Map<String, Object?> data,
) {
  final Map<String, Object?> clean = <String, Object?>{};
  for (final MapEntry<String, Object?> entry in data.entries) {
    final String key = entry.key;
    if (isForbiddenSyncKey(key)) continue;
    if (!_allowedDataKeys.contains(key) && key != 'fields') {
      // 兼容直接放在 data 顶层的业务字段，只在非敏感时保留。
      if (kind == kWorkChangedKind ||
          kind == kWorkScheduleChangedKind ||
          kind == kLeadProfileChangedKind ||
          kind == 'lead.avatar.changed') {
        final Object? cleaned = _cleanValue(entry.value);
        if (cleaned != null) clean[key] = cleaned;
      }
      continue;
    }
    if (key == 'fields' && entry.value is Map) {
      final Map<String, Object?> fields = <String, Object?>{};
      for (final MapEntry<Object?, Object?> field
          in (entry.value as Map<Object?, Object?>).entries) {
        final String fieldKey = '${field.key}';
        if (isForbiddenSyncKey(fieldKey)) continue;
        final Object? cleaned = _cleanValue(field.value);
        if (cleaned != null) fields[fieldKey] = cleaned;
      }
      clean[key] = fields;
      continue;
    }
    final Object? cleaned = _cleanValue(entry.value);
    if (cleaned != null) clean[key] = cleaned;
  }
  return clean;
}

Object? _cleanValue(Object? value) {
  if (value == null) return null;
  if (value is String) {
    return isSensitiveSyncValue(value) ? null : value;
  }
  if (value is num || value is bool) return value;
  if (value is List) {
    final List<Object?> clean = <Object?>[];
    for (final Object? item in value) {
      final Object? cleaned = _cleanValue(item);
      if (cleaned != null) clean.add(cleaned);
    }
    return clean;
  }
  if (value is Map) {
    final Map<String, Object?> clean = <String, Object?>{};
    for (final MapEntry<Object?, Object?> entry in value.entries) {
      final String key = '${entry.key}';
      if (isForbiddenSyncKey(key)) continue;
      final Object? cleaned = _cleanValue(entry.value);
      if (cleaned != null) clean[key] = cleaned;
    }
    return clean;
  }
  return null;
}

/// 发出前再核对整段信封正文是否含敏感字段或路径。
bool containsForbiddenSyncContent(String json) {
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException {
    return true;
  }
  return _containsForbidden(decoded);
}

bool _containsForbidden(Object? value) {
  if (value is String) return isSensitiveSyncValue(value);
  if (value is List) {
    return value.any(_containsForbidden);
  }
  if (value is Map) {
    for (final MapEntry<Object?, Object?> entry in value.entries) {
      if (isForbiddenSyncKey('${entry.key}')) return true;
      if (_containsForbidden(entry.value)) return true;
    }
  }
  return false;
}
