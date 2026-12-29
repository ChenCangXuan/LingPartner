/// 证据集哈希与 L1 幂等键（契约 `03` §3.3.3 规则三）。
///
/// **同一 `(persona_key, section_key, evidence_set_hash)` 已存在 active revision
/// 时直接复用，不重算、不追加。** 这是规则三的「幂等硬形式」——
/// 它把「不要重复生成同样的自我陈述」从提示词纪律变成一次哈希比较。
///
/// 哈希定义（契约原文）：对 `evidence_refs` 按 `(kind, id, revision)` 字典序
/// 排序后拼接，取 SHA-256 十六进制**前 16 位**。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// `evidence_refs` 的一个元素（§3.3.2 的 JSON 形态）。
///
/// 引用**必须带 revision**：否则 §3.3.4 的失效判定失去基准——
/// 「这条 L1 引用的那次 episode 是第 3 版还是第 4 版」是能不能判 stale 的关键。
class EvidenceRef {
  const EvidenceRef({
    required this.kind,
    required this.id,
    required this.revision,
  });

  /// `episode|impression|belief|memory|session_entry`。
  final String kind;
  final String id;
  final int revision;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'id': id,
    'revision': revision,
  };

  static EvidenceRef? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? kind = json['kind'];
    final Object? id = json['id'];
    final Object? revision = json['revision'];
    if (kind is! String || kind.isEmpty) return null;
    if (id is! String || id.isEmpty) return null;
    if (revision is! int) return null;
    return EvidenceRef(kind: kind, id: id, revision: revision);
  }

  @override
  bool operator ==(Object other) =>
      other is EvidenceRef &&
      other.kind == kind &&
      other.id == id &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(kind, id, revision);

  @override
  String toString() => '$kind:$id@$revision';
}

abstract final class EvidenceSetHash {
  /// 契约钉死的长度：SHA-256 十六进制前 16 位。
  static const int length = 16;

  /// 计算证据集哈希。
  ///
  /// 空集合也返回一个确定值（空串的 sha256 前 16 位），不抛、不返回空串：
  /// 调用方需要用它做「这个空证据集是否已经写过」的比较，空串会让比较失效。
  static String of(List<EvidenceRef> refs) {
    final List<EvidenceRef> sorted = List<EvidenceRef>.of(refs)
      ..sort((EvidenceRef a, EvidenceRef b) {
        final int byKind = a.kind.compareTo(b.kind);
        if (byKind != 0) return byKind;
        final int byId = a.id.compareTo(b.id);
        if (byId != 0) return byId;
        return a.revision.compareTo(b.revision);
      });
    final String joined = sorted.map((EvidenceRef r) => r.toString()).join('|');
    return sha256
        .convert(utf8.encode(joined))
        .toString()
        .substring(0, length);
  }

  /// 判据：两个证据集是否等价。
  static bool same(List<EvidenceRef> a, List<EvidenceRef> b) =>
      of(a) == of(b);
}
