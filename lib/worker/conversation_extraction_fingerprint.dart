part of 'conversation_memory_extractor.dart';

/// 每条原话保留 128 位稳定指纹，用于识别同序号内容的修订。
///
/// 会话历史没有独立的修订号，且 `updated_at` 存的是原发时刻；要同时做到
/// “未变化不重提”和“改字后重提”，只能保留逐条指纹。这里缩短到 128 位，
/// 碰撞概率可忽略；若将来允许升库加修订号，可直接替换这一层。
const int _payloadDigestHexLength = 32;

String _payloadDigest(Map<String, Object?> payload) {
  final String canonical = jsonEncode(_canonicalize(payload));
  final String digest = sha256.convert(utf8.encode(canonical)).toString();
  return digest.substring(0, _payloadDigestHexLength);
}

String _compactStoredDigest(String digest) =>
    digest.length > _payloadDigestHexLength
    ? digest.substring(0, _payloadDigestHexLength)
    : digest;

Object? _canonicalize(Object? value) {
  if (value is Map) {
    final List<String> keys =
        value.keys.map((Object? key) => '$key').toList(growable: false)..sort();
    final Map<String, Object?> sorted = <String, Object?>{};
    for (final String key in keys) {
      sorted[key] = _canonicalize(value[key]);
    }
    return sorted;
  }
  if (value is List) {
    return <Object?>[for (final Object? item in value) _canonicalize(item)];
  }
  return value;
}

String _sourceVersionKey(Iterable<({int seq, String? digest})> versions) {
  final List<({int seq, String? digest})> ordered = versions.toList(
    growable: false,
  )..sort((a, b) => a.seq.compareTo(b.seq));
  final String source = ordered
      .map(
        (({int seq, String? digest}) entry) =>
            '${entry.seq}:${entry.digest ?? ''}',
      )
      .join('|');
  return sha256.convert(utf8.encode(source)).toString();
}

int _stableSalt(String identity) {
  final List<int> bytes = sha256.convert(utf8.encode(identity)).bytes;
  int salt = 0;
  for (int i = 0; i < 7; i++) {
    salt = (salt << 8) | bytes[i];
  }
  return salt & 0x0FFFFFFFFFFFFFFF;
}

int _stableSequence(String identity) {
  final List<int> bytes = sha256.convert(utf8.encode(identity)).bytes;
  return ((bytes[7] << 12) | (bytes[8] << 4) | (bytes[9] & 0x0F)) & 0xFFFFF;
}

Set<int> _shadowedSeqs(List<PartnerHistoryRowSnapshot> rows) {
  final Set<int> shadowed = <int>{};
  for (final PartnerHistoryRowSnapshot row in rows) {
    final Map<String, Object?> payload = row.payload;
    if ('${payload['kind'] ?? ''}' != 'digest') continue;
    final Object? rawSeq = payload['seq'];
    final Object? rawLineage = payload['lineage'];
    if (rawSeq is! int || rawLineage is! List) continue;
    final List<int> lineage = <int>[
      for (final Object? item in rawLineage)
        if (item is int) item,
    ];
    if (!lineage.contains(rawSeq)) continue;
    for (final int seq in lineage) {
      if (seq > 0) shadowed.add(seq);
    }
  }
  return shadowed;
}

/// 这一行是不是「用户自己说出了一个称呼」的轮次。
///
/// 只有 user 原话算证据：助手回复里复述人名（「你和张伟对齐过」）是把已有的
/// 名字说第二遍，不是新的提及。把复述也计入，mention_count 会随对话轮数膨胀，
/// 常驻注入按提及次数排序时就失真了。
///
/// 不复用 [_isExtractableTurn]：那个谓词是六域抽取的门（助手轮也要抽任务与
/// 记录），在这里改它会把助手侧的抽取一并废掉。
///
/// role 缺席时按非 user 处理——宁可漏一次提及，也不要凭空多计一次。
bool _isUserMentionTurn(Map<String, Object?> payload) {
  if ('${payload['role'] ?? ''}' != 'user') return false;
  final String kind = '${payload['kind'] ?? ''}';
  if (kind.isNotEmpty && kind != 'user') return false;
  return '${payload['text'] ?? ''}'.trim().isNotEmpty;
}

bool _isExtractableTurn(Map<String, Object?> payload) {
  final String kind = '${payload['kind'] ?? ''}';
  if (kind.isNotEmpty &&
      kind != 'user' &&
      kind != 'assistant' &&
      kind != 'intermediate') {
    return false;
  }
  final String role = '${payload['role'] ?? ''}';
  if (role != 'user' && role != 'assistant') return false;
  final String text = '${payload['text'] ?? ''}'.trim();
  return text.isNotEmpty;
}
