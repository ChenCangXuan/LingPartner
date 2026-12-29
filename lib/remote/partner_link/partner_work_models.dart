part of 'partner_work_preview.dart';

final _reference = RegExp(r'^[0-9a-f]{32}$');
final _label = RegExp(
  r'^[\p{L}\p{M}\p{N} ._+·，。、！？（）《》【】()\-]+$',
  unicode: true,
);

/// 只允许单行展示名。目录、网址、转义路径、换行和控制符整段舍弃。
String? workDisplayLabel(Object? raw, {required int max}) {
  if (raw is! String || raw.length > max || !_label.hasMatch(raw)) return null;
  final label = raw.trim();
  return label.isEmpty ? null : label;
}

String _workId(Object? value) {
  if (value is! String || !_reference.hasMatch(value)) partnerLinkInvalid();
  return value;
}

String _readLabel(Object? value, int max) =>
    workDisplayLabel(value, max: max) ?? partnerLinkInvalid();

final class WorkPreview {
  const WorkPreview(this.items, {required this.more});
  final List<WorkPreviewItem> items;
  final bool more;

  Map<String, Object?> toJson() => {
    'items': [for (final item in items) item.toJson()],
    'more': more,
  };

  static WorkPreview parse(Object? raw) {
    final map = partnerLinkObject(raw, const {'items', 'more'});
    final rows = map['items'];
    final more = map['more'];
    if (more is! bool ||
        rows is! List ||
        rows.length > PartnerWorkPreview.limit ||
        (more && rows.length != PartnerWorkPreview.limit)) {
      partnerLinkInvalid();
    }
    final items = [for (final row in rows) WorkPreviewItem.parse(row)];
    if (items.map((item) => item.workId).toSet().length != items.length) {
      partnerLinkInvalid();
    }
    return WorkPreview(List.unmodifiable(items), more: more);
  }
}

/// 标识仅在当前配对内有效，不可作本机工作、项目或会话的数据库键。
final class WorkPreviewItem {
  const WorkPreviewItem({
    required this.workId,
    required this.title,
    required this.status,
    this.projectId,
    this.projectName,
    this.leadId,
    this.leadName,
  });

  final String workId, title, status;
  final String? projectId, projectName, leadId, leadName;

  Map<String, String> toJson() => {
    'workId': workId,
    'title': title,
    'status': status,
    'projectId': ?projectId,
    'projectName': ?projectName,
    'leadId': ?leadId,
    'leadName': ?leadName,
  };

  static WorkPreviewItem parse(Object? raw) {
    final map = partnerLinkObject(raw, const {
      'workId',
      'title',
      'status',
      'projectId',
      'projectName',
      'leadId',
      'leadName',
    });
    return WorkPreviewItem(
      workId: _workId(map['workId']),
      title: _readLabel(map['title'], 120),
      status: _readLabel(map['status'], 72),
      projectId: map.containsKey('projectId')
          ? _workId(map['projectId'])
          : null,
      projectName: map.containsKey('projectName')
          ? _readLabel(map['projectName'], 32)
          : null,
      leadId: map.containsKey('leadId') ? _workId(map['leadId']) : null,
      leadName: map.containsKey('leadName')
          ? _readLabel(map['leadName'], 24)
          : null,
    );
  }
}

/// 同一次工作板读取的进度。手机只接收数字与展示名，不接收材料和问题正文。
final class WorkPreviewDetail {
  const WorkPreviewDetail({
    required this.item,
    required this.version,
    required this.rev,
    required this.updatedAt,
    this.dueAt,
    required this.blocked,
    required this.questions,
    required this.pendingOperations,
    required this.requirements,
    required this.missing,
    required this.checking,
    required this.rejected,
  });

  final WorkPreviewItem item;
  final int version, rev, updatedAt;
  final int? dueAt;
  final bool blocked;
  final int questions,
      pendingOperations,
      requirements,
      missing,
      checking,
      rejected;

  Map<String, Object?> toJson() => {
    'item': item.toJson(),
    'version': version,
    'rev': rev,
    'updatedAt': updatedAt,
    'dueAt': ?dueAt,
    'blocked': blocked,
    'questions': questions,
    'pendingOperations': pendingOperations,
    'requirements': requirements,
    'missing': missing,
    'checking': checking,
    'rejected': rejected,
  };

  static WorkPreviewDetail parse(Object? raw) {
    final map = partnerLinkObject(raw, const {
      'item',
      'version',
      'rev',
      'updatedAt',
      'dueAt',
      'blocked',
      'questions',
      'pendingOperations',
      'requirements',
      'missing',
      'checking',
      'rejected',
    });
    int number(String key, {int min = 0}) {
      final value = map[key];
      if (value is! int || value < min || value > 0x7fffffff) {
        partnerLinkInvalid();
      }
      return value;
    }

    final blocked = map['blocked'];
    final updated = partnerLinkMillis(map['updatedAt']);
    final due = partnerLinkMillis(map['dueAt']);
    final requirements = number('requirements');
    final missing = number('missing');
    final checking = number('checking');
    final rejected = number('rejected');
    if (blocked is! bool ||
        updated == null ||
        updated < 0 ||
        (map.containsKey('dueAt') && (due == null || due < 0)) ||
        missing + checking + rejected > requirements) {
      partnerLinkInvalid();
    }
    return WorkPreviewDetail(
      item: WorkPreviewItem.parse(map['item']),
      version: number('version', min: 1),
      rev: number('rev', min: 1),
      updatedAt: updated,
      dueAt: due,
      blocked: blocked,
      questions: number('questions'),
      pendingOperations: number('pendingOperations'),
      requirements: requirements,
      missing: missing,
      checking: checking,
      rejected: rejected,
    );
  }
}
