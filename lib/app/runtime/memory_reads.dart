/// 记忆读取与索引重建（W5-1 第 3 笔 3b 从 lib/main.dart 下沉）。
///
/// 这里收的是「跑一轮对话之前要读的那几份记忆」与「重建 / 日汇总」的顶层函数，
/// 以及三个记忆句柄槽（三层索引渲染器、每日 Episode 汇总器、人物表）。
///
/// 句柄槽用本文件私有字段 + 公开访问器，而不是容器字段：3a 起的规矩是
/// 「下沉文件不许反向 import main.dart」，而 main.dart 里的装配点仍要写这三份槽，
/// 所以由本文件持有真身、main.dart 留同名 getter/setter 转发。
/// 3e 删 main.dart 的转发壳时，这些访问器就地收回私有。
library;

import '../../core/logging/app_logger.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/time/testable_clock.dart';
import '../../data/memory/date_range.dart';
import '../../data/memory/episode_store.dart';
import '../../data/memory/index_renderer.dart';
import '../../data/memory/memory_document.dart';
import '../../data/memory/memory_errors.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/person_table.dart';
import '../../data/partner_data_layer.dart';
import '../../partner/persona_inputs.dart';
import '../../partner/persona_renderer.dart';
import '../../router/session_registry.dart';
import '../../worker/consolidation_assembly.dart';

import './app_runtime_container.dart';

/// 活跃人格键的原始解析：数据层没就绪或键集为空时返回 null。
///
/// 调用方按语境决定兜底方式（读记忆用 activePersonaKeyOrGlobal，
/// 判会话 id 用 activeMainConversationId）。
String? resolveActivePersonaKey(PartnerDataLayer? layer) {
  if (layer == null || layer.personaKeys.isEmpty) return null;
  return CompanionProfileStore.resolveActiveKey(layer.personaKeys);
}

/// 当前活跃人格键；数据层还没选定（或活跃键不在本层键集里）时落到全局伙伴快照。
///
/// **不许再用 `layer.personaKeys.first` 兜底**（W2-1 第⑩条）：多键部署下
/// 「集合里的第一个」只是偶然顺序，不是用户选定的人——拿它去读记忆、清压缩、
/// 唤醒会话，就是把别人格的数据当成自己的。
String activePersonaKeyOrGlobal(PartnerDataLayer layer) =>
    resolveActivePersonaKey(layer) ?? CompanionProfileStore.activePersonaKey;

/// 当前活跃人格的**主会话** id；拿不到人格键时落到全局主会话 id。
String activeMainConversationId([PartnerDataLayer? layer]) {
  final String? key = resolveActivePersonaKey(
    layer ?? AppRuntimeContainer.instance.partnerDataLayer,
  );
  if (key == null) {
    final String active = CompanionProfileStore.activePersonaKey.trim();
    if (active.isNotEmpty) return PartnerSessionIds.mainConversationFor(active);
    return PartnerSessionIds.mainConversation;
  }
  return PartnerSessionIds.mainConversationFor(key);
}

/// 重建盘上的 `MEMORY.md`（L3 经历索引）。
///
/// 契约 `04` §4.4.1：Core Memory 段承载 **L3 经历索引**。
///
/// **派生量**：真源是 `episodes/` / `beliefs/` / `impressions/` 里的对象。
/// 因此每次重建都是覆盖，不保留历史版本。
///
/// **盘上与 prompt 同源（D41）**：写盘的文本由 [IndexRenderer.persist] 产出，
/// 与 readCoreMemoryIndexForGeneration 给 prompt 的是同一份渲染结果。修前
/// 盘上那份由一个独立的扁平渲染器写（按 kind 分组的清单），与三层时间轴
/// 是两套内容——用户看时间轴、模型看分类清单，同一个索引两个真源。
///
/// [renderer] 为空（rollup 存储没装配起来）时**不写盘**：没有 rollup 就渲染不出
/// 三层结构，硬写一份空索引会把上一次的索引覆盖成「- 暂无」。
Future<void> rebuildMemoryIndex({
  required MemoryStore store,
  required String personaKey,
  required IndexRenderer? renderer,
}) async {
  if (renderer == null) {
    AppLogger.instance.w(
      'MEMORY 索引跳过 reason=no-rollup-store persona=$personaKey',
      tag: LogTag.db,
    );
    return;
  }
  try {
    // 先读 rollup 再渲染：`persist` 读的是 `warm` 装进来的快照。
    await renderer.warm(personaKey);
  } on MemoryWriteException catch (error) {
    AppLogger.instance.w(
      'MEMORY 索引 rollup 读取失败 code=${error.code.name} detail=${error.detail}',
      tag: LogTag.db,
    );
    return;
  } catch (error) {
    AppLogger.instance.w(
      'MEMORY 索引 rollup 读取失败 type=${error.runtimeType}',
      tag: LogTag.db,
    );
    return;
  }
  await renderer.persist(store: store, personaKey: personaKey);
}

/// 重算并落盘 `self_state.md`（L2 自我状态快照）。
///
/// 契约 `03` §3.2.2 / §3.4.5：委托唯一重算持久化函数 [recomputeAndPersistSelfState]。
Future<void> rebuildSelfState({
  required MemoryStore store,
  required String personaKey,
}) => recomputeAndPersistSelfState(
  store: store,
  personaKey: personaKey,
  clock: TestableClock.now,
);

/// 安全剥离 Markdown 文件开头的 YAML front-matter（解析器失败时兜底，避免内部元数据直出给模型）。
String stripYamlFrontMatter(String raw) {
  final RegExpMatch? match = RegExp(
    r'^---\r?\n[\s\S]*?\r?\n---\r?\n?',
  ).firstMatch(raw);
  if (match == null) return raw;
  return raw.substring(match.end).trimLeft();
}

/// 读 Core Memory 段正文（`MEMORY.md` 的正文部分）。
///
/// 优先使用调用方显式传入的 [personaKey]，避免多伙伴并发或切换窗口内错读全局活跃人格。
/// 解析失败时通过 [stripYamlFrontMatter] 安全剥离 YAML front-matter，绝不回退裸原文。
Future<String> readCoreMemoryIndex({String? personaKey}) async {
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  final String? resolvedKey =
      (personaKey != null && personaKey.trim().isNotEmpty)
          ? personaKey.trim()
          : resolveActivePersonaKey(layer);
  if (layer == null || resolvedKey == null) return '';
  try {
    final String? raw = await layer.memoryStore.readRaw(
      resolvedKey,
      'MEMORY.md',
    );
    if (raw == null || raw.isEmpty) return '';
    // 剥掉 front-matter：Core Memory 段只装正文（索引行），
    // 把 `id:` / `type:` / `backing_mode:` 等内部字段塞进 prompt 是噪音。
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    return doc?.body ?? stripYamlFrontMatter(raw);
  } catch (_) {
    return '';
  }
}

IndexRenderer? _memoryIndexRenderer;

/// 三层索引渲染器（契约 `04` §4.4，M3 第一段）的只读视图。
///
/// 为 null 表示巩固装配还没跑到（或数据层未就绪）：此时
/// [readCoreMemoryIndexForGeneration] 退回读 `MEMORY.md` 的旧路径，
/// 行为与修前一致，不会崩。
IndexRenderer? get memoryIndexRenderer => _memoryIndexRenderer;

/// 装配点专用写入口（3e 删 main.dart 转发壳后收回私有）。
set memoryIndexRenderer(IndexRenderer? renderer) {
  _memoryIndexRenderer = renderer;
}

EpisodeStore? _episodeStore;

/// 每日 Episode 汇总器（契约 `04` §4.1.3，M3 第一段）的只读视图。
///
/// 只持有句柄：00:00 的触发点本仓还没有定时器，启动补跑在巩固装配块里做。
EpisodeStore? get episodeStore => _episodeStore;

/// 装配点专用写入口（3e 删 main.dart 转发壳后收回私有）。
set episodeStore(EpisodeStore? store) {
  _episodeStore = store;
}

PersonTable? _personTable;

/// 人物表（契约 `04` §4.6，M3 第一段）的只读视图。
PersonTable? get personTable => _personTable;

/// 装配点专用写入口（3e 删 main.dart 转发壳后收回私有）。
set personTable(PersonTable? table) {
  _personTable = table;
}

/// 读**某一代**的 Core Memory 索引正文（三层索引，契约 `04` §4.4.3）。
///
/// 与 [readCoreMemoryIndex] 的区别：三层索引按代际冻结——同一个 `generation`
/// 内反复读必须逐字节相同，所以读取器要知道自己是第几代，且第一次读时先
/// [IndexRenderer.warm] 把 rollup 读进内存。
Future<String> readCoreMemoryIndexForGeneration(
  String generation, {
  String? personaKey,
}) async {
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  final String? resolvedKey =
      (personaKey != null && personaKey.trim().isNotEmpty)
          ? personaKey.trim()
          : resolveActivePersonaKey(layer);
  if (layer == null || resolvedKey == null) return '';
  final IndexRenderer? renderer = memoryIndexRenderer;
  if (renderer == null) return readCoreMemoryIndex(personaKey: resolvedKey);
  try {
    if (!renderer.hasGeneration(resolvedKey, generation)) {
      await renderer.warm(resolvedKey);
    }
    return renderer.render(resolvedKey, generation);
  } catch (error) {
    AppLogger.instance.w(
      '三层索引读取失败 generation=$generation type=${error.runtimeType}',
      tag: LogTag.db,
    );
    return '';
  }
}

/// 读 L0 锚点正文（`SOUL.md` 的正文部分）。**修前生产侧从未传过这个 reader。**
///
/// ## 为什么这个函数是必需的（2026-11-09 修）
///
/// `PartnerConversationRunner._readL0Body` 在 `_l0BodyReader == null` 时
/// **直接 `return ''`**。而装配 runner 时只传了 `coreMemoryIndexReader`，
/// **`l0BodyReader` 与 `narrativeReader` 从来没传**。
///
/// 后果：`GenerationState.l0Body` 恒空 → `PersonaRenderer.render` 的 Soul 段
/// 只剩一行头（`## Soul (...) [0% — 0/5,000 chars]`）→ **人格提示词一个字
/// 都没进 system prompt**。
///
/// 设备实测证据（`emulator-5630`，加诊断日志后）：
/// `人格段 persona=61chars lang=false` —— 61 字符正是那行头的长度，
/// 而资产里「你始终说中文」那条**优先级最高**的语言条款因此从未生效，
/// 模型于是用英文回答中文提问。
///
/// **读不到返回空串而不是抛**：人格缺失不该让一轮对话失败（渲染器会输出
/// `[0%]` 头，那是「此刻没有锚点正文」的真话）。
Future<String> readL0BodyForRunner() async {
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  final String? personaKey = resolveActivePersonaKey(layer);
  if (layer == null || personaKey == null) return '';
  return readL0Body(
    store: layer.memoryStore,
    personaKey: personaKey,
  );
}

/// 读 L1 active 段（`self_narrative/*.md`）。**修前生产侧从未传过这个 reader。**
///
/// 与 [readL0BodyForRunner] 同一条根因：`_narrativeReader == null` 时
/// `_readNarrative` 直接返回空表，于是 L1 全部 active 段从不进 prompt。
Future<List<NarrativeSegment>> readNarrativeForRunner() async {
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  final String? personaKey = resolveActivePersonaKey(layer);
  if (layer == null || personaKey == null) return const <NarrativeSegment>[];
  try {
    return await readActiveNarrative(
      store: layer.memoryStore,
      personaKey: personaKey,
    );
  } catch (_) {
    return const <NarrativeSegment>[];
  }
}

/// 日 rollup 的**唯一调用点**（判据 D1-4）。
///
/// 00:00 日界定时的到点回调与冷启动补跑都必须打这里。两处各写一遍
/// `rollupDaily` 会让幂等键与索引刷新的口径分叉——一处改了另一处忘改，
/// 症状是「同一天两份 episode」或「摘要卡片没更新」，且只在跨零点那一刻复现。
///
/// **只在缺失时跑**（契约 `04` §4.1.3）：`hasDaily` 为真说明这一天已经汇总过，
/// 再滚一次只会让 `revision` 虚增而内容一字不变。
///
/// **滚哪一天由 [triggeredAt] 决定，不由宿主当下的 `DateTime.now()` 决定**：
/// 定时器迟发（跨日才触发、休眠唤醒、系统调时）时若在这里重新取 now，
/// 「刚跨过的那一天」就会被算成更早的一天。缺省值只服务冷启动补跑——
/// 那条路径没有「刚跨过的日界」，只能取当下。
///
/// 放在顶层而不是 `main()` 里的闭包：闭包捕获了 store / 渲染器 / personaKey，
/// 测试无法在不启动整个 App 的前提下走同一条真实路径（判据 D1-3 要的就是
/// 「start() → pump 24h → 同一个回调 → 真写盘」这一条路）。
Future<void> runDailyRollupOnce({
  required EpisodeStore dailyStore,
  required IndexRenderer? indexRenderer,
  required String personaKey,
  DateTime? triggeredAt,
}) async {
  try {
    final DateTime at = triggeredAt ?? DateTime.now();
    final DateRange period = DateRange.day(at.subtract(const Duration(days: 1)));
    if (!await dailyStore.hasDaily(personaKey, period.start)) {
      await dailyStore.rollupDaily(personaKey, period);
    }
    await indexRenderer?.warm(personaKey);
  } catch (error) {
    AppLogger.instance.w(
      '日汇总失败 type=${error.runtimeType}',
      tag: LogTag.db,
    );
  }
}
