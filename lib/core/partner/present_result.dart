/// Stable references only. Never derive targets from a title or message text.
enum PresentKind { note, task }

enum PresentSource { phone, desktop, pairedDesktop }

/// Direct writes coexist with proposals. Keep the original position even if
/// the user confirms the proposals in reverse order. No note text is persisted.
typedef SavedNoteRef = ({String id, int afterPlans});

List<SavedNoteRef> decodeSavedNotes(Object? raw) {
  if (raw is! List) return const [];
  final seen = <String>{};
  final notes = <SavedNoteRef>[];
  for (final item in raw) {
    if (item case {'id': final String id, 'afterPlans': final int at}) {
      if (id.trim().isNotEmpty && at >= 0 && seen.add(id)) {
        notes.add((id: id, afterPlans: at));
      }
    }
  }
  return List.unmodifiable(notes);
}

String presentPreview(String body) =>
    String.fromCharCodes(body.trim().runes.take(160))
        .replaceAll(RegExp(r'\s+'), ' ');

/// On a paired device, id is an opaque receipt bound to the original message.
/// It can never be used to address a phone database.
final class PresentResult {
  const PresentResult({
    required this.source,
    required this.kind,
    required this.id,
    required this.title,
    this.preview = '',
    this.available = true,
    this.folder,
    this.start,
    this.parent,
    this.afterPlans = 0,
  });

  /// 桌面批次的顺序来自同一份冻结草稿和已核验的写入回执。
  /// 对应关系不完整时不猜测某条记录属于哪项任务。
  static List<PresentResult> desktopReceipts(Map<String, Object?> plan) {
    final items = plan['items'];
    if (items == null) return [?desktopReceipt(plan)];
    final records = plan['recordIds'];
    final removed = plan['removedIds'];
    final undone = plan['status'] == 'undone';
    if (plan['kind'] != 'task' ||
        (!undone && plan['status'] != 'committed') ||
        items is! List ||
        items.isEmpty ||
        records is! List ||
        records.length != items.length ||
        records.toSet().length != records.length ||
        (undone &&
            (removed is! List || !records.toSet().containsAll(removed))) ||
        (!undone && removed != null)) {
      return const [];
    }
    final result = <PresentResult>[];
    for (final (index, item) in items.indexed) {
      if (item is! Map<String, Object?>) return const [];
      final id = records[index];
      if (removed is List && removed.contains(id)) continue;
      final row = desktopReceipt({
        ...item,
        'kind': 'task',
        'status': 'committed',
        'recordId': id,
      });
      if (row == null) return const [];
      result.add(row);
    }
    return List.unmodifiable(result);
  }

  static PresentResult? desktopReceipt(Map<String, Object?> plan) {
    final id = plan['recordId'];
    final kind = plan['kind'];
    final title = plan['title'];
    final body = plan['body'];
    final taskId = kind == 'task' && id is String ? int.tryParse(id) : null;
    if (plan['status'] != 'committed' ||
        id is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id) ||
        title is! String ||
        title.trim().isEmpty ||
        body is! String ||
        (kind != 'note' && kind != 'task') ||
        (kind == 'task' &&
            (taskId == null || taskId <= 0 || taskId.toString() != id))) {
      return null;
    }
    return PresentResult(
      source: PresentSource.desktop,
      kind: kind == 'note' ? PresentKind.note : PresentKind.task,
      id: id,
      title: title,
      preview: presentPreview(body),
      start: DateTime.tryParse(plan['start'] as String? ?? '')?.toLocal(),
    );
  }

  final PresentSource source;
  final PresentKind kind;
  final String id;
  final String title;
  final String preview;
  final bool available;
  final String? folder;
  final DateTime? start;
  final String? parent;
  final int afterPlans;

  (PresentSource, PresentKind, String) get identity => (source, kind, id);

  String get label {
    final name = folder?.trim();
    return switch (kind) {
      PresentKind.note =>
        name == null || name.isEmpty ? '已写入笔记' : '已写入笔记 · $name',
      PresentKind.task => '已加入我的待办',
    };
  }

  String get description {
    if (!available) return '';
    if (kind == PresentKind.note) return preview;
    final when = start?.toLocal();
    return [
      when == null ? '未安排时间' : when.toString().substring(0, 16),
      if (parent != null) '所属任务 · $parent',
    ].join(' · ');
  }
}

/// Paired reads return the current version only on an explicit tap.
typedef PresentDetail = ({
  String title,
  String body,
  DateTime? start,
  String? parent,
  bool? done,
});

/// Keep the tool order, even when proposals complete out of order.
List<PresentResult> groupPresentResults(
  List<PresentResult> direct,
  List<List<PresentResult>> plans,
) {
  if (direct.isEmpty && plans.isEmpty) return const [];
  final ordered = <(PresentSource, PresentKind, String), PresentResult>{};
  void add(PresentResult item) =>
      ordered.putIfAbsent(item.identity, () => item);
  var i = 0;
  for (final result in direct) {
    while (i < plans.length && i < result.afterPlans) {
      plans[i++].forEach(add);
    }
    add(result);
  }
  while (i < plans.length) {
    plans[i++].forEach(add);
  }
  return ordered.values.toList(growable: false);
}
