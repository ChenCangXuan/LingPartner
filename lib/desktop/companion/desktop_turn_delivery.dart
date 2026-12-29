part of 'desktop_turn.dart';

extension _DesktopTurnDelivery on DesktopTurn {
  Future<DesktopAnswer> _deliveryAnswer(
    RpcValues data,
    Future<void> Function()? beforeDispatch,
  ) async {
    final create = delivery;
    final raw = data['proposals'];
    if (create == null ||
        data.keys.any((k) => k != 'reply' && k != 'proposals') ||
        (data.containsKey('reply') && data['reply'] is! String) ||
        raw is! List ||
        raw.length < 2 ||
        raw.length > 3) {
      throw const FormatException();
    }
    final parts = <String, RpcValues>{};
    final batch = currentDesktopChatMaterialBatch;
    for (final item in raw) {
      if (item is! RpcValues ||
          item.containsKey(DesktopChatMaterialBatch.proposalKey)) {
        throw const FormatException();
      }
      final kind = item['kind'];
      if (kind is! String ||
          !const {'note', 'task', 'collection'}.contains(kind) ||
          parts.containsKey(kind)) {
        throw const FormatException();
      }
      if (kind == 'task' && !item.containsKey('items')) {
        // 单条待办也沿用原批次的回执和撤销范围。
        final row = Map<String, Object?>.of(item)..remove('kind');
        parts[kind] = {
          'kind': 'task',
          'items': [row],
        };
      } else if (kind == 'note' && item.containsKey('materials')) {
        parts[kind] = _noteInDelivery(item, batch);
      } else {
        parts[kind] = item;
      }
    }
    if (batch != null && batch.requested.isNotEmpty) {
      // 只有用户本轮原话可以增加这一项；只插入正文的操作绝不包含收藏。
      parts.putIfAbsent('collection', () => {'kind': 'collection'});
    }
    final ready = <RpcValues>[];
    for (final kind in const ['note', 'task', 'collection']) {
      final part = parts[kind];
      if (part == null) continue;
      ready.add(await desktopTurnProposal(part, beforeDispatch));
    }
    if (beforeDispatch != null) await beforeDispatch();
    return DesktopAnswer('请分别核对这几项。', delivery: create(ready));
  }

  RpcValues _noteInDelivery(RpcValues note, DesktopChatMaterialBatch? batch) {
    final materials = note['materials'];
    final body = note['body'];
    if (batch == null ||
        materials is! List ||
        materials.isEmpty ||
        materials.length > batch.materials.length ||
        body is! String) {
      throw const FormatException();
    }
    final insertions = <RpcValues>[];
    final seen = <int>{};
    for (final row in materials) {
      if (row is! RpcValues ||
          row.length != 2 ||
          row['attachment'] is! int ||
          row['save'] is! bool) {
        throw const FormatException();
      }
      final slot = row['attachment'] as int;
      if (slot < 1 ||
          slot > batch.materials.length ||
          !seen.add(slot) ||
          (row['save'] == true && !batch.requested.contains(slot))) {
        throw const FormatException();
      }
      if (body.contains('{{附件$slot}}')) {
        insertions.add({'attachment': slot, 'save': false});
      } else if (row['save'] != true) {
        throw const FormatException();
      }
    }
    final result = Map<String, Object?>.of(note)..remove('materials');
    if (insertions.isNotEmpty) result['materials'] = insertions;
    return result;
  }
}

String _insertionPrompt(DesktopChatMaterialBatch batch) {
  if (batch.insertions.isEmpty || batch.excludesNote) return '';
  final refs = [for (final slot in batch.insertions) '{{附件$slot}}'].join('、');
  final grouped = batch.asksForTask
      ? '同轮有个人待办，必须用 proposals 数组分别提供 note、task，用户要求收藏时还要提供 collection。'
      : '';
  return '\n$grouped用户指定插入的原件必须在 note 的 body 准确位置分别出现 $refs。'
      '每个占位符都要在 materials 列明；不可以文字说明、表格摘录或文件名代替。';
}

/// 仅核对可解析的草稿。截断、工具调用、无法解析与纯澄清回复由各自路径处理。
bool _incompleteMaterialReply(
  ModelResponse response,
  DesktopChatMaterialBatch batch,
) {
  if (response.interrupted ||
      response.wantsTools ||
      response.finishReason == 'length' ||
      batch.insertions.isEmpty ||
      batch.excludesNote) {
    return false;
  }
  final text = response.content.trim();
  final raw = text.startsWith('```json') && text.endsWith('```')
      ? text.substring(7, text.length - 3).trim()
      : text;
  if (!raw.startsWith('{')) return false;
  final Object? value;
  try {
    value = jsonDecode(raw);
  } on FormatException {
    return false;
  }
  if (value is! RpcValues) return false;
  final proposals = value['proposals'];
  final rows = proposals is List ? proposals : [value['proposal']];
  if (rows.any((r) => r is! RpcValues)) return false;
  final parts = rows.cast<RpcValues>();
  if (batch.asksForTask && !parts.any((p) => p['kind'] == 'task')) return true;
  final notes = parts.where((p) => p['kind'] == 'note');
  if (notes.isEmpty) return batch.asksForTask;
  if (notes.length != 1) return false;
  final body = notes.single['body'];
  final items = notes.single['materials'];
  if (body is! String || items is! List) return true;
  return batch.insertions.any(
    (slot) =>
        !body.contains('{{附件$slot}}') ||
        !items.any((r) => r is RpcValues && r['attachment'] == slot),
  );
}
