part of 'conversation_memory_extractor.dart';

class _PendingL3Session {
  _PendingL3Session({
    required this.sessionId,
    required this.rows,
    required this.shadowedSeqs,
    required this.cursor,
    required this.turns,
    required this.dirty,
  });

  final String sessionId;
  final List<PartnerHistoryRowSnapshot> rows;
  final Set<int> shadowedSeqs;
  final _SessionExtractionCursor cursor;
  final List<({PartnerHistoryRowSnapshot row, String digest})> turns;
  bool dirty;
}

/// 一个会话的逐条版本覆盖表。
///
/// 历史原文没有独立修订号；只记最大序号会漏掉迟到的小序号或同序号改字。
/// 因此保留压缩后的逐条指纹，并按会话单独存取，处理一个会话只重写它自己的键。
/// 大历史仍需读全量会话行来发现迟到与修订，这是现有无修订号存储下的边界。
class _SessionExtractionCursor {
  _SessionExtractionCursor({this.throughSeq = 0, Map<int, String>? versions})
    : versions = <int, String>{
        for (final MapEntry<int, String> entry
            in (versions ?? const <int, String>{}).entries)
          entry.key: _compactStoredDigest(entry.value),
      };

  int throughSeq;
  final Map<int, String> versions;

  bool covers(int seq, String digest) =>
      versions[seq] == _compactStoredDigest(digest);

  Map<String, Object?> toJson() => <String, Object?>{
    'version': 2,
    'throughSeq': throughSeq,
    'versions': <String, String>{
      for (final MapEntry<int, String> entry in versions.entries)
        '${entry.key}': entry.value,
    },
  };

  static _SessionExtractionCursor fromJson(
    Object? raw, {
    required int expectedVersion,
  }) {
    if (raw is! Map) {
      throw StateError('conversation_extract_checkpoint_corrupt');
    }
    if (raw['version'] != expectedVersion) {
      throw StateError('conversation_extract_checkpoint_version');
    }
    final Object? rawThrough = raw['throughSeq'];
    final Object? rawVersions = raw['versions'];
    if (rawThrough is! int || rawThrough < 0 || rawVersions is! Map) {
      throw StateError('conversation_extract_checkpoint_corrupt');
    }
    final Map<int, String> versions = <int, String>{};
    for (final MapEntry<Object?, Object?> entry in rawVersions.entries) {
      final int? seq = int.tryParse('${entry.key ?? ''}');
      final Object? digest = entry.value;
      if (seq == null || seq <= 0 || digest is! String || digest.isEmpty) {
        throw StateError('conversation_extract_checkpoint_corrupt');
      }
      versions[seq] = digest;
    }
    return _SessionExtractionCursor(throughSeq: rawThrough, versions: versions);
  }
}

/// 提取检查点持久化端口。
///
/// 新格式每个会话一个版本化键，避免每批把其他会话的状态一并重写。首次升级
/// 会先读旧版单册检查点，再读旧 `WatermarkStore` 最大序号并只迁移当时已到期
/// 的既有行；旧的已处理内容不会全量重送。读取失败、损坏或未知版本直接抛错，
/// 不返回空状态，否则会把已处理原话再次送给模型。
class _ExtractionCheckpointStore {
  _ExtractionCheckpointStore({required this.kv, required this.namespace});

  static const String _keyRoot = 'partner.conversation_extractor';
  static const int _v1Version = 1;
  static const int _sessionVersion = 2;

  final WatermarkKv kv;
  final String namespace;

  String get _encodedNamespace =>
      base64Url.encode(utf8.encode(namespace)).replaceAll('=', '');

  String get _v1BookKey => '$_keyRoot.v1.$_encodedNamespace';

  String _sessionKey(String sessionId) {
    final String encodedSession = base64Url
        .encode(utf8.encode(sessionId))
        .replaceAll('=', '');
    return '$_keyRoot.v2.$_encodedNamespace.$encodedSession';
  }

  Future<_SessionExtractionCursor?> loadSession(String sessionId) async {
    final String? raw = await kv.read(_sessionKey(sessionId));
    if (raw != null) {
      final Object? decoded = _decode(raw);
      if (decoded is! Map) {
        throw StateError('conversation_extract_checkpoint_corrupt');
      }
      return _SessionExtractionCursor.fromJson(
        decoded,
        expectedVersion: _sessionVersion,
      );
    }

    final String? v1Raw = await kv.read(_v1BookKey);
    if (v1Raw == null) return null;
    final Object? v1Decoded = _decode(v1Raw);
    if (v1Decoded is! Map ||
        v1Decoded['version'] != _v1Version ||
        v1Decoded['sessions'] is! Map) {
      throw StateError('conversation_extract_checkpoint_version');
    }
    final Object? rawCursor = (v1Decoded['sessions'] as Map)[sessionId];
    if (rawCursor == null) return null;
    if (rawCursor is! Map) {
      throw StateError('conversation_extract_checkpoint_corrupt');
    }
    final Map<String, Object?> migrated = <String, Object?>{
      ...Map<String, Object?>.from(rawCursor),
      'version': _sessionVersion,
    };
    final _SessionExtractionCursor cursor = _SessionExtractionCursor.fromJson(
      migrated,
      expectedVersion: _sessionVersion,
    );
    await saveSession(sessionId, cursor);
    return cursor;
  }

  Future<void> saveSession(String sessionId, _SessionExtractionCursor cursor) =>
      kv.write(_sessionKey(sessionId), jsonEncode(cursor.toJson()));

  Future<int?> loadLegacyCoveredRevision({
    required String watermarkKey,
    required String watermarkScope,
    required String sessionId,
  }) async {
    final String? raw = await kv.read(watermarkKey);
    if (raw == null) return null;
    final Object? decoded = _decode(raw);
    if (decoded is! Map || decoded['personaKey'] != watermarkScope) {
      throw StateError('conversation_extract_legacy_watermark_corrupt');
    }
    final PersonaWatermark? parsed = PersonaWatermark.tryParse(
      watermarkScope,
      decoded,
    );
    if (parsed == null) {
      throw StateError('conversation_extract_legacy_watermark_corrupt');
    }
    return parsed.coveredRevision(sessionId);
  }

  static Object? _decode(String raw) {
    if (raw.trim().isEmpty) {
      throw StateError('conversation_extract_checkpoint_corrupt');
    }
    try {
      return jsonDecode(raw);
    } on FormatException {
      throw StateError('conversation_extract_checkpoint_corrupt');
    }
  }
}
