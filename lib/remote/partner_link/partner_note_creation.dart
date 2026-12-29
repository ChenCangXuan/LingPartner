/// 手机确认新增笔记时可见的附件安排。
///
/// 这里只描述原件名与插入、保存资料库的动作，不承载电脑附件编号、摘要、
/// 暂存路径或内部链接。正文里的内部链接由电脑改写后再送往手机。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

const int partnerNoteMaterialLimit = 32;

bool partnerNoteHasInternalReference(String text) =>
    text.toLowerCase().contains('attachment://') || text.contains('{{附件');

String partnerNoteDraftDigest({
  bool collection = false,
  required String sessionId,
  required String persona,
  required String messageId,
  required Object? planId,
  required Object? title,
  required Object? rawBody,
  required String visibleBody,
  required List<PartnerNoteMaterial> materials,
  required List<Map<String, Object?>> binding,
}) => sha256
    .convert(
      utf8.encode(
        jsonEncode([
          collection ? 'desktop-collection-draft-v1' : 'desktop-note-draft-v1',
          sessionId,
          persona,
          'main',
          messageId,
          planId,
          1,
          collection ? 'collection' : 'note',
          title,
          rawBody,
          visibleBody,
          [for (final material in materials) material.toWire()],
          binding,
        ]),
      ),
    )
    .toString();

enum PartnerNoteMaterialAction {
  insert('insert'),
  save('save'),
  insertAndSave('insertAndSave');

  const PartnerNoteMaterialAction(this.wire);

  final String wire;

  String get instruction => switch (this) {
    insert => '插入到笔记',
    save => '保存到电脑资料库',
    insertAndSave => '插入到笔记，并保存到电脑资料库',
  };

  static PartnerNoteMaterialAction? parse(Object? value) {
    for (final action in values) {
      if (action.wire == value) return action;
    }
    return null;
  }
}

final class PartnerNoteMaterial {
  const PartnerNoteMaterial({required this.name, required this.action});

  final String name;
  final PartnerNoteMaterialAction action;

  String get instruction => action.instruction;

  Map<String, Object?> toWire() => {'name': name, 'action': action.wire};

  static final _invalidName = RegExp(r'[\\/:*?"<>|\x00-\x1f\x7f]');
  static final _reservedName = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  );

  static bool validName(Object? value) =>
      value is String &&
      value.trim().isNotEmpty &&
      value == value.trim() &&
      !value.endsWith('.') &&
      utf8.encode(value).length <= 255 &&
      !_invalidName.hasMatch(value) &&
      !_reservedName.hasMatch(value);

  static List<PartnerNoteMaterial>? parseList(Object? raw) {
    if (raw is! List || raw.isEmpty || raw.length > partnerNoteMaterialLimit) {
      return null;
    }
    final materials = <PartnerNoteMaterial>[];
    for (final value in raw) {
      if (value is! Map ||
          value.length != 2 ||
          !value.containsKey('name') ||
          !value.containsKey('action')) {
        return null;
      }
      final name = value['name'];
      final action = PartnerNoteMaterialAction.parse(value['action']);
      if (!validName(name) || action == null) return null;
      materials.add(PartnerNoteMaterial(name: name as String, action: action));
    }
    return List<PartnerNoteMaterial>.unmodifiable(materials);
  }
}
