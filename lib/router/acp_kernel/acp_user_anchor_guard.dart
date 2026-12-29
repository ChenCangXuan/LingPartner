/// 一级压缩摘要的用户原话锚点护栏（纯 Dart 零 IO，零额外模型调用）。
///
/// 在 Tier-1 摘要产出后，倒序扫描源区间内的用户原话：若模型或兜底摘要遗漏了
/// 明确否定禁令或精确金额/日期/时间数字约束，按硬字符预算（<= 180 字符）
/// 在摘要尾部原样补附 `【原话核对锚点】`，同时严格守住净体积缩减上限。
library;

import 'acp_search.dart';
import 'acp_types.dart';

/// 尾部原话核对锚点块的最大字符预算。
const int kMaxUserAnchorTailChars = 180;

/// 单次最多补附的用户原话约束条数。
const int kMaxUserAnchorItems = 3;

final RegExp _kLeadingRefPrefixRx = RegExp(
  r'^m\d{5,7}(?:\s+\d{2}:\d{2}:\d{2})?\s+',
);

final RegExp _kClauseSplitRx = RegExp(r'[。\n\r！？!?;；]+');

final RegExp _kProhibitionRx = RegExp(
  r'严禁|禁止|不要|不许|不得|别改|别动|切勿|必须保留|不能删',
);

final RegExp _kExactFactRx = RegExp(
  r'(?:\d+(?:\.\d+)?\s*(?:元|万|块|USD|usd|%|ms|秒|分钟|小时|天|MB|GB|KB)|\b20\d{2}[-/年]\d{1,2}[-/月]\d{1,2}日?|\b\d{1,2}:\d{2}\b)',
);

final RegExp _kExactCoreNumberRx = RegExp(
  r'20\d{2}[-/年]\d{1,2}[-/月]\d{1,2}|\d{1,2}:\d{2}|\d+(?:\.\d+)?',
);

final RegExp _kAsciiIdentRx = RegExp(r'[a-z0-9_./-]{4,}');

/// 检查 Tier-1 候选摘要是否遗漏用户关键短禁令或精确数字/日期约束；
/// 若有遗漏则在严格不破坏 `maxFinalTokens` 的前提下以零模型调用补附锚点尾注。
String appendMissingUserAnchors({
  required String summary,
  required List<AcpMessage> sourceMessages,
  required int Function(String) countTokens,
  required int maxFinalTokens,
}) {
  final String trimmedSummary = summary.trim();
  if (trimmedSummary.isEmpty || sourceMessages.isEmpty || maxFinalTokens <= 1) {
    return summary;
  }

  final String normalizedSummary = _normalizeForMatch(trimmedSummary);
  final List<String> missing = <String>[];
  final Set<String> seenKeys = <String>{};

  for (int i = sourceMessages.length - 1; i >= 0; i--) {
    final AcpMessage message = sourceMessages[i];
    if (message.kind != AcpMessageKind.user) continue;
    final String body = _stripLeadingRef(message.text).trim();
    if (body.isEmpty) continue;

    final List<String> clauses = _extractCandidateClauses(body);
    for (int j = clauses.length - 1; j >= 0; j--) {
      final String clause = clauses[j];
      final bool hasProhibition = _kProhibitionRx.hasMatch(clause);
      final bool hasExactFact = _kExactFactRx.hasMatch(clause);
      if (!hasProhibition && !hasExactFact) continue;

      final String dedupKey = _normalizeForMatch(clause);
      if (dedupKey.isEmpty || !seenKeys.add(dedupKey)) continue;
      if (_isClauseCovered(
        clause,
        normalizedSummary,
        hasProhibition: hasProhibition,
        hasExactFact: hasExactFact,
      )) {
        continue;
      }
      missing.add(clause);
      if (missing.length >= kMaxUserAnchorItems) break;
    }
    if (missing.length >= kMaxUserAnchorItems) break;
  }

  if (missing.isEmpty) return summary;

  // 按时间正序呈现最新遗漏的锚点条目，并严格把尾注块总长控制在预算内。
  final List<String> ordered = missing.reversed.toList(growable: false);
  final StringBuffer tail = StringBuffer('\n【原话核对锚点】');
  int added = 0;
  for (final String item in ordered) {
    final String line = '\n- $item';
    if (tail.length + line.length <= kMaxUserAnchorTailChars) {
      tail.write(line);
      added++;
      continue;
    }
    final int remaining = kMaxUserAnchorTailChars - tail.length - 4;
    if (remaining >= 10) {
      tail.write('\n- ${clampPrefix(item, remaining)}…');
      added++;
    }
    break;
  }
  if (added == 0) return summary;

  final String augmented = '$trimmedSummary${tail.toString()}';
  if (countTokens(augmented) >= maxFinalTokens) {
    return summary;
  }
  return augmented;
}

String _stripLeadingRef(String text) {
  final Match? m = _kLeadingRefPrefixRx.firstMatch(text);
  return m == null ? text : text.substring(m.end);
}

String _normalizeForMatch(String text) =>
    text.toLowerCase().replaceAll(RegExp(r'\s+'), '');

List<String> _extractCandidateClauses(String text) {
  final List<String> out = <String>[];
  for (final String raw in text.split(_kClauseSplitRx)) {
    final String cleaned = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.length < 4) continue;
    if (cleaned.length <= 90) {
      out.add(cleaned);
      continue;
    }
    // 过长段落按中英文逗号细分短句，避免整段被直接跳过。
    for (final String sub in cleaned.split(RegExp(r'[,，、]+'))) {
      final String s = sub.trim();
      if (s.length >= 4 && s.length <= 90) {
        out.add(s);
      }
    }
  }
  return out;
}

bool _isClauseCovered(
  String clause,
  String normalizedSummary, {
  required bool hasProhibition,
  required bool hasExactFact,
}) {
  final String normClause = _normalizeForMatch(clause);
  if (normalizedSummary.contains(normClause)) return true;

  if (hasExactFact) {
    for (final Match factMatch in _kExactFactRx.allMatches(clause)) {
      final String factText = factMatch.group(0)!;
      for (final Match core in _kExactCoreNumberRx.allMatches(factText)) {
        final String token = _normalizeForMatch(core.group(0)!);
        if (token.isNotEmpty && !normalizedSummary.contains(token)) {
          return false;
        }
      }
    }
  }

  if (hasProhibition) {
    final bool summaryHasNegation = _kProhibitionRx.hasMatch(normalizedSummary) ||
        normalizedSummary.contains('不修改') ||
        normalizedSummary.contains('不动') ||
        normalizedSummary.contains('不删') ||
        normalizedSummary.contains('保留');
    if (!summaryHasNegation) return false;

    final List<String> idents = _kAsciiIdentRx
        .allMatches(normClause)
        .map((Match m) => m.group(0)!)
        .toList(growable: false);
    if (idents.isNotEmpty) {
      for (final String ident in idents) {
        if (!normalizedSummary.contains(ident)) return false;
      }
      return true;
    }

    // 纯中文禁令：取禁令词后半段对象子串检查是否保留关键对象。
    final Match? prohib = _kProhibitionRx.firstMatch(normClause);
    if (prohib != null) {
      final String target = normClause.substring(prohib.end);
      if (target.length >= 2) {
        final String probe = target.length <= 4 ? target : target.substring(0, 4);
        if (!normalizedSummary.contains(probe)) return false;
      }
    }
  }

  return true;
}
