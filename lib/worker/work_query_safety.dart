part of 'work_query.dart';

String _normalized(String value) => value.trim().toLowerCase();

final RegExp _privatePath = RegExp(
  r'''(?:[A-Za-z]:[\\/]|\\\\|/(?:Users|home|private|root|tmp|data/user/0|storage/emulated/0|sdcard)/|file:///)(?:[^\r\n，。；：、！？,;!?"'`<>|()\[\]{}（）【】「」『』《》“”‘’…]|\([^\r\n，。；：、！？,;!?"'`<>|()\[\]{}（）【】「」『』《》“”‘’…]*\)|（[^\r\n，。；：、！？,;!?"'`<>|()\[\]{}（）【】「」『』《》“”‘’…]*）)*''',
);

final RegExp _internalReference = RegExp(
  r'[\[【（(]?[ \t]*(?:m\d{4,7}|tsk_[A-Za-z0-9_-]+|rec_[A-Za-z0-9_-]+|plan-[A-Za-z0-9_-]+)[ \t]*[\]】）)]?',
);

final RegExp _horizontalRuns = RegExp(r'[ \t]{2,}');
final RegExp _beforeCjkPunctuation = RegExp(r'[ \t]+(?=[，。；：、！？）》」』】])');
final RegExp _afterCjkPunctuation = RegExp(r'([，。；：、！？])[ \t]+');
final RegExp _betweenHan = RegExp(
  r'([\u4e00-\u9fff])[ \t]+(?=[\u4e00-\u9fff])',
);

String _safeDisplay(String raw, {String fallback = ''}) {
  var text = raw.replaceAll(_privatePath, '受保护的资料');
  var removedReference = false;
  text = text.replaceAllMapped(_internalReference, (_) {
    removedReference = true;
    return '';
  });
  if (removedReference) {
    text = text
        .replaceAll(_horizontalRuns, ' ')
        .replaceAll(_beforeCjkPunctuation, '')
        .replaceAllMapped(_afterCjkPunctuation, (m) => m.group(1)!)
        .replaceAllMapped(_betweenHan, (m) => m.group(1)!);
  }
  text = text.trim();
  return text.isEmpty ? fallback : text;
}

String _partDisplayName(String id) {
  for (final prefix in const <String>['user:table:', 'user:text:']) {
    if (id.startsWith(prefix) && id.length > prefix.length) {
      return id.substring(prefix.length).trim();
    }
  }
  return '';
}

String? _safeWorkspace(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty) return null;
  if (!value.contains(r'\') && !value.contains('/')) {
    final safe = _safeDisplay(value);
    return safe.isEmpty ? null : safe;
  }
  final parts = value
      .replaceAll(r'\', '/')
      .split('/')
      .where((part) => part.trim().isNotEmpty)
      .toList();
  if (parts.isEmpty) return null;
  final safe = _safeDisplay(parts.last);
  return safe.isEmpty ? null : safe;
}

List<String> _safeList(Iterable<String> values) {
  final safe = <String>[];
  for (final value in values) {
    final text = _safeDisplay(value);
    if (text.isNotEmpty) safe.add(text);
  }
  return safe;
}

WorkLabels _safeLabels(WorkLabels labels) {
  final goal = _safeDisplay(labels.goal ?? '');
  final partNames = <String, String>{};
  for (final entry in labels.partNames.entries) {
    final name = _safeDisplay(entry.value);
    if (name.isNotEmpty) partNames[entry.key] = name;
  }
  return WorkLabels(
    title: _safeDisplay(labels.title),
    oldTitles: _safeList(labels.oldTitles),
    goal: goal.isEmpty ? null : goal,
    workspace: _safeWorkspace(labels.workspace),
    materials: _safeList(labels.materials),
    unread: labels.unread,
    partNames: partNames,
  );
}

int? _rank(WorkLabels rawLabels, String term) {
  if (term.isEmpty) return 0;
  final labels = _safeLabels(rawLabels);
  final titles = [labels.title, ...labels.oldTitles].map(_normalized);
  if (titles.contains(term)) return 0;
  if (titles.any((title) => title.startsWith(term))) return 1;
  if (titles.any((title) => title.contains(term))) return 2;
  if (_normalized(labels.goal ?? '').contains(term)) return 3;
  if (_normalized(labels.workspace ?? '').contains(term)) return 4;
  if (labels.materials.any((name) => _normalized(name).contains(term))) {
    return 5;
  }
  return null;
}

extension WorkPageSnapshotWorkspaceAccess on WorkPageSnapshot {
  List<String> get workspaces {
    final values = _readableWorkspaces().toList()..sort();
    return List<String>.unmodifiable(values);
  }

  String get workspace {
    final selected = _workspace;
    if (selected == null || !_readableWorkspaces().contains(selected)) {
      return '';
    }
    return selected;
  }

  Set<String> _readableWorkspaces() {
    if (coverage != BoardCoverage.complete || !_query.authorized) {
      return const <String>{};
    }
    final result = <String>{};
    for (final state in _records) {
      final safe = _safeWorkspace(_access(state.key)?.workspace);
      if (safe != null) result.add(safe);
    }
    return result;
  }
}
