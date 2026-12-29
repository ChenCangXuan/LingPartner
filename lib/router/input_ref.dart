/// 一条原始用户输入的身份。只标记来源，不授予读取或执行权限。
library;

import 'package:uuid/uuid.dart';

import '../ui/partner/partner_context_anchor.dart';
import 'session_entry_json.dart' show metadataOfPayload;
import 'session_window.dart' show SessionEntryKind;

typedef InputTarget = ({PartnerContextAnchorKind kind, String targetId});

InputTarget _key(PartnerContextAnchor item) =>
    (kind: item.kind, targetId: item.targetId);

Map<String, String> _encodeTarget(InputTarget target) => {
  'kind': target.kind.wireValue,
  'targetId': target.targetId,
};

InputTarget? _decodeTarget(Object? raw) {
  if (raw is! Map) return null;
  final kind = PartnerContextAnchorKind.tryParse(raw['kind']);
  final id = raw['targetId'];
  if (kind == null || id is! String || id.trim().isEmpty) return null;
  return (kind: kind, targetId: id);
}

class InputRef {
  InputRef._({
    required this.messageId,
    required this.persona,
    required this.scope,
    required this.localTime,
    required this.offsetMinutes,
    required this.quotedItem,
    required this.targetRefs,
    required this.materialVersions,
  });

  /// 在发送入口固定候选，不在工具返回后重新读取焦点或按正文匹配。
  /// 未取得外部版本号时，按本次提交的附件位置分配独立编号，不用文件名。
  factory InputRef.capture({
    required String persona,
    required String scope,
    required DateTime localTime,
    PartnerContextAnchor? quotedItem,
    Iterable<InputTarget> targetRefs = const [],
    List<String>? materialVersions,
    int attachmentCount = 0,
  }) {
    final id = const Uuid().v4();
    return InputRef._(
      messageId: id,
      persona: persona,
      scope: scope,
      localTime: localTime,
      offsetMinutes: localTime.timeZoneOffset.inMinutes,
      quotedItem: quotedItem,
      targetRefs: List.unmodifiable({
        if (quotedItem != null) _key(quotedItem),
        ...targetRefs,
      }),
      materialVersions: List.unmodifiable(
        materialVersions ??
            [for (var i = 0; i < attachmentCount; i++) '$id/$i'],
      ),
    );
  }

  final String messageId;
  final String persona;
  final String scope;
  final DateTime localTime;
  final int offsetMinutes;
  final PartnerContextAnchor? quotedItem;
  final List<InputTarget> targetRefs;
  final List<String> materialVersions;

  /// 聚焦和最近委托仅供查找。多义引用不能靠焦点或顺序裁掉候选。
  InputTarget? lookupTarget({InputTarget? focused, InputTarget? recent}) =>
      targetRefs.isEmpty ? focused ?? recent : exactTarget;

  InputTarget? get exactTarget =>
      targetRefs.length == 1 ? targetRefs.single : null;

  /// 旧版界面需要的完整引用继续只保存在同一行的 contextAnchor。
  Map<String, Object?> toJson() => {
    'messageId': messageId,
    'persona': persona,
    'scope': scope,
    'localTime': localTime.toUtc().toIso8601String(),
    'offsetMinutes': offsetMinutes,
    if (quotedItem != null) 'quotedItem': _encodeTarget(_key(quotedItem!)),
    'targetRefs': targetRefs.map(_encodeTarget).toList(),
    'materialVersions': materialVersions,
  };

  /// 只接受唯一原件。重复编号和缺失编号都不能借用前缀相似的另一条消息。
  static InputRef? findMessage(
    Iterable<Object?> history, {
    required String messageId,
    required String persona,
    required String scope,
  }) {
    InputRef? found;
    for (final payload in history) {
      final raw = metadataOfPayload(payload)?['inputRef'];
      if (raw is! Map ||
          raw['messageId'] != messageId ||
          raw['persona'] != persona ||
          raw['scope'] != scope) {
        continue;
      }
      if (found != null) return null;
      found = fromPayload(payload, persona: persona, scope: scope);
      if (found == null) return null;
    }
    return found;
  }

  /// 仅在原人格与会话内读取。缺身份的旧行、损坏或互相矛盾的引用不可用于执行。
  static InputRef? fromPayload(
    Object? payload, {
    required String persona,
    required String scope,
  }) {
    if (payload is! Map ||
        payload['role'] != 'user' ||
        payload['kind'] != SessionEntryKind.user) {
      return null;
    }
    final metadata = metadataOfPayload(payload);
    final raw = metadata?['inputRef'];
    if (metadata == null ||
        raw is! Map ||
        persona.trim().isEmpty ||
        scope.trim().isEmpty ||
        raw['persona'] != persona ||
        raw['scope'] != scope) {
      return null;
    }
    final id = raw['messageId'];
    final time = raw['localTime'];
    final offset = raw['offsetMinutes'];
    final targets = raw['targetRefs'];
    final versions = raw['materialVersions'];
    if (id is! String ||
        id.trim().isEmpty ||
        time is! String ||
        offset is! int ||
        offset.abs() > 24 * 60 ||
        targets is! List ||
        versions is! List ||
        versions.any((v) => v is! String || v.trim().isEmpty)) {
      return null;
    }
    final attachments = metadata['attachments'] ?? const [];
    if (attachments is! List || versions.length != attachments.length) {
      return null;
    }
    final at = DateTime.tryParse(time);
    if (at == null || !at.isUtc || metadata['createdAt'] != time) return null;
    final refs = <InputTarget>[];
    for (final item in targets) {
      final key = _decodeTarget(item);
      if (key == null) return null;
      refs.add(key);
    }
    final quote = PartnerContextAnchor.tryFromJson(metadata['contextAnchor']);
    if (quote != null) {
      if (_decodeTarget(raw['quotedItem']) != _key(quote) ||
          !refs.contains(_key(quote))) {
        return null;
      }
    } else if (metadata['contextAnchor'] != null || raw['quotedItem'] != null) {
      return null;
    }
    return InputRef._(
      messageId: id,
      persona: persona,
      scope: scope,
      localTime: at.toLocal(),
      offsetMinutes: offset,
      quotedItem: quote,
      targetRefs: List.unmodifiable(refs),
      materialVersions: List<String>.unmodifiable(versions),
    );
  }
}
