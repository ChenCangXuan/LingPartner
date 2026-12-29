part of 'local_rpc_protocol.dart';

void _validateNoteReadResult(RpcValues params, RpcValues result) {
  if (params.containsKey('noteId')) {
    final Object? cover = result['cover'];
    final Object? occurredAt = result['occurredAt'];
    const allowed = {
      'noteId',
      'title',
      'text',
      'version',
      'kind',
      'occurredAt',
      'updatedAt',
      'cover',
      'hasAttachments',
    };
    if ((result.containsKey('hasAttachments') &&
            result['hasAttachments'] is! bool) ||
        result.keys.any((String key) => !allowed.contains(key)) ||
        result['noteId'] != params['noteId'] ||
        result['title'] is! String ||
        result['text'] is! String ||
        !positiveRpcInt(result['version']) ||
        result['kind'] is! String ||
        (result['kind'] as String).isEmpty ||
        !validRpcCount(result['updatedAt']) ||
        (occurredAt != null && !validRpcCount(occurredAt)) ||
        (cover != null && (cover is! String || !_coverWires.contains(cover)))) {
      throw LocalRpcError.invalidResult;
    }
    return;
  }
  final Object? items = result['items'];
  final int limit = (params['limit'] as int?) ?? 20;
  if (items is! List ||
      items.length > limit ||
      result.keys.any((String key) => key != 'items' && key != 'cursor') ||
      (result.containsKey('cursor') && !validRpcCount(result['cursor']))) {
    throw LocalRpcError.invalidResult;
  }
  for (final Object? item in items) {
    if (item is! RpcValues ||
        item.length != 4 ||
        !validRpcId(item['noteId']) ||
        item['title'] is! String ||
        !positiveRpcInt(item['version']) ||
        !validRpcCount(item['updatedAt'])) {
      throw LocalRpcError.invalidResult;
    }
  }
}
