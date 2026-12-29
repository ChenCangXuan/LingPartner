/// 笔记版本登记与按块合并（工单 29）。
///
/// 规则：
/// 1. 两端改不同段落/块时合并成一份；
/// 2. 同一处块双方都改且内容不同、无法判定时保留两稿，绝不静默丢一端文字；
/// 3. 同内容重复保存幂等，不推进版本；
/// 4. 每次保存登记来源设备、可见范围、可用目的与版本号。
library;

import 'dart:math' as math;

/// 笔记可见范围（越靠前越严格）。
enum NoteVisibilityScope {
  private('private'),
  shared('shared'),
  public('public');

  const NoteVisibilityScope(this.wire);

  final String wire;

  int get restrictiveness => switch (this) {
    NoteVisibilityScope.private => 2,
    NoteVisibilityScope.shared => 1,
    NoteVisibilityScope.public => 0,
  };

  static NoteVisibilityScope fromWire(String? wire) {
    for (final NoteVisibilityScope value in values) {
      if (value.wire == wire) return value;
    }
    return NoteVisibilityScope.private;
  }

  static NoteVisibilityScope moreRestrictive(
    NoteVisibilityScope a,
    NoteVisibilityScope b,
  ) => a.restrictiveness >= b.restrictiveness ? a : b;
}

/// 笔记可用目的闭集（字符串稳定，便于跨端登记）。
abstract final class NotePurposes {
  static const String ownerRead = 'owner_read';
  static const String modelContext = 'model_context';
  static const String groupShare = 'group_share';
  static const String lockScreen = 'lock_screen';

  static const Set<String> all = <String>{
    ownerRead,
    modelContext,
    groupShare,
    lockScreen,
  };
}

/// 一次保存的版本元数据登记。
class NoteVersionRegistration {
  const NoteVersionRegistration({
    required this.deviceId,
    this.scope = NoteVisibilityScope.private,
    this.purposes = NotePurposes.all,
    this.version = 1,
  });

  final String deviceId;
  final NoteVisibilityScope scope;
  final Set<String> purposes;
  final int version;

  NoteVersionRegistration copyWith({
    String? deviceId,
    NoteVisibilityScope? scope,
    Set<String>? purposes,
    int? version,
  }) => NoteVersionRegistration(
    deviceId: deviceId ?? this.deviceId,
    scope: scope ?? this.scope,
    purposes: purposes ?? this.purposes,
    version: version ?? this.version,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'deviceId': deviceId,
    'scope': scope.wire,
    'purposes': purposes.toList()..sort(),
    'version': version,
  };

  static NoteVersionRegistration fromJson(Map<String, Object?> json) {
    final Object? rawPurposes = json['purposes'];
    final Set<String> purposes = rawPurposes is List
        ? <String>{
            for (final Object? value in rawPurposes)
              if (value is String && value.trim().isNotEmpty) value.trim(),
          }
        : NotePurposes.all;
    final Object? rawVersion = json['version'];
    return NoteVersionRegistration(
      deviceId: (json['deviceId'] as String? ?? '').trim(),
      scope: NoteVisibilityScope.fromWire(json['scope'] as String?),
      purposes: purposes,
      version: rawVersion is num ? rawVersion.round() : 1,
    );
  }
}

/// 一端的正文稿与版本登记。
class NoteDraft {
  const NoteDraft({required this.content, required this.registration});

  final String content;
  final NoteVersionRegistration registration;
}

enum NoteMergeStatus { unchanged, merged, conflict }

/// 合并结果。
class NoteMergeResult {
  const NoteMergeResult({
    required this.status,
    required this.content,
    required this.registration,
    required this.registrations,
    required this.drafts,
    this.conflictBlocks = const <String>[],
  });

  final NoteMergeStatus status;

  /// 可落库的合并正文；冲突时包含两端完整稿件。
  final String content;

  /// 合并后的版本登记（范围取更严格者，目的取交集）。
  final NoteVersionRegistration registration;

  /// 两端原始登记（保留来源设备与各自版本）。
  final List<NoteVersionRegistration> registrations;

  /// 冲突时按 [left, right] 保留双稿；非冲突为空。
  final List<NoteDraft> drafts;

  /// 发生冲突的块文本（便于定位，不丢原文）。
  final List<String> conflictBlocks;

  bool get hasConflict => status == NoteMergeStatus.conflict;
  bool get changed => status != NoteMergeStatus.unchanged;
  NoteDraft? get leftDraft => drafts.isEmpty ? null : drafts.first;
  NoteDraft? get rightDraft => drafts.length < 2 ? null : drafts[1];
}

/// 确定性的按段落/块三方合并。
abstract final class NoteVersionMerge {
  static NoteMergeResult merge({
    required String baseContent,
    required NoteDraft left,
    required NoteDraft right,
  }) {
    final String base = _normalizeNewlines(baseContent);
    final String leftText = _normalizeNewlines(left.content);
    final String rightText = _normalizeNewlines(right.content);
    final int maxVersion = math.max(
      left.registration.version,
      right.registration.version,
    );
    final NoteVersionRegistration mergedRegistration = _mergeRegistration(
      left.registration,
      right.registration,
      maxVersion,
    );
    final List<NoteVersionRegistration> registrations = _registrationsOf(
      left.registration,
      right.registration,
    );

    NoteMergeResult build({
      required NoteMergeStatus status,
      required String content,
      required int version,
      List<NoteDraft> drafts = const <NoteDraft>[],
      List<String> conflictBlocks = const <String>[],
    }) => NoteMergeResult(
      status: status,
      content: content,
      registration: mergedRegistration.copyWith(version: version),
      registrations: registrations,
      drafts: drafts,
      conflictBlocks: conflictBlocks,
    );

    if (leftText == rightText) {
      final bool changed = leftText != base;
      return build(
        status: changed ? NoteMergeStatus.merged : NoteMergeStatus.unchanged,
        content: leftText,
        version: changed ? maxVersion + 1 : maxVersion,
      );
    }
    if (leftText == base) {
      final bool changed = rightText != base;
      return build(
        status: changed ? NoteMergeStatus.merged : NoteMergeStatus.unchanged,
        content: rightText,
        version: changed ? maxVersion + 1 : maxVersion,
      );
    }
    if (rightText == base) {
      final bool changed = leftText != base;
      return build(
        status: changed ? NoteMergeStatus.merged : NoteMergeStatus.unchanged,
        content: leftText,
        version: changed ? maxVersion + 1 : maxVersion,
      );
    }

    final List<String> baseBlocks = _splitBlocks(base);
    final List<String> leftBlocks = _splitBlocks(leftText);
    final List<String> rightBlocks = _splitBlocks(rightText);
    final List<_Hunk> leftHunks = _diffHunks(baseBlocks, leftBlocks);
    final List<_Hunk> rightHunks = _diffHunks(baseBlocks, rightBlocks);

    final List<String> conflicts = <String>[];
    for (final _Hunk l in leftHunks) {
      for (final _Hunk r in rightHunks) {
        if (!_overlap(l, r)) continue;
        if (_sameHunk(l, r)) continue;
        conflicts.add(_previewConflict(l, r));
      }
    }
    if (conflicts.isNotEmpty) {
      final String combined = _combineDrafts(left, right);
      return build(
        status: NoteMergeStatus.conflict,
        content: combined,
        version: maxVersion + 1,
        drafts: <NoteDraft>[left, right],
        conflictBlocks: conflicts,
      );
    }

    final List<_Hunk> all = <_Hunk>[];
    final Set<String> seen = <String>{};
    for (final _Hunk h in <_Hunk>[...leftHunks, ...rightHunks]) {
      final String key =
          '${h.baseStart}|${h.baseEnd}|${h.blocks.join('\u0000')}';
      if (seen.add(key)) all.add(h);
    }
    all.sort((_Hunk a, _Hunk b) {
      final int byStart = a.baseStart.compareTo(b.baseStart);
      if (byStart != 0) return byStart;
      return a.baseEnd.compareTo(b.baseEnd);
    });

    final List<String> out = <String>[];
    int cursor = 0;
    for (final _Hunk h in all) {
      final int start = h.baseStart < cursor ? cursor : h.baseStart;
      if (start > cursor) {
        out.addAll(baseBlocks.sublist(cursor, start));
      }
      out.addAll(h.blocks);
      cursor = math.max(cursor, h.baseEnd);
    }
    if (cursor < baseBlocks.length) {
      out.addAll(baseBlocks.sublist(cursor));
    }
    final String merged = out.join('\n\n');
    return build(
      status: NoteMergeStatus.merged,
      content: merged,
      version: maxVersion + 1,
    );
  }

  static String _normalizeNewlines(String input) =>
      input.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

  static List<String> _splitBlocks(String text) {
    final String trimmed = text.trim();
    if (trimmed.isEmpty) return const <String>[];
    return trimmed
        .split(RegExp(r'\n[ \t]*\n+'))
        .map((String block) => block.trim())
        .where((String block) => block.isNotEmpty)
        .toList(growable: false);
  }

  static List<_Hunk> _diffHunks(List<String> base, List<String> side) {
    final List<(int, int)> matches = _lcsMatches(base, side);
    final List<_Hunk> hunks = <_Hunk>[];
    int b = 0;
    int s = 0;
    for (final (int mb, int ms) in matches) {
      if (b < mb || s < ms) {
        hunks.add(_Hunk(b, mb, side.sublist(s, ms)));
      }
      b = mb + 1;
      s = ms + 1;
    }
    if (b < base.length || s < side.length) {
      hunks.add(_Hunk(b, base.length, side.sublist(s)));
    }
    return hunks;
  }

  static List<(int, int)> _lcsMatches(List<String> a, List<String> b) {
    final int n = a.length;
    final int m = b.length;
    if (n == 0 || m == 0) return const <(int, int)>[];
    final List<List<int>> dp = List<List<int>>.generate(
      n + 1,
      (_) => List<int>.filled(m + 1, 0),
    );
    for (int i = n - 1; i >= 0; i--) {
      for (int j = m - 1; j >= 0; j--) {
        dp[i][j] = a[i] == b[j]
            ? dp[i + 1][j + 1] + 1
            : math.max(dp[i + 1][j], dp[i][j + 1]);
      }
    }
    final List<(int, int)> matches = <(int, int)>[];
    int i = 0;
    int j = 0;
    while (i < n && j < m) {
      if (a[i] == b[j]) {
        matches.add((i, j));
        i++;
        j++;
      } else if (dp[i + 1][j] >= dp[i][j + 1]) {
        i++;
      } else {
        j++;
      }
    }
    return matches;
  }

  static bool _overlap(_Hunk a, _Hunk b) {
    final bool aInsert = a.baseStart == a.baseEnd;
    final bool bInsert = b.baseStart == b.baseEnd;
    if (aInsert && bInsert) return a.baseStart == b.baseStart;
    if (aInsert) return b.baseStart < a.baseStart && a.baseStart < b.baseEnd;
    if (bInsert) return a.baseStart < b.baseStart && b.baseStart < a.baseEnd;
    return a.baseStart < b.baseEnd && b.baseStart < a.baseEnd;
  }

  static bool _sameHunk(_Hunk a, _Hunk b) =>
      a.baseStart == b.baseStart &&
      a.baseEnd == b.baseEnd &&
      _sameBlocks(a.blocks, b.blocks);

  static bool _sameBlocks(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String _previewConflict(_Hunk left, _Hunk right) {
    final String l = left.blocks.isEmpty ? '（删除）' : left.blocks.join(' / ');
    final String r = right.blocks.isEmpty ? '（删除）' : right.blocks.join(' / ');
    return '左：$l\n右：$r';
  }

  static String _combineDrafts(NoteDraft left, NoteDraft right) => <String>[
    '<<<<<<< ${left.registration.deviceId} (v${left.registration.version})',
    left.content,
    '=======',
    right.content,
    '>>>>>>> ${right.registration.deviceId} (v${right.registration.version})',
  ].join('\n');

  static NoteVersionRegistration _mergeRegistration(
    NoteVersionRegistration a,
    NoteVersionRegistration b,
    int version,
  ) => NoteVersionRegistration(
    deviceId: a.deviceId,
    scope: NoteVisibilityScope.moreRestrictive(a.scope, b.scope),
    purposes: a.purposes.intersection(b.purposes),
    version: version,
  );

  static List<NoteVersionRegistration> _registrationsOf(
    NoteVersionRegistration a,
    NoteVersionRegistration b,
  ) {
    if (a.deviceId == b.deviceId &&
        a.version == b.version &&
        a.scope == b.scope &&
        _sameStringSet(a.purposes, b.purposes)) {
      return <NoteVersionRegistration>[a];
    }
    return <NoteVersionRegistration>[a, b];
  }

  static bool _sameStringSet(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);
}

class _Hunk {
  const _Hunk(this.baseStart, this.baseEnd, this.blocks);

  final int baseStart;
  final int baseEnd;
  final List<String> blocks;
}
