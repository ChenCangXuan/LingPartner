import '../../core/partner/present_result.dart';
import '../../ui/partner/partner_collection_state.dart';
import '../desktop_note_material.dart';
import '../local_rpc_types.dart';

/// 只显示绑定这条消息的冻结清单。成功状态要求核对当前回执、原件身份及来源。
CollectionMessage desktopCollectionMessage({
  required String persona,
  required RpcValues message,
  required RpcValues plan,
  required bool busy,
}) {
  final id = plan['planId'];
  final messageId = message['id'];
  final revision = plan['version'];
  final materials = plan['materials'];
  final slots = plan['collectionSlots'];
  final readings = plan['collectionReadings'];
  final status = plan['status'];
  if (message['role'] != 'assistant' ||
      id is! String ||
      message['planId'] != id ||
      messageId is! String ||
      revision is! int ||
      plan['kind'] != 'collection' ||
      materials is! List ||
      slots is! List ||
      materials.length != slots.length ||
      materials.isEmpty ||
      status == 'committed' &&
          (readings is! List || readings.length != slots.length)) {
    throw const FormatException();
  }
  final request = (
    source: PresentSource.desktop,
    scope: persona,
    messageId: messageId,
    requestId: id,
  );
  final items = <int, CollectionItem>{};
  final ids = <String>{};
  var last = 0;
  for (final (index, raw) in materials.indexed) {
    final slot = slots[index];
    if (slot is! int || slot <= last || raw is! RpcValues) {
      throw const FormatException();
    }
    last = slot;
    final wire = Map<String, Object?>.of(raw);
    final result = wire.remove('result');
    final material = DesktopNoteMaterial.parse(wire);
    if (material == null ||
        material.stage != null ||
        !ids.add(material.id) ||
        !material.saveToLibrary ||
        material.inserted) {
      throw const FormatException();
    }
    final summary = (name: material.name, origin: '原附件', bytes: material.size);
    if (status != 'committed') {
      if (result != null || readings != null) throw const FormatException();
      final phase = switch ((status, revision)) {
        ('pending', 1) =>
          busy ? CollectionPhase.saving : CollectionPhase.pending,
        ('confirming', 2) => CollectionPhase.saving,
        ('cancelled', 2) => CollectionPhase.cancelled,
        ('failed', 3) => CollectionPhase.failed,
        _ => CollectionPhase.unknown,
      };
      items[slot] = CollectionItem(phase: phase, summary: summary);
      continue;
    }
    final read = (readings as List)[index];
    if (revision != 3 ||
        read is! RpcValues ||
        read['id'] != material.id ||
        read['source'] is! String ||
        result != (material.reused ? 'reused' : 'saved') ||
        index == 0 && plan['recordId'] != material.id) {
      throw const FormatException();
    }
    items[slot] = CollectionItem(
      phase: material.reused ? CollectionPhase.reused : CollectionPhase.saved,
      summary: summary,
      original: (
        request: request,
        slot: slot,
        id: material.id,
        sha256: material.hash,
        librarySource: read['source'] as String,
      ),
      access: switch (read['access']) {
        'readable' => OriginalAccess.allowed,
        'missing' => OriginalAccess.missing,
        'denied' => OriginalAccess.denied,
        _ => OriginalAccess.unavailable,
      },
    ).checked(request, slot);
  }
  return CollectionMessage(
    request: request,
    revision: revision,
    items: items,
    canDecide: !busy && status == 'pending' && revision == 1,
  );
}
