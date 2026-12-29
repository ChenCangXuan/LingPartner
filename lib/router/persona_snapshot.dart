part of 'session_rotation.dart';

/// 一次人格快照（§2.15.4 的冻结单位；`03` §3.5.6 的结构化形态）。
///
/// [generation] 是**字符串代际标签**（与 `AssemblyInput.generation` 同形）：
/// 装配器要的是能直接拼进 prompt 的标签，不是数值。数值形态由
/// [GenerationState.generationNumber] 提供。
class PersonaSnapshot {
  const PersonaSnapshot({
    required this.generation,
    required this.text,
    required this.renderDigest,
    required this.baselinedAt,
    required this.soulCount,
    required this.coreMemoryCount,
    required this.portraitCount,
    required this.soulLimit,
    required this.coreMemoryLimit,
    required this.portraitLimit,
    required this.truncated,
    required this.portraitTruncated,
    required this.droppedSections,
    required this.personaKey,
    this.portraitBoundary,
    this.truncatedBeforePortrait,
  });

  final String generation;

  /// 冻结的人格段正文（system prompt 的前缀）。
  final String text;
  final int? portraitBoundary;
  final bool? truncatedBeforePortrait;

  bool get hasSharedPortrait => (portraitBoundary ?? text.length) < text.length;

  String get textWithoutSharedPortrait =>
      portraitBoundary == null ? text : text.substring(0, portraitBoundary);

  PersonaSnapshot withSharedPortrait(({String text, int count, bool truncated}) section) {
    final String stable = textWithoutSharedPortrait;
    final String scoped = PersonaRenderer.joinPortraitSection(stable, section.text);
    if (scoped == text) return this;
    final bool baseTruncated = truncatedBeforePortrait ?? truncated;
    return PersonaSnapshot(
      generation: generation,
      text: scoped,
      renderDigest: sha256.convert(utf8.encode(scoped)).toString(),
      baselinedAt: baselinedAt,
      soulCount: soulCount,
      coreMemoryCount: coreMemoryCount,
      portraitCount: section.count,
      soulLimit: soulLimit,
      coreMemoryLimit: coreMemoryLimit,
      portraitLimit: portraitLimit,
      truncated: baseTruncated || section.truncated,
      portraitTruncated: section.truncated,
      droppedSections: droppedSections,
      personaKey: personaKey,
      portraitBoundary: stable.length,
      truncatedBeforePortrait: baseTruncated,
    );
  }

  PersonaSnapshot withoutSharedPortrait() => withSharedPortrait(
    (text: '', count: 0, truncated: false),
  );

  /// 正文的 sha256（可核查「两次取的是同一份」而不用比长文本）。
  final String renderDigest;

  final DateTime baselinedAt;
  final int soulCount;
  final int coreMemoryCount;

  /// Portrait 段实际计入的 code point 数（当日无画像时为 0）。
  ///
  /// 三个计数**各自对应自己的 limit**，不共享池子（`03` §3.7.6）：审计要能
  /// 分清「画像被 Soul 挤掉」与「今天本来就没有画像」——两者都表现为
  /// `portraitCount == 0`，但只有前者会让 `truncated` 为真。
  final int portraitCount;

  final int soulLimit;
  final int coreMemoryLimit;
  final int portraitLimit;
  final bool truncated;

  /// Portrait 段是否被本渲染器截断（数据层已按 2,000 裁过，这里只在把
  /// `portraitLimit` 调低于 2,000 时可达）。
  final bool portraitTruncated;
  final List<String> droppedSections;
  final String personaKey;

  /// 与 [PersonaRender] 一起构造快照：digest 在这里算，别处不许另算一份口径。
  factory PersonaSnapshot.fromRender({
    required String generation,
    required PersonaRender render,
    required DateTime baselinedAt,
    required String personaKey,
  }) => PersonaSnapshot(
    generation: generation,
    text: render.text,
    portraitBoundary: render.portraitBoundary,
    truncatedBeforePortrait: render.truncatedSoul || render.truncatedCoreMemory,
    renderDigest: sha256.convert(utf8.encode(render.text)).toString(),
    baselinedAt: baselinedAt,
    soulCount: render.soulCount,
    coreMemoryCount: render.coreMemoryCount,
    portraitCount: render.portraitCount,
    soulLimit: render.soulLimit,
    coreMemoryLimit: render.coreMemoryLimit,
    portraitLimit: render.portraitLimit,
    truncated: render.wasTruncated,
    portraitTruncated: render.truncatedPortrait,
    droppedSections: render.droppedSections,
    personaKey: personaKey,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'generation': generation,
    'digest': renderDigest,
    'baselined_at': ArchiveTime.iso8601(baselinedAt),
    'soul_count': soulCount,
    'core_memory_count': coreMemoryCount,
    'portrait_count': portraitCount,
    'soul_limit': soulLimit,
    'core_memory_limit': coreMemoryLimit,
    'portrait_limit': portraitLimit,
    'truncated': truncated,
    'portrait_truncated': portraitTruncated,
    'dropped_sections': droppedSections,
    'persona_key': personaKey,
    'chars': text.length,
  };

  /// 一行可查（面板与审计共用）。**不含正文**：正文可能含用户对白，日志纪律 L1。
  String toLine() =>
      'persona_snapshot gen=$generation | digest=${renderDigest.substring(0, 12)} | '
      'soul=$soulCount/$soulLimit | core=$coreMemoryCount/$coreMemoryLimit | '
      'portrait=$portraitCount/$portraitLimit | '
      'truncated=$truncated | dropped=${droppedSections.isEmpty ? '-' : droppedSections.join(",")}';
}
