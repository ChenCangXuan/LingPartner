part of 'partner_desktop_chat_protocol.dart';

/// 只含本人可核对的一份草稿。原件、内部工作编号、执行参数和凭据不出电脑。
final class PartnerDesktopDraft {
  const PartnerDesktopDraft._(
    this.planId,
    this.previewId,
    this.kind,
    this.title,
    this.body,
    this.start,
    this.status,
    this.materials,
    this.batch,
    this.removed,
    this.undoRemainingMs,
    this.added,
    this.collectionSlots,
  );

  static const int maxUndoRemainingMs = 30 * 1000;

  final String planId, previewId, kind, title, body, status;
  final String? start;
  final List<PartnerNoteMaterial> materials;

  /// 仅传本次新存或沿用的结果。不传电脑资料库编号、路径、指纹或读取权限。
  final List<bool>? added;

  /// 收藏材料在原始发送批次中的 1 基序号。旧回执只按连续顺序兼容。
  final List<int> collectionSlots;
  final TodoBatch? batch;
  final int? removed;
  final int? undoRemainingMs;

  static const _versions = {
    'pending': 1,
    'confirming': 2,
    'cancelled': 2,
    'unknown': 2,
    'committed': 3,
    'undone': 4,
    'failed': 3,
  };
  int get version => _versions[status]!;
  static bool validState(Object? state, Object? version) =>
      version is int && _versions[state] == version;

  static final _digest = RegExp(r'^[0-9a-f]{64}$');
  static bool validPreview(Object? value) =>
      value is String && _digest.hasMatch(value);

  static List<int>? parseCollectionSlots(Object? value, {required int count}) {
    if (count < 1 ||
        count > partnerNoteMaterialLimit ||
        value is! List ||
        value.length != count) {
      return null;
    }
    final slots = <int>[];
    var previous = 0;
    for (final raw in value) {
      if (raw is! int ||
          raw < 1 ||
          raw > partnerNoteMaterialLimit ||
          raw <= previous) {
        return null;
      }
      slots.add(raw);
      previous = raw;
    }
    return List<int>.unmodifiable(slots);
  }

  static int? sequence(Object? id) {
    if (id is! String || !id.startsWith('chat_')) return null;
    final seq = int.tryParse(id.substring(5));
    if (seq == null ||
        seq < 1 ||
        seq >= 0x7fffffffffffffff ||
        'chat_$seq' != id) {
      return null;
    }
    return seq;
  }

  factory PartnerDesktopDraft.parse(Object? value) {
    final data = partnerLinkObject(value, const {
      'planId',
      'previewId',
      'kind',
      'title',
      'body',
      'start',
      'status',
      'version',
      'items',
      'materials',
      'added',
      'undoRemainingMs',
    });
    final kind = data['kind'];
    final start = data['start'];
    TodoBatch? batch;
    if (data.containsKey('items')) {
      try {
        batch = TodoBatch.parse(data['items']);
      } on FormatException {
        partnerLinkInvalid();
      }
      if (kind != 'task' ||
          data.containsKey('start') ||
          data['title'] != batch.title ||
          data['body'] != batch.body) {
        partnerLinkInvalid();
      }
    }
    List<PartnerNoteMaterial> materials = const [];
    List<int> collectionSlots = const [];
    if (data.containsKey('materials')) {
      if (kind != 'note' && kind != 'collection') partnerLinkInvalid();
      final rawMaterials = data['materials'];
      if (rawMaterials is! List) partnerLinkInvalid();
      final isCollection = kind == 'collection';
      final fields = {'name', 'action', if (isCollection) 'slot'};
      final wireMaterials = <Map<String, Object?>>[];
      final givenSlots = <int>[];
      bool? hasSlots;
      for (final raw in rawMaterials) {
        final material = partnerLinkObject(raw, fields);
        final presentsSlot = material.containsKey('slot');
        if (isCollection) {
          if (hasSlots != null && hasSlots != presentsSlot) {
            partnerLinkInvalid();
          }
          hasSlots = presentsSlot;
          if (presentsSlot) {
            final slot = material.remove('slot');
            if (slot is! int) partnerLinkInvalid();
            givenSlots.add(slot);
          }
        }
        wireMaterials.add(material);
      }
      materials =
          PartnerNoteMaterial.parseList(wireMaterials) ?? partnerLinkInvalid();
      if (isCollection) {
        collectionSlots = hasSlots == true
            ? parseCollectionSlots(givenSlots, count: materials.length) ??
                  partnerLinkInvalid()
            : List<int>.unmodifiable([
                for (var slot = 1; slot <= materials.length; slot++) slot,
              ]);
      }
    }
    int? undoRemainingMs;
    if (data.containsKey('undoRemainingMs')) {
      final remaining = data['undoRemainingMs'];
      if (remaining is! int ||
          remaining < 0 ||
          remaining > maxUndoRemainingMs ||
          kind != 'task' ||
          batch == null ||
          data['status'] != 'committed') {
        partnerLinkInvalid();
      }
      undoRemainingMs = remaining;
    }
    if (data['status'] == 'undone' ||
        !PartnerDesktopChatProtocol.validId(data['planId']) ||
        !validPreview(data['previewId']) ||
        !const {
          'work',
          'revise',
          'task',
          'note',
          'collection',
        }.contains(kind) ||
        !PartnerDesktopChatProtocol.validText(data['title'], limit: 256) ||
        !PartnerDesktopChatProtocol.validText(data['body']) ||
        !validState(data['status'], data['version']) ||
        (data.containsKey('start') &&
            (kind != 'task' ||
                start is! String ||
                start.length > 48 ||
                DateTime.tryParse(start) == null))) {
      partnerLinkInvalid();
    }
    if (kind == 'collection' &&
        (materials.isEmpty ||
            materials.any(
              (item) => item.action != PartnerNoteMaterialAction.save,
            ))) {
      partnerLinkInvalid();
    }
    if ((kind == 'note' || kind == 'collection') &&
        partnerNoteHasInternalReference(data['body'] as String)) {
      partnerLinkInvalid();
    }
    final added = data['added'];
    if (data.containsKey('added') &&
        (kind != 'collection' ||
            data['status'] != 'committed' ||
            added is! List ||
            added.length != materials.length ||
            added.any((value) => value is! bool))) {
      partnerLinkInvalid();
    }
    return PartnerDesktopDraft._(
      data['planId'] as String,
      data['previewId'] as String,
      kind as String,
      data['title'] as String,
      data['body'] as String,
      start as String?,
      data['status'] as String,
      materials,
      batch,
      null,
      undoRemainingMs,
      added is List ? List<bool>.unmodifiable(added.cast<bool>()) : null,
      collectionSlots,
    );
  }

  PartnerDesktopDraft withStatus(
    String next, {
    Object? removed,
    int? undoRemainingMs,
  }) {
    final remaining = next == 'committed'
        ? (undoRemainingMs ?? this.undoRemainingMs)
        : null;
    if (!_versions.containsKey(next) ||
        (next == 'undone'
            ? (batch == null ||
                  removed is! int ||
                  removed < 0 ||
                  removed > batch!.items.length)
            : removed != null)) {
      partnerLinkInvalid();
    }
    if ((undoRemainingMs != null && next != 'committed') ||
        (remaining != null &&
            (remaining < 0 ||
                remaining > maxUndoRemainingMs ||
                batch == null ||
                kind != 'task'))) {
      partnerLinkInvalid();
    }
    return PartnerDesktopDraft._(
      planId,
      previewId,
      kind,
      title,
      body,
      start,
      next,
      materials,
      batch,
      removed as int?,
      remaining,
      next == 'committed' ? added : null,
      collectionSlots,
    );
  }
}
