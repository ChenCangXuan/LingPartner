/// 中英混合检索：中文分词、英文词干、BM25、substring（纯 Dart 零 IO）。
///
/// 模糊纠错明确不做；语义检索由上层 RecallService 端口承载。
library;

import 'acp_types.dart';

/// 检索算法闭集。
enum AcpSearchAlgorithm { bm25, substring }

/// 检索排序方式闭集。
enum AcpSearchOrder { relevance, newest, oldest }

/// 解析排序参数（缺省或未知均安全回落 `relevance`）。
AcpSearchOrder parseAcpSearchOrder(String? raw) {
  switch (raw?.trim().toLowerCase()) {
    case 'newest':
      return AcpSearchOrder.newest;
    case 'oldest':
      return AcpSearchOrder.oldest;
    default:
      return AcpSearchOrder.relevance;
  }
}

/// 检索文档。
class AcpSearchDoc {
  const AcpSearchDoc({
    required this.ref,
    required this.text,
    required this.title,
    this.blockId,
    this.role = 'context',
    this.seq,
  });
  final String ref;
  final String text;
  final String title;
  final String? blockId;
  final String role;
  final int? seq;
}

/// 检索命中。
class AcpSearchHit {
  const AcpSearchHit({
    required this.ref,
    required this.score,
    required this.title,
    required this.preview,
    this.blockId,
    this.seq,
    this.isExactTier = false,
  });
  final String ref;
  final double score;
  final String title;
  final String preview;
  final String? blockId;
  final int? seq;
  final bool isExactTier;
}

/// 带切片前总命中数的详细检索结果。
class AcpSearchResult {
  const AcpSearchResult({
    required this.hits,
    required this.totalMatches,
  });
  final List<AcpSearchHit> hits;
  final int totalMatches;
}

final RegExp _cjkRun = RegExp(r'[\u3400-\u9fff\uf900-\ufaff\u3040-\u30ff\uac00-\ud7af]+');
final RegExp _latinWord = RegExp(r'[a-z][a-z0-9_]*[a-z0-9]|[a-z0-9]');

const Set<String> _kChineseSingleCharStopwords = <String>{
  '的', '了', '在', '是', '我', '有', '和', '就', '都', '而', '及', '与',
  '着', '或', '把', '被', '让', '给', '从', '向', '到', '于', '吗', '呢',
  '吧', '啊', '呀', '哦', '嗯', '这', '那', '个',
};

const Map<String, String> _stemExceptions = <String, String>{
  'compressed': 'compress',
  'compression': 'compress',
  'compressing': 'compress',
  'running': 'run',
  'ran': 'run',
  'searches': 'search',
  'searching': 'search',
  'messages': 'message',
  'blocks': 'block',
};

/// 轻量英文词干：先查不规则表，再按常见后缀归一。
String stemEnglish(String word) {
  final exact = _stemExceptions[word];
  if (exact != null) return exact;
  for (final suffix in const <String>['ations', 'ation', 'ingly', 'edly', 'ies', 'ing', 'ed', 'es', 's']) {
    if (word.length > suffix.length + 2 && word.endsWith(suffix)) {
      final stem = word.substring(0, word.length - suffix.length);
      if (suffix == 'ies') return '${stem}y';
      return stem;
    }
  }
  return word;
}

/// 中文按最长词典命中切词，未命中退化为双字与单字重叠碎片。
const List<String> _cjkLexicon = <String>[
  '身份验证', '身份', '验证', '流程', '压缩', '摘要', '检索',
  '缓存', '会话', '记忆', '人格', '工具', '结果', '推理',
  '导出', '导入', '登录', '退出', '用户', '助手', '附件',
];

List<String> tokenizeChinese(String run) {
  final tokens = <String>[];
  var cursor = 0;
  while (cursor < run.length) {
    var matched = '';
    for (final word in _cjkLexicon) {
      if (run.startsWith(word, cursor) && word.length > matched.length) matched = word;
    }
    if (matched.isNotEmpty) {
      tokens.add(matched);
      cursor += matched.length;
    } else {
      if (cursor + 1 < run.length) tokens.add(run.substring(cursor, cursor + 2));
      tokens.add(run[cursor]);
      cursor++;
    }
  }
  return tokens;
}

/// 中英混合分词。英文一律词干化，中文走词典加双字兜底，并过滤高频单字虚词（全被滤空时安全回退）。
List<String> tokenizeSearch(String text) {
  final lower = text.toLowerCase();
  final rawTokens = <String>[];
  for (final match in _latinWord.allMatches(lower)) {
    final word = match.group(0)!;
    if (word.length < 2) continue;
    rawTokens.add(stemEnglish(word));
  }
  for (final match in _cjkRun.allMatches(lower)) {
    rawTokens.addAll(tokenizeChinese(match.group(0)!));
  }
  if (rawTokens.isEmpty) return rawTokens;
  final filtered = <String>[
    for (final token in rawTokens)
      if (token.length != 1 || !_kChineseSingleCharStopwords.contains(token))
        token,
  ];
  return filtered.isEmpty ? rawTokens : filtered;
}

double _naturalLog(double value) {
  if (value <= 0) return 0;
  final scaled = value * 1000000;
  var low = 0.0;
  var high = scaled > 1 ? scaled : 1;
  for (var i = 0; i < 80; i++) {
    final mid = (low + high) / 2;
    if (mid * mid < scaled) {
      low = mid;
    } else {
      high = mid;
    }
  }
  return ((low + high) / 2) / 1000;
}

Map<String, int> _termFrequency(String text) {
  final tf = <String, int>{};
  for (final token in tokenizeSearch(text)) {
    tf[token] = (tf[token] ?? 0) + 1;
  }
  return tf;
}

bool _matchesExactPhrase(AcpSearchDoc doc, String normalizedPhrase) {
  if (normalizedPhrase.length < 2) return false;
  return doc.text.toLowerCase().contains(normalizedPhrase) ||
      doc.title.toLowerCase().contains(normalizedPhrase);
}

void _sortHits(List<AcpSearchHit> hits, AcpSearchOrder order) {
  hits.sort((AcpSearchHit a, AcpSearchHit b) {
    switch (order) {
      case AcpSearchOrder.relevance:
        final int byScore = b.score.compareTo(a.score);
        if (byScore != 0) return byScore;
        final int bySeq = (b.seq ?? -1).compareTo(a.seq ?? -1);
        if (bySeq != 0) return bySeq;
        return a.ref.compareTo(b.ref);
      case AcpSearchOrder.newest:
        if (a.isExactTier != b.isExactTier) return a.isExactTier ? -1 : 1;
        final int bySeq = (b.seq ?? -1).compareTo(a.seq ?? -1);
        if (bySeq != 0) return bySeq;
        final int byScore = b.score.compareTo(a.score);
        if (byScore != 0) return byScore;
        return a.ref.compareTo(b.ref);
      case AcpSearchOrder.oldest:
        if (a.isExactTier != b.isExactTier) return a.isExactTier ? -1 : 1;
        final int bySeq = (a.seq ?? 0x7fffffff).compareTo(b.seq ?? 0x7fffffff);
        if (bySeq != 0) return bySeq;
        final int byScore = b.score.compareTo(a.score);
        if (byScore != 0) return byScore;
        return a.ref.compareTo(b.ref);
    }
  });
}

AcpSearchResult _searchBm25Detailed(
  List<AcpSearchDoc> docs,
  String query, {
  AcpSearchOrder order = AcpSearchOrder.relevance,
  int limit = 10,
}) {
  final queries = tokenizeSearch(query);
  final normalizedPhrase = query.trim().toLowerCase();
  if ((queries.isEmpty && normalizedPhrase.length < 2) || docs.isEmpty) {
    return const AcpSearchResult(hits: <AcpSearchHit>[], totalMatches: 0);
  }
  const k1 = 1.2;
  const b = 0.75;
  final uniqueQueries = queries.toSet();
  final tfs = <Map<String, int>>[];
  final lengths = <int>[];
  final df = <String, int>{};
  var totalLength = 0;

  for (final doc in docs) {
    final tf = _termFrequency(doc.text);
    tfs.add(tf);
    var docLen = 0;
    for (final entry in tf.entries) {
      docLen += entry.value;
      df[entry.key] = (df[entry.key] ?? 0) + 1;
    }
    lengths.add(docLen);
    totalLength += docLen;
  }

  final average = docs.isEmpty ? 0.0 : totalLength / docs.length;
  final hits = <AcpSearchHit>[];
  for (var i = 0; i < docs.length; i++) {
    final doc = docs[i];
    final tf = tfs[i];
    var score = 0.0;
    for (final term in uniqueQueries) {
      final frequency = tf[term] ?? 0;
      if (frequency == 0) continue;
      final documentFrequency = df[term] ?? 0;
      final denominator =
          frequency + k1 * (1 - b + b * lengths[i] / (average == 0 ? 1 : average));
      final idfValue =
          1 + ((docs.length - documentFrequency + 0.5) / (documentFrequency + 0.5));
      final ln = _naturalLog(idfValue);
      score += (frequency * (k1 + 1) / denominator) * (1 + ln);
    }
    final exact = _matchesExactPhrase(doc, normalizedPhrase);
    if (exact) {
      score = score > 0 ? score + 1.5 : 0.01;
    }
    if (score > 0) {
      hits.add(_hit(doc, query, score, isExactTier: exact));
    }
  }
  _sortHits(hits, order);
  final totalMatches = hits.length;
  final sliced = hits.length > limit ? hits.sublist(0, limit) : hits;
  return AcpSearchResult(hits: sliced, totalMatches: totalMatches);
}

/// BM25：k1=1.2、b=0.75，单遍预计算文档频次（O(N)），支持精确短语层与排序。
List<AcpSearchHit> searchBm25(
  List<AcpSearchDoc> docs,
  String query, {
  AcpSearchOrder order = AcpSearchOrder.relevance,
  int limit = 10,
}) => _searchBm25Detailed(docs, query, order: order, limit: limit).hits;

AcpSearchResult _searchSubstringDetailed(
  List<AcpSearchDoc> docs,
  String query, {
  AcpSearchOrder order = AcpSearchOrder.relevance,
  int limit = 10,
}) {
  final normalizedPhrase = query.trim().toLowerCase();
  final terms = normalizedPhrase
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toList();
  if (terms.isEmpty || docs.isEmpty) {
    return const AcpSearchResult(hits: <AcpSearchHit>[], totalMatches: 0);
  }
  final hits = <AcpSearchHit>[];
  for (final doc in docs) {
    final lower = doc.text.toLowerCase();
    var score = 0.0;
    for (final term in terms) {
      var offset = 0;
      while (true) {
        final at = lower.indexOf(term, offset);
        if (at < 0) break;
        score++;
        offset = at + term.length;
      }
    }
    if (score > 0) {
      final exact = _matchesExactPhrase(doc, normalizedPhrase);
      hits.add(_hit(doc, query, score, isExactTier: exact));
    }
  }
  _sortHits(hits, order);
  final totalMatches = hits.length;
  final sliced = hits.length > limit ? hits.sublist(0, limit) : hits;
  return AcpSearchResult(hits: sliced, totalMatches: totalMatches);
}

/// substring：精确小写子串计数，不做形态归一与模糊纠错。
List<AcpSearchHit> searchSubstring(
  List<AcpSearchDoc> docs,
  String query, {
  AcpSearchOrder order = AcpSearchOrder.relevance,
  int limit = 10,
}) => _searchSubstringDetailed(docs, query, order: order, limit: limit).hits;

AcpSearchHit _hit(
  AcpSearchDoc doc,
  String query,
  double score, {
  bool isExactTier = false,
}) {
  final lowerText = doc.text.toLowerCase();
  var needle = query.toLowerCase().split(RegExp(r'\s+')).firstWhere(
      (term) => term.isNotEmpty && lowerText.contains(term),
      orElse: () => '');
  if (needle.isEmpty) {
    for (final token in tokenizeSearch(query)) {
      if (token.isNotEmpty && lowerText.contains(token)) {
        needle = token;
        break;
      }
    }
  }
  var preview = doc.text;
  if (needle.isNotEmpty) {
    final at = lowerText.indexOf(needle);
    final start = at > 40 ? at - 40 : 0;
    final end = (start + 160 < doc.text.length) ? start + 160 : doc.text.length;
    preview = doc.text.substring(start, end);
  }
  if (preview.length > 160) preview = preview.substring(0, 160);
  return AcpSearchHit(
    ref: doc.ref,
    score: score,
    title: doc.title,
    preview: preview,
    blockId: doc.blockId,
    seq: doc.seq,
    isExactTier: isExactTier,
  );
}

/// 带总命中数与排序支持的详细检索入口。
AcpSearchResult searchContextDetailed(
  List<AcpSearchDoc> docs,
  String query, {
  AcpSearchAlgorithm algorithm = AcpSearchAlgorithm.bm25,
  AcpSearchOrder order = AcpSearchOrder.relevance,
  int limit = 10,
}) {
  switch (algorithm) {
    case AcpSearchAlgorithm.bm25:
      return _searchBm25Detailed(docs, query, order: order, limit: limit);
    case AcpSearchAlgorithm.substring:
      return _searchSubstringDetailed(docs, query, order: order, limit: limit);
  }
}

/// 统一入口。算法名只允许 bm25 与 substring。
List<AcpSearchHit> searchContext(
  List<AcpSearchDoc> docs,
  String query, {
  AcpSearchAlgorithm algorithm = AcpSearchAlgorithm.bm25,
  AcpSearchOrder order = AcpSearchOrder.relevance,
  int limit = 10,
}) => searchContextDetailed(
  docs,
  query,
  algorithm: algorithm,
  order: order,
  limit: limit,
).hits;

int? _maxSeqOfBlock(AcpBlock block) {
  int? maxSeq;
  for (final String id in block.effectiveMessageIds) {
    if (!id.startsWith('entry:')) continue;
    final int? seq = int.tryParse(id.substring('entry:'.length));
    if (seq != null && (maxSeq == null || seq > maxSeq)) {
      maxSeq = seq;
    }
  }
  return maxSeq;
}

/// 块摘要与历史消息统一成检索文档（自动过滤已退役的错折块 `block.retired`）。
List<AcpSearchDoc> blockDocs(AcpState state) => state.blocks
    .where((block) => !block.retired)
    .map((block) {
      final title = block.topic ?? block.blockId;
      return AcpSearchDoc(
        ref: block.blockId,
        text: '$title ${block.summary}',
        title: title,
        blockId: block.blockId,
        seq: _maxSeqOfBlock(block),
      );
    })
    .toList();

/// 媒体引用恢复：从文本中的 ref 标签识别可被解压的附件。
List<String> extractMediaRefs(String text) {
  final refs = <String>{};
  for (final match in RegExp(r'\bm\d{5,7}\b').allMatches(text)) {
    refs.add(match.group(0)!);
  }
  return refs.toList();
}

/// UTF-16 孤岛代理对清理：孤立半截替换为替换字符，完整代理对保留。
String scrubLoneSurrogates(String text) {
  final buffer = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    if (code >= 0xD800 && code <= 0xDBFF) {
      if (i + 1 < text.length) {
        final next = text.codeUnitAt(i + 1);
        if (next >= 0xDC00 && next <= 0xDFFF) {
          buffer.writeCharCode(code);
          buffer.writeCharCode(next);
          i++;
          continue;
        }
      }
      buffer.write('\u{FFFD}');
    } else if (code >= 0xDC00 && code <= 0xDFFF) {
      buffer.write('\u{FFFD}');
    } else {
      buffer.writeCharCode(code);
    }
  }
  return buffer.toString();
}

/// 按 Unicode 码点安全截断前缀，绝不切开代理对。
String clampPrefix(String text, int maxLength) {
  final cleaned = scrubLoneSurrogates(text);
  if (cleaned.length <= maxLength) return cleaned;
  var end = maxLength;
  while (end > 0 && end < cleaned.length) {
    final code = cleaned.codeUnitAt(end);
    if (code < 0xDC00 || code > 0xDFFF) break;
    end--;
  }
  final codeBefore = cleaned.codeUnitAt(end - 1);
  if (codeBefore >= 0xD800 && codeBefore <= 0xDBFF && end > 0) end--;
  return cleaned.substring(0, end);
}
