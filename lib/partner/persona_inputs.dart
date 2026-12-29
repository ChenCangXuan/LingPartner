/// 人格渲染的两份**输入正文**的读取点：L0 锚点与 L1 active 段。
///
/// ## 这个文件补的是哪两个洞（审计 A4-01 / A4-02）
///
/// `PersonaRenderer.render` 的签名一直是
/// `render({personaKey, l0Body, narrative, l3Index})`——渲染器本身没错，
/// 错的是**生产侧从来没把 `l0Body` 与 `narrative` 喂进去**：
///
/// | 输入 | 修前生产取值 | 症状 |
/// |---|---|---|
/// | `l0Body` | 恒 `''`（`GenerationState` 默认值，全 `lib/` 无赋值点） | Soul 段只剩 `[0% — 0/5,000]` 的一行头 |
/// | `narrative` | 恒空表（`PartnerTurnRequest` 默认值，生产不传） | L1 全部 active 段从不进 prompt |
///
/// 后果是同一个：模型拿到的是一个**没有自我描述、也没有叙事记忆**的 system
/// prompt，人格只剩行为规则附录。用户能感知到的表现是「它不记得我们之间发生过
/// 什么，也不像同一个人」。
///
/// ## 为什么读取点单独立在这里，而不是塞进 `RouterService`
///
/// 两个理由：
/// 1. **`lib/router/` 不得出现裸 `File(`**（`test/router/router_loop_test.dart`
///    的 RW-2 反向断言）。文件 IO 放在 `lib/partner/` 是那条断言的正确解法——
///    与 `soul_renderer.dart` / `memory_index_renderer.dart` 同层同性质。
/// 2. **Router 不得 import 巩固管线**（同文件的另一条断言）。L1 的写侧读取在
///    `Consolidator.readSections`，而那条路径在 `lib/router/consolidation.dart`
///    里，Router 拿不到它。所以读侧在这里按**同一套字段规则**重写一遍。
///
/// ## 与 `Consolidator.readSections` 的关系（如实登记）
///
/// 两份实现读的是同一批文件、同一套 front-matter 字段（`section_key` /
/// `status` / `id`）。**规则必须一致**，否则会出现「巩固认为某段 active、
/// 渲染却不带它」这种只在 prompt 里看得见的偏差。因此这里逐条对齐：
///
/// - `section_key` 缺失即跳过（不是拿文件名顶替）；
/// - 同一 `sectionKey` 只留一条：`active` 优先，其次按 `objectId` 升序取小；
/// - 只返回 `status == active` 的段（渲染器自己也会再筛一遍，双保险）。
///
/// 把两份合成一份需要 `consolidation.dart` 反向 import `lib/partner/`——
/// 那属于依赖方向变更，不在本次接线范围，已在报告里登记为待裁定项。
library;

import '../core/logging/app_logger.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/persona_keys.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import 'persona_renderer.dart';

/// 读 L0 锚点正文（`personas/<key>/SOUL.md` 的正文部分）。
///
/// ## 为什么读 `SOUL.md` 而不是资产 YAML
///
/// 资产 YAML（`assets/prompts_src/partner/persona/<key>.yaml`）是**真源**，
/// 但它只能经 `rootBundle` 读（Flutter 资产通道），而 `lib/partner/` 与
/// `lib/router/` 都不是 UI 层，把 `rootBundle` 引进来会让这两个包在纯 Dart
/// 测试里不可用（单测没有 `WidgetsBinding`）。
///
/// `SOUL.md` 恰好是**同一份正文的落盘副本**，由
/// `soul_renderer.persistSoulRendered` 在启动期从资产 YAML 解析后写入
/// （`main.dart` 的启动装配块），而 `04` §4.2 前置裁定 C 明确它是
/// 「运行期渲染产物，供导出与阅读」。也就是说：
///
/// > **L0 的读取路径本来就存在**（资产 → `PersonaPromptParser` → `SOUL.md`），
/// > 缺的只是「把读到的正文交给 `GenerationState`」这一步。
///
/// 本函数就是那一步。它不新增真源、不新增写入。
///
/// ## 读不到时返回空串，不抛
///
/// 三种情况都返回 `''` 并留稳定码：文件不存在、front-matter 解析失败、
/// jail 拒绝。**空串是诚实的**：渲染器会输出 `[0% — 0/5,000]` 的头，那是
/// 「这个伙伴此刻没有锚点正文」的真话；编一段占位人格才是更坏的失败。
Future<String> readL0Body({
  required MemoryStore store,
  required String personaKey,
}) async {
  if (personaKey.isEmpty) return '';
  try {
    final String? raw = await store.readRaw(
      personaKey,
      MemoryArea.soul.segment,
    );
    if (raw == null || raw.isEmpty) {
      AppLogger.instance.d(
        'L0 读取为空 persona=$personaKey reason=missing',
        tag: LogTag.router,
      );
      return '';
    }
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    // front-matter 解析不了时**整份跳过**：SOUL.md 是我们自己写的，
    // 解析不了说明盘上那份是坏的，把裸文本（含 `---` 与字段）塞进 prompt
    // 会让模型读到一段 YAML。
    if (doc == null) {
      AppLogger.instance.w(
        'L0 读取失败 persona=$personaKey reason=front_matter',
        tag: LogTag.router,
      );
      return '';
    }
    final String body = PersonaRenderer.trimTrailing(doc.body);
    if (body.isEmpty) {
      AppLogger.instance.d(
        'L0 读取为空 persona=$personaKey reason=empty_body',
        tag: LogTag.router,
      );
      return '';
    }
    final CompanionProfile profile = CompanionProfileStore.activeProfile;
    if (PartnerPersonaKeys.resolve(personaKey) == profile.personaKey) {
      final String defaultName = PartnerPersonaKeys.displayNameOf(
        profile.personaKey,
      );
      final bool customized =
          profile.displayName != defaultName ||
          profile.pronoun != '她' ||
          profile.userNotes.trim().isNotEmpty;
      if (customized) {
        final StringBuffer custom = StringBuffer()
          ..writeln(body)
          ..writeln()
          ..writeln('---')
          ..writeln('当前称呼（仅外观与自称设定，不改变职责与执行规范）：${profile.displayName}')
          ..writeln('人称代词：${profile.pronoun}');
        if (profile.userNotes.trim().isNotEmpty) {
          custom.writeln('用户补充设定：${profile.userNotes.trim()}');
        }
        return custom.toString().trimRight();
      }
    }
    return body;
  } catch (error) {
    AppLogger.instance.w(
      'L0 读取失败 persona=$personaKey type=${error.runtimeType}',
      tag: LogTag.router,
    );
    return '';
  }
}

/// 读 L1 全部 active 段（供 `PersonaRenderer` 的 Soul 段）。
///
/// 返回顺序按 `objectId` 排序（稳定）；**渲染顺序不靠它**——
/// `PersonaRenderer` 会按契约 §3.2.3 的分段表重排，这里只保证同一份盘上状态
/// 两次读取得到同一顺序（M10 的逐字节可复现前提）。
Future<List<NarrativeSegment>> readActiveNarrative({
  required MemoryStore store,
  required String personaKey,
}) async {
  if (personaKey.isEmpty) return const <NarrativeSegment>[];
  final List<NarrativeSegment> out = <NarrativeSegment>[];
  try {
    final List<String> paths = await store.listArea(
      personaKey,
      MemoryArea.selfNarrative,
    );
    // `sectionKey` → 该段当前选中的那一条（active 优先，其次 objectId 小者）。
    final Map<String, ({String objectId, NarrativeSegment segment})> chosen =
        <String, ({String objectId, NarrativeSegment segment})>{};
    for (final String path in paths) {
      final String? raw = await store.readRaw(personaKey, path);
      if (raw == null) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) continue;
      final String? sectionKey = doc.sectionKey;
      // 缺 `section_key` 就跳过：拿文件名顶替会把 `sn_identity` 这种对象 ID
      // 当成段键，渲染器按契约顺序排不上它，段序每次都可能不同。
      if (sectionKey == null || sectionKey.isEmpty) continue;
      final String objectId = doc.id ?? path;
      final String status = doc.status?.wire ?? MemoryStatusFallback.candidate;
      // **剥尾部空白**：文件末尾的换行不是段正文的一部分。渲染器也会
      // `trimTrailing`，两处都做是刻意的——读取侧给出干净的段，任何消费方
      // （面板、审计、将来的检索）都不必各自再剥一次。
      final String body = PersonaRenderer.trimTrailing(doc.body);
      final NarrativeSegment segment = NarrativeSegment(
        sectionKey: sectionKey,
        body: body,
        status: status,
      );
      final ({String objectId, NarrativeSegment segment})? existing =
          chosen[sectionKey];
      if (existing == null) {
        chosen[sectionKey] = (objectId: objectId, segment: segment);
        continue;
      }
      final bool better = segment.isActive && !existing.segment.isActive
          ? true
          : segment.isActive == existing.segment.isActive &&
                objectId.compareTo(existing.objectId) < 0;
      if (better) {
        chosen[sectionKey] = (objectId: objectId, segment: segment);
      }
    }
    for (final ({String objectId, NarrativeSegment segment}) entry
        in chosen.values) {
      if (!entry.segment.isActive) continue;
      if (entry.segment.body.trim().isEmpty) continue;
      out.add(entry.segment);
    }
    out.sort(
      (NarrativeSegment a, NarrativeSegment b) =>
          a.sectionKey.compareTo(b.sectionKey),
    );
    if (out.isEmpty) {
      AppLogger.instance.d(
        'L1 无 active 段 persona=$personaKey files=${paths.length}',
        tag: LogTag.router,
      );
    }
    return out;
  } catch (error) {
    // 读失败不让对话失败（`03` §3.11.5 的「巩固失败不等于伙伴不可用」同理）：
    // 退回空表，Soul 段只含 L0。留稳定码供排查。
    AppLogger.instance.w(
      'L1 读取失败 persona=$personaKey type=${error.runtimeType}',
      tag: LogTag.router,
    );
    return const <NarrativeSegment>[];
  }
}

/// `status` 缺省值。
///
/// **不 import `memory_types.dart`**：那份枚举在 `lib/data/` 里，而这里要的是
/// 一个 wire 字符串。用 `candidate`（与 `MemoryStatus.candidate.wire` 同值）
/// 而不是 `active`：缺 `status` 的文件不该被当成当前有效的自我描述——
/// 那会让一条写坏的段直接进 prompt。
abstract final class MemoryStatusFallback {
  static const String candidate = 'candidate';
}
