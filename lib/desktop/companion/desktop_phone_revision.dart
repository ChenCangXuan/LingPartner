part of 'desktop_phone_actions.dart';

typedef _RevisionSource = ({String workId, String name, String fileId});

extension on DesktopPhoneActions {
  /// 已交付的原件可能不在手机的进行中列表。只在同一配对和当前工作板中
  /// 反查，首次提交后再固定为提案中的原工作。普通改要求仍受原列表范围限制。
  Future<_RevisionSource?> _revisionSource(
    WorkActionRequest request, {
    String? id,
  }) async {
    final reader = runs?.results;
    final digest = request.originalDigest;
    if (reader == null ||
        digest == null ||
        request.kind != WorkActionKind.update) {
      return null;
    }
    final index = WorkIndex(_plans.db, _plans.scope);
    if (id == null) {
      final matches = await index.current(
        allowed: (key) => _plans.reference(key.workId) == request.workId,
      );
      if (matches.length != 1) return null;
      id = matches.single.key.workId;
    }
    if (_plans.reference(id) != request.workId) return null;
    final work = await _work.handle(_owner, 'work.read', {'workId': id});
    if (work['stage'] != 'done' ||
        work['version'] != request.version ||
        work['rev'] != request.rev) {
      return null;
    }
    try {
      final match = await reader.matchOriginal(id, digest);
      if (match == null) return null;
      return (workId: id, name: match.name, fileId: match.id);
    } on Exception {
      // 私有成品可能已被移走。不得退回普通 update 或拿同名文件代替。
      return null;
    }
  }

  /// 用户在电脑同意后才能提取原文。原件仅传给本次执行，不写进提案或回执。
  Future<({String workId, String originals})?> _readRevision(
    DesktopPhoneRequest saved,
  ) async {
    final id = saved.workId;
    if (id == null) return null;
    final source = await _revisionSource(saved.request, id: id);
    if (source == null) return null;
    try {
      final data = await runs!.results.revisionOriginal(id, source.fileId);
      return (workId: id, originals: data);
    } on Exception {
      return null;
    }
  }
}
