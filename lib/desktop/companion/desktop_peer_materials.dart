part of 'desktop_peer_chat.dart';

final _planMaterialId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _planMaterialControl = RegExp(r'[\x00-\x1f\x7f]');
const _planMaterialBaseKeys = {
  'id',
  'name',
  'mime',
  'size',
  'sha256',
  'saveToLibrary',
  'reused',
  'inserted',
};

typedef _ProjectedNoteDraft = ({
  String body,
  List<PartnerNoteMaterial> materials,
  List<Map<String, Object?>> binding,
});

typedef _InternalNoteMaterial = ({
  String id,
  String name,
  bool saveToLibrary,
  bool inserted,
});

bool planMaterialsAllowed(RpcValues plan) =>
    !plan.containsKey('materials') ||
    planMaterialsValid(
      plan['materials'],
      committed: plan['status'] == 'committed',
    );

bool planMaterialsValid(Object? raw, {bool committed = false}) {
  if (raw is! List || raw.isEmpty || raw.length > 32) return false;
  final ids = <String>{};
  var total = 0;
  for (final value in raw) {
    final fields = {..._planMaterialBaseKeys, if (committed) 'result'};
    if (value is! RpcValues ||
        value.length != fields.length ||
        !fields.containsAll(value.keys)) {
      return false;
    }
    final id = value['id'];
    final name = value['name'];
    final mime = value['mime'];
    final size = value['size'];
    final digest = value['sha256'];
    final save = value['saveToLibrary'];
    final reused = value['reused'];
    final inserted = value['inserted'];
    if (id is! String ||
        !_planMaterialId.hasMatch(id) ||
        !ids.add(id) ||
        !PartnerNoteMaterial.validName(name) ||
        mime is! String ||
        mime.length > 128 ||
        _planMaterialControl.hasMatch(mime) ||
        size is! int ||
        size < 1 ||
        size > 32 * 1024 * 1024 ||
        digest is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest) ||
        save is! bool ||
        reused is! bool ||
        inserted is! bool ||
        (!save && !inserted)) {
      return false;
    }
    final expectedResult = reused
        ? 'reused'
        : save
        ? 'saved'
        : 'inserted';
    if (committed
        ? value['result'] != expectedResult
        : value.containsKey('result')) {
      return false;
    }
    total += size;
    if (total > 32 * 1024 * 1024) return false;
  }
  return true;
}

String planMaterialSummary(Object? raw) {
  if (raw is! List || raw.isEmpty) return '';
  var saved = 0, reused = 0, inserted = 0;
  for (final value in raw) {
    if (value is! RpcValues) continue;
    if (value['reused'] == true) {
      reused++;
    } else if (value['saveToLibrary'] == true) {
      saved++;
    }
    if (value['inserted'] == true) inserted++;
  }
  final parts = [
    if (saved > 0) '已存入资料库 $saved 份',
    if (reused > 0) '沿用已有资料 $reused 份',
    if (inserted > 0) '已插入笔记 $inserted 份',
  ];
  return parts.isEmpty ? '' : ' ${parts.join('，')}。';
}

extension _CollectionMessage on DesktopPeerChat {
  Future<RpcValues> _collectionMessage(
    String persona,
    String messageId,
    RpcValues plan,
  ) async {
    final access = _drafts;
    const hidden = <String, Object?>{'text': '请回电脑查看这次资料收藏。'};
    if (access == null ||
        access.sessionId.isEmpty ||
        !PartnerLinkScopes.canDecide(access.scopes, 'collection')) {
      return hidden;
    }
    try {
      await access.recheck();
    } on Object {
      return hidden;
    }
    final draft = _projectDraft(persona, messageId, plan, null);
    if (draft == null) throw LocalRpcError.invalidResult;
    final text = switch (plan['status']) {
      'pending' => '请确认要存入资料库的文件。',
      'confirming' => '电脑正在处理这次资料收藏，请稍候。',
      'committed' => planMaterialSummary(plan['materials']).trim(),
      'cancelled' => '已取消这次资料收藏。',
      'failed' => '这次资料收藏未能保存，请回电脑核对原记录。',
      'unknown' => '这次资料收藏的结果尚未核实，请回电脑核对原记录。',
      _ => throw LocalRpcError.invalidResult,
    };
    if (text.isEmpty) throw LocalRpcError.invalidResult;
    return {'text': text, 'draft': draft};
  }
}

_ProjectedNoteDraft? _projectNotePlan(
  RpcValues plan, {
  required bool committed,
}) {
  final rawBody = plan['body'];
  if (rawBody is! String) return null;
  final displayed = DesktopPeerChat._displayBody(rawBody);
  if (displayed is! String) return null;
  final raw = plan['materials'];
  if (plan.containsKey('materials') && raw is! List) return null;
  final rows = <_InternalNoteMaterial>[];
  final names = <String, String>{};
  final binding = <Map<String, Object?>>[];
  if (raw != null) {
    if (!planMaterialsValid(raw, committed: committed)) return null;
    for (final value in raw as List) {
      final item = value as RpcValues;
      final id = item['id'] as String;
      final name = item['name'] as String;
      rows.add((
        id: id,
        name: name,
        saveToLibrary: item['saveToLibrary'] as bool,
        inserted: item['inserted'] as bool,
      ));
      names[id] = name;
      binding.add({
        'id': id,
        'name': name,
        'size': item['size'],
        'sha256': item['sha256'],
        'mime': item['mime'],
        'saveToLibrary': item['saveToLibrary'],
        'reused': item['reused'],
        'inserted': item['inserted'],
      });
    }
  }
  if (plan['kind'] == 'collection') {
    final record = plan['recordId'];
    if (rows.isEmpty ||
        rows.any((row) => !row.saveToLibrary || row.inserted) ||
        (committed
            ? record is! String || record != rows.first.id
            : plan.containsKey('recordId'))) {
      return null;
    }
  }
  final insertedIds = {
    for (final row in rows)
      if (row.inserted) row.id,
  };
  final references = PortableNoteAttachment.referenceIds(displayed);
  if (references.length != insertedIds.length ||
      !references.containsAll(insertedIds)) {
    return null;
  }
  final body = displayNoteReferences(
    displayed,
    names: names,
    allowEmpty: false,
  );
  if (body == null) return null;
  final materials = [
    for (final row in rows)
      PartnerNoteMaterial(
        name: row.name,
        action: row.saveToLibrary && row.inserted
            ? PartnerNoteMaterialAction.insertAndSave
            : row.saveToLibrary
            ? PartnerNoteMaterialAction.save
            : PartnerNoteMaterialAction.insert,
      ),
  ];
  return (
    body: body,
    materials: List<PartnerNoteMaterial>.unmodifiable(materials),
    binding: List<Map<String, Object?>>.unmodifiable(binding),
  );
}
