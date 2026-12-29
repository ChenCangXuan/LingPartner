/// 工作列表的阅读锚点与草稿存储（契约 `08` §8.5.1）。
///
/// 列表进入详情再返回时恢复搜索词、筛选、相对位置、展开项与原草稿；
/// 刷新重排后先按 `workId` 找原项，原项不在就落到相邻位置，不跳回顶部。
/// 切换伙伴或账号时清空当前可见缓存与草稿。
library;

import 'package:flutter/foundation.dart';

import 'worker_filter_semantics.dart';

/// 不可变的列表/详情返回锚点。
@immutable
final class HistoryAnchor {
  const HistoryAnchor({
    this.query = '',
    this.persona,
    this.filter = 'all',
    this.workId,
    this.visibleIndex = 0,
    this.relativeOffset = 0,
    this.expandedItemIds = const <String>{},
    this.draft = '',
  });

  final String query;
  final String? persona;
  final String filter;
  final String? workId;
  final int visibleIndex;
  final double relativeOffset;
  final Set<String> expandedItemIds;
  final String draft;

  MissionBoardFilter get boardFilter => MissionBoardFilter.fromKey(filter);

  HistoryAnchor copyWith({
    String? query,
    String? persona,
    String? filter,
    String? workId,
    int? visibleIndex,
    double? relativeOffset,
    Set<String>? expandedItemIds,
    String? draft,
  }) => HistoryAnchor(
    query: query ?? this.query,
    persona: persona ?? this.persona,
    filter: filter ?? this.filter,
    workId: workId ?? this.workId,
    visibleIndex: visibleIndex ?? this.visibleIndex,
    relativeOffset: relativeOffset ?? this.relativeOffset,
    expandedItemIds: Set<String>.unmodifiable(
      expandedItemIds ?? this.expandedItemIds,
    ),
    draft: draft ?? this.draft,
  );
}

/// 恢复锚点后应落到的行位置。
@immutable
final class HistoryAnchorTarget {
  const HistoryAnchorTarget({
    required this.index,
    required this.offset,
    required this.matchedWorkId,
  });

  final int index;
  final double offset;
  final bool matchedWorkId;
}

/// 优先按 `workId` 定位；原项消失时落到原来的相邻序号（夹在当前范围内），
/// 不跳回顶部。
HistoryAnchorTarget resolveHistoryAnchorTarget({
  required List<String> workIds,
  required HistoryAnchor anchor,
  required int fallbackVisibleIndex,
}) {
  if (workIds.isEmpty) {
    return HistoryAnchorTarget(
      index: 0,
      offset: anchor.relativeOffset,
      matchedWorkId: false,
    );
  }
  final String? id = anchor.workId;
  if (id != null && id.isNotEmpty) {
    final int found = workIds.indexOf(id);
    if (found >= 0) {
      return HistoryAnchorTarget(
        index: found,
        offset: anchor.relativeOffset,
        matchedWorkId: true,
      );
    }
  }
  final int desired = anchor.workId != null
      ? anchor.visibleIndex
      : fallbackVisibleIndex;
  final int clamped = desired.clamp(0, workIds.length - 1);
  return HistoryAnchorTarget(
    index: clamped,
    offset: anchor.relativeOffset,
    matchedWorkId: false,
  );
}

/// 页面级阅读记忆：保存锚点与按工作身份分开的未提交草稿。
final class WorkerHistoryMemory extends ChangeNotifier {
  WorkerHistoryMemory([this._persona]);

  static final WorkerHistoryMemory shared = WorkerHistoryMemory();

  String? _persona;
  int _identityRevision = 0;
  final Map<String, HistoryAnchor> _anchors = <String, HistoryAnchor>{};
  final Map<String, String> _drafts = <String, String>{};

  String? get persona => _persona;

  /// 每次切换身份递增；页面可据此丢弃旧身份留下的可见缓存。
  int get identityRevision => _identityRevision;

  HistoryAnchor? anchorOf(String viewKey) => _anchors[viewKey];

  void rememberAnchor(String viewKey, HistoryAnchor anchor) {
    _anchors[viewKey] = anchor;
  }

  void clearAnchor(String viewKey) {
    _anchors.remove(viewKey);
  }

  String draftOf(String workId) => _drafts[workId] ?? '';

  void saveDraft(String workId, String draft) {
    if (workId.trim().isEmpty) return;
    if (draft.isEmpty) {
      _drafts.remove(workId);
    } else {
      _drafts[workId] = draft;
    }
  }

  void clearDraft(String workId) {
    _drafts.remove(workId);
  }

  /// 切换伙伴/账号时清空当前可见缓存与草稿；返回是否发生了身份变化。
  bool switchPersona(String? next) {
    if (next == _persona) return false;
    final String? previous = _persona;
    _persona = next;
    _identityRevision++;
    if (previous != null) {
      _anchors.clear();
      _drafts.clear();
    }
    notifyListeners();
    return previous != null;
  }

  @visibleForTesting
  void clearForTest() {
    _anchors.clear();
    _drafts.clear();
    _identityRevision++;
  }
}
