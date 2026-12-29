/// 远控工作台多版本回复注册表（原地 `< 1 / N >` 版本切换，基于 `forkAt(bumpTitle: false)`）。
library;

import 'package:flutter/foundation.dart' show immutable;

/// 同一条提问下的单个回复版本入口。
@immutable
class RemoteReplyVersionEntry {
  const RemoteReplyVersionEntry({
    required this.sessionId,
    required this.promptSeq,
  });

  final String sessionId;
  final int promptSeq;

  @override
  bool operator ==(Object other) =>
      other is RemoteReplyVersionEntry &&
      other.sessionId == sessionId &&
      other.promptSeq == promptSeq;

  @override
  int get hashCode => Object.hash(sessionId, promptSeq);
}

/// 当前消息可见的多版本切换状态。
@immutable
class RemoteReplyVersionSelection {
  const RemoteReplyVersionSelection({
    required this.versions,
    required this.index,
  });

  final List<RemoteReplyVersionEntry> versions;
  final int index;

  int get total => versions.length;
  bool get hasPrevious => index > 0;
  bool get hasNext => index + 1 < versions.length;
  RemoteReplyVersionEntry? get previous =>
      hasPrevious ? versions[index - 1] : null;
  RemoteReplyVersionEntry? get next => hasNext ? versions[index + 1] : null;
}

/// 进程内多版本回复族索引：把在同一点位 `forkAt(bumpTitle: false)` 生成的兄弟会话串联起来。
class RemoteReplyVersionRegistry {
  final List<_VersionFamily> _families = <_VersionFamily>[];

  /// 登记一次基于 [parentSessionId] 的 [parentPromptSeq] 原地重答分叉。
  void recordVersion({
    required String parentSessionId,
    required int parentPromptSeq,
    required String childSessionId,
    int? childPromptSeq,
  }) {
    final int resolvedChildSeq = childPromptSeq ?? parentPromptSeq;
    final RemoteReplyVersionEntry parent = RemoteReplyVersionEntry(
      sessionId: parentSessionId,
      promptSeq: parentPromptSeq,
    );
    final RemoteReplyVersionEntry child = RemoteReplyVersionEntry(
      sessionId: childSessionId,
      promptSeq: resolvedChildSeq,
    );
    for (final _VersionFamily family in _families) {
      if (family.entries.contains(parent)) {
        if (!family.entries.contains(child)) {
          family.entries.add(child);
        }
        return;
      }
    }
    _families.add(
      _VersionFamily(<RemoteReplyVersionEntry>[parent, child]),
    );
  }

  /// 查询 [sessionId] 中位于 [promptSeq] 的回复版本列表与当前下标；无多版本时返回 null。
  RemoteReplyVersionSelection? selectionFor(String sessionId, int promptSeq) {
    for (final _VersionFamily family in _families) {
      final int idx = family.entries.indexWhere(
        (RemoteReplyVersionEntry e) =>
            e.sessionId == sessionId && e.promptSeq == promptSeq,
      );
      if (idx >= 0 && family.entries.length > 1) {
        return RemoteReplyVersionSelection(
          versions: List<RemoteReplyVersionEntry>.unmodifiable(family.entries),
          index: idx,
        );
      }
    }
    return null;
  }

  /// 该会话是否参与了任一多版本族。
  bool hasVersionsForSession(String sessionId) {
    for (final _VersionFamily family in _families) {
      if (family.entries.length > 1 &&
          family.entries.any((RemoteReplyVersionEntry e) => e.sessionId == sessionId)) {
        return true;
      }
    }
    return false;
  }

  void clear() {
    _families.clear();
  }
}

class _VersionFamily {
  _VersionFamily(this.entries);
  final List<RemoteReplyVersionEntry> entries;
}
