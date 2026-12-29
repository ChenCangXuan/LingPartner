/// 巩固证据源（W1-1b）：把心智库里的对象读成 `ConsolidationEvidenceItem`。
///
/// ## 它补的是哪个洞
///
/// `Function` 此前喂的是
/// `evidence: const <ConsolidationEvidenceItem>[]`——巩固每轮都「跑」，但输入恒为空，
/// 管线第一步 `evidenceIndependence` 当场判 `no_independent_evidence`，后面六步全部空转。
/// 本文件只做一件事：**把库里的对象读成证据项**。谁在什么时机调它、装配到哪个回调，
/// 不属于本文件（装配归 `consolidation_assembly.dart` / `main.dart`）。
///
/// ## 三条不能改的纪律
///
/// 1. **`revision` 取 front-matter 的真值，绝不用毫秒时间戳冒充。**
///    `Consolidator` 用**全部**独立证据项推进水位（`consolidation.dart`），
///    而 `WatermarkStore.advance` 只升不降（`watermark.dart`
///    `if (entry.revision <= before) continue;`）。一个被抬到时间戳量级的 revision
///    会让该对象**永远** ≥ 水位：推一次之后再也不会成为缺口，
///    巩固从第二轮起对它静默失明——而且不报错、不进审计，只在很久以后表现为
///    「伙伴忘了最近发生的事」。front-matter 里没有可用的 `revision` 时，**跳过**该对象
///    而不是猜一个值。
///
/// 2. **`kind` 是对象类型，不是来源类型。** 闭集只有
///    `episode` / `impression` / `belief` / `memory` / `session_entry`
///    （`ConsolidationEvidenceItem`、`EvidenceRef`）。本文件只产出前四个：
///    `memory` 是「其余心智对象」的那一格（`EvidenceRef` 的 `l3Kinds`
///    同样是这四类）。把非心智源塞成 `session_entry` 会绕过校验器对
///    `session:<id>` 的登记规则，属于伪造证据。
///
/// 3. **不做 YAML 解析。** front-matter 一律走 `MemoryDocument.tryParse`——
///    解析器只有一份，读侧宽容、写侧严格的分工才不会被第二份实现悄悄改掉。
///
/// ## 为什么只扫七个目录
///
/// 与 `Consolidator` 的 `_knownObjectIds` 同一口径：
/// 遍历 `MemoryArea.values`，跳过非目录与 `journal`。七个目录是
/// `selfNarrative` / `episodes` / `impressions` / `beliefs` / `workContext` /
/// `environmentFacts` / `actionExperience`。`journal` 是写入流水与 revision 快照，
/// 不是心智对象，把它当证据等于拿账本当事实。
///
/// **会话归档不单独接**：`Archiver` 已经把它落成 `episodes/` 里的对象，
/// 扫 `episodes` 就覆盖了；再开一条会话来源等于同一段经历进两次。
library;

import '../data/memory/memory_document.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart';
import '../router/consolidation.dart';
import '../router/watermark.dart';

/// 巩固的证据来源：心智目录 → 证据项 + 水位缺口计数。
class ConsolidationEvidenceSource {
  ConsolidationEvidenceSource({
    required this.store,
    required this.watermarks,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// 心智写入器的读侧。只用 `listArea` / `readRaw`，不碰写链。
  final MemoryStore store;

  /// 水位仓库。[countNewSince] 的唯一依据。
  final WatermarkStore watermarks;

  /// 时钟。**只用于排序兜底**：front-matter 的时间全都解析不出来时，
  /// 按「此刻」参与排序（宁可当成刚发生、让它进本轮证据），
  /// 但**不写进证据项**——给 L2 一个编造的 `occurredAt` 会污染数值重算。
  final DateTime Function() _clock;

  /// 单类上限。按 `occurredAt` 倒序取最新。
  static const int perKindLimit = 12;

  /// 整体默认上限。
  static const int defaultMaxItems = 40;

  /// 参与 Scans 的六个 L3 目录（`03` §3.9.2 严禁包含 L1 自我叙事，防自我循环引用）。
  ///
  /// 用 `MemoryArea.values` 过滤而不是手写常量表：新增目录型 area 时这里自动跟上，
  /// 不会出现「新目录里的对象永远不是证据」这种沉默漏读。
  static List<MemoryArea> get evidenceAreas => MemoryArea.values
      .where(
        (MemoryArea area) =>
            area.isDirectory &&
            area != MemoryArea.journal &&
            // L1 自我叙事是 L2/L4 与巩固的产物，扫进证据源会造成自我循环引用（03 §3.9.2）。
            area != MemoryArea.selfNarrative &&
            // L4 画像快照是**派生结论**不是证据（`05` §5.4.1：生成 L4 的唯一
            // 输入是 L3 原始证据）。把它扫成证据就是让昨日结论喂回今日生成器，
            // 也就是契约明文禁止的自激循环。
            area != MemoryArea.portrait,
      )
      .toList(growable: false);

  /// 扫一遍七个目录，产出证据项。
  ///
  /// [maxItems] 是**整体**上限：先按单类 [perKindLimit] 截断，再按时间倒序合并截断。
  /// 顺序是确定的（时间倒序，同一时刻按 `objectId` 升序），
  /// 因此同一份库两次调用得到同一份列表——巩固的「同一快照窗口」才可复现。
  Future<List<ConsolidationEvidenceItem>> collect({
    required String personaKey,
    int maxItems = defaultMaxItems,
  }) async {
    if (maxItems <= 0) return const <ConsolidationEvidenceItem>[];

    // 按 `kind` 分组，**不是按目录**：`memory` 这一格由四个目录共用
    // （selfNarrative / workContext / environmentFacts / actionExperience），
    // 若按目录各取 12，「单类上限 12」实际会变成 48。
    final Map<String, List<_ScannedObject>> byKind =
        <String, List<_ScannedObject>>{};
    for (final MemoryArea area in evidenceAreas) {
      for (final _ScannedObject object in await _scanArea(personaKey, area)) {
        byKind.putIfAbsent(object.kind, () => <_ScannedObject>[]).add(object);
      }
    }

    final List<_ScannedObject> merged = <_ScannedObject>[];
    for (final List<_ScannedObject> group in byKind.values) {
      group.sort(_byRecencyDesc);
      // 单类上限：`take` 在已排序的列表上取的就是「最新的 12 条」。
      merged.addAll(group.take(perKindLimit));
    }
    merged.sort(_byRecencyDesc);
    if (merged.length > maxItems) {
      merged.removeRange(maxItems, merged.length);
    }
    return <ConsolidationEvidenceItem>[
      for (final _ScannedObject object in merged) _toItem(object),
    ];
  }

  /// 跨全部已配置伙伴收集已转正（`status == 'active'`）L3 证据，供每日共享 L4 画像使用。
  ///
  /// 每条证据附带真实来源 `personaKey`；按时间倒序、同时间按 `objectId` 与 `personaKey`
  /// 升序稳定排列并去重，确保同一盘面多次扫描结果完全一致。
  Future<List<ConsolidationEvidenceItem>> collectAcrossPersonas({
    required Iterable<String> personaKeys,
    int maxItems = defaultMaxItems,
  }) async {
    if (maxItems <= 0) return const <ConsolidationEvidenceItem>[];
    final List<String> sortedKeys = personaKeys
        .where((String k) => k.trim().isNotEmpty)
        .toSet()
        .toList()
      ..sort();
    final Map<String, List<_ScannedObject>> byKind =
        <String, List<_ScannedObject>>{};
    final Set<String> seenKeys = <String>{};
    for (final String pk in sortedKeys) {
      for (final MemoryArea area in evidenceAreas) {
        for (final _ScannedObject object in await _scanArea(pk, area)) {
          final String dedupeKey =
              '${object.personaKey}:${object.kind}:${object.objectId}@${object.revision}';
          if (!seenKeys.add(dedupeKey)) continue;
          byKind.putIfAbsent(object.kind, () => <_ScannedObject>[]).add(object);
        }
      }
    }
    final List<_ScannedObject> merged = <_ScannedObject>[];
    for (final List<_ScannedObject> group in byKind.values) {
      group.sort(_byRecencyDesc);
      merged.addAll(group.take(perKindLimit * sortedKeys.length.clamp(1, 4)));
    }
    merged.sort(_byRecencyDesc);
    if (merged.length > maxItems) {
      merged.removeRange(maxItems, merged.length);
    }
    return <ConsolidationEvidenceItem>[
      for (final _ScannedObject object in merged) _toItem(object),
    ];
  }

  /// 用水位算缺口条数，喂 `ConsolidationScheduleState.newEvidenceCount`。
  ///
  /// 「缺口」的定义沿用 `WatermarkStore.computeGapsFrom`：**库里的 revision 高于
  /// 水位覆盖到的 revision** 的对象。导入的对象被排除（§4.8.4：导入的数据不进水位起点，
  /// 否则同一段经历会被二次派生）。
  ///
  /// 这里与 [collect] 用**同一套筛选**（同一批目录、同一批状态过滤、同一份 revision 真值）：
  /// 两者口径一旦分叉，就会出现「调度说有新证据、来源却产不出对应证据」的空转，
  /// 或者反过来的静默漏跑。
  Future<int> countNewSince(String personaKey) async {
    final List<WatermarkEntry> current = <WatermarkEntry>[];
    for (final MemoryArea area in evidenceAreas) {
      final List<_ScannedObject> scanned = await _scanArea(personaKey, area);
      for (final _ScannedObject object in scanned) {
        current.add(
          WatermarkEntry(objectId: object.objectId, revision: object.revision),
        );
      }
    }
    final List<WatermarkGap> gaps = await watermarks.computeGapsFrom(
      personaKey,
      current,
    );
    return gaps.length;
  }

  // ---------------------------------------------------------------------------
  // 扫描
  // ---------------------------------------------------------------------------

  /// 扫一个目录。
  ///
  /// 读侧宽容（§4.2.4）：解析不了 / 缺 id / 缺 revision 的文件一律跳过，
  /// 不抛异常——一份坏文件不该让整轮巩固失败。
  Future<List<_ScannedObject>> _scanArea(
    String personaKey,
    MemoryArea area,
  ) async {
    final List<String> paths = await store.listArea(personaKey, area);
    final List<_ScannedObject> out = <_ScannedObject>[];
    for (final String path in paths) {
      final String? raw = await store.readRaw(personaKey, path);
      if (raw == null) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) continue;

      final String? id = doc.id;
      if (id == null || id.isEmpty) continue;
      // 纪律 1：没有真值就跳过，绝不拿别的数字顶替。
      final int? revision = doc.revision;
      if (revision == null || revision <= 0) continue;

      final MemoryStatus? status = doc.status;
      // 巩固证据源严格只采信已转正的 active 对象：candidate（未转正猜测）、
      // stale（已过期）、retracted（已撤回）、archived（旧版本）一律拦截，
      // 杜绝未核实或失效内容污染 L1 自我叙事与 L4 用户画像。
      if (status != MemoryStatus.active) {
        continue;
      }

      final DateTime? occurredAt =
          _parseTime(doc.occurredAt) ?? _parseTime(doc.updatedAt);
      out.add(
        _ScannedObject(
          personaKey: personaKey,
          objectId: id,
          revision: revision,
          kind: _kindByArea[area] ?? 'memory',
          type: doc.type?.wire ?? _typeByArea[area]?.wire,
          status: MemoryStatus.active.wire,
          occurredAt: occurredAt,
          sortAt: occurredAt ?? _clock(),
          salience: doc.salience ?? 0,
          confidence: doc.confidence,
          // 来源原样带过来：事件因要从这里取（见 [_toItem]）。
          // 缺 `sources` 的旧对象按空表处理，绝不用 objectId 之类顶替。
          sources: doc.sources ?? const <String>[],
        ),
      );
    }
    return out;
  }

  /// 扫描结果 → 证据项。
  ///
  /// **事件因从来源取**（W2-3）：front-matter 的 `sources` 里第一个
  /// `event:` 项就是这段证据由哪一次活动触发（`04` §4.2.2 的来源形态、
  /// §4.8.2 的「同一 `causeId` 只计一次」）。`causeId` 本身没有被任何
  /// 生产者赋值过，从 `causeId` 反推来源这条路走不通——方向只能是来源 → 事件因。
  ///
  /// 没有 `event:` 来源就留 null：编一个值会让两条本来不同的证据
  /// 被当成同一事件去重掉，独立证据数凭空少一条。
  ConsolidationEvidenceItem _toItem(_ScannedObject object) =>
      ConsolidationEvidenceItem(
        objectId: object.objectId,
        revision: object.revision,
        kind: object.kind,
        causeId: _causeIdOf(object.sources),
        // 独立来源标识：一个心智对象就是一条独立来源。
        sourceId: '${object.kind}:${object.objectId}',
        occurredAt: object.occurredAt,
        salience: object.salience,
        confidence: object.confidence,
        type: object.type,
        status: object.status,
        personaKey: object.personaKey,
      );

  /// 首个 `event:` 来源剥前缀后的 ID；没有就是 null（空 body 也算没有）。
  static String? _causeIdOf(List<String> sources) {
    for (final String source in sources) {
      if (!source.startsWith('event:')) continue;
      final String causeId = source.substring('event:'.length).trim();
      return causeId.isEmpty ? null : causeId;
    }
    return null;
  }

  /// 时间倒序；同一时刻按 `objectId` 升序。**必须是全序**：
  /// Dart 的 `List.sort` 不稳定，只比时间会让结果依赖目录列举顺序。
  static int _byRecencyDesc(_ScannedObject a, _ScannedObject b) {
    final int byTime = b.sortAt.compareTo(a.sortAt);
    if (byTime != 0) return byTime;
    final int byId = a.objectId.compareTo(b.objectId);
    if (byId != 0) return byId;
    return a.personaKey.compareTo(b.personaKey);
  }

  static DateTime? _parseTime(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    return DateTime.tryParse(value.trim());
  }

  /// 目录 → 证据 `kind`（闭集内）。
  ///
  /// 只有 `episodes` / `impressions` / `beliefs` 有专属 kind；
  /// 其余心智对象（L1 叙事段、工作上下文、环境事实、行动经验）落在 `memory` 这一格。
  /// **它们的真实类型不丢**：写进证据项的 `type` 字段（front-matter 的 `type` 真值），
  /// 下游按类型分类（如 L2 只吃 `episode` / `impression_relation` / `belief`）时用的是它。
  static const Map<MemoryArea, String> _kindByArea = <MemoryArea, String>{
    MemoryArea.selfNarrative: 'memory',
    MemoryArea.episodes: 'episode',
    MemoryArea.impressions: 'impression',
    MemoryArea.beliefs: 'belief',
    MemoryArea.workContext: 'memory',
    MemoryArea.environmentFacts: 'memory',
    MemoryArea.actionExperience: 'memory',
  };

  /// 目录 → 缺省 `MemoryType`（front-matter 缺 `type` 时兜底用）。
  static const Map<MemoryArea, MemoryType> _typeByArea =
      <MemoryArea, MemoryType>{
        MemoryArea.selfNarrative: MemoryType.selfNarrative,
        MemoryArea.episodes: MemoryType.episode,
        MemoryArea.impressions: MemoryType.impressionRelation,
        MemoryArea.beliefs: MemoryType.belief,
        MemoryArea.workContext: MemoryType.workContext,
        MemoryArea.environmentFacts: MemoryType.environmentFact,
        MemoryArea.actionExperience: MemoryType.actionExperience,
      };
}

/// 扫描出的一条对象（证据项与水位的共同中间形态）。
///
/// 两者共用它，是为了让「哪些对象算证据」只有一处判定——
/// 否则调度计数与证据产出会各自漂移。
class _ScannedObject {
  const _ScannedObject({
    required this.personaKey,
    required this.objectId,
    required this.revision,
    required this.kind,
    required this.type,
    required this.status,
    required this.occurredAt,
    required this.sortAt,
    required this.salience,
    required this.confidence,
    required this.sources,
  });

  final String personaKey;
  final String objectId;

  /// front-matter 里的**真值** revision。
  final int revision;

  final String kind;
  final String? type;
  final String status;

  /// 解析出来的发生时间；解析不出来就是 null（不编造）。
  final DateTime? occurredAt;

  /// 排序用的时间（缺时间戳时取时钟）。
  final DateTime sortAt;

  final double salience;
  final double? confidence;

  /// front-matter 的 `sources` 原值（缺省空表）。
  ///
  /// 事件因只能从这里取：`causeId` 字段全仓没有生产者，
  /// 真值在来源里（`event:<segId>`）。按需取用，别在这一层改写。
  final List<String> sources;
}
