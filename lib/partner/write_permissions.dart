/// 写入权限分级（契约 `03` §3.3.1 规则一；G2、G3、G19）。
///
/// **这条规则的核心是：写入权限在通道层分级，不是约定。**
/// 三个可执行的判据：
/// 1. L1（`self_narrative/`）的写入通道只对巩固管线开放；
/// 2. L3 只能经巩固水位写入，热路径无直接写 L3 的入口；
/// 3. 结构层强制：同一 `(persona_key, section_key)` 两条 `active` 必须被拒绝。
///
/// 第 3 条为什么必须落在这里而不是数据库：伙伴域心智是 MD 文件（05 §5.3.1），
/// 没有唯一索引可用。所以「结构层」在这里的含义是**校验器 + 段级状态表**，
/// 而不是 SQL 约束——本文件的 [NarrativeSectionIndex] 就是那个可执行的结构层。
library;

import '../data/memory/memory_types.dart';

/// 写入通道（§3.3.1 的权限矩阵的行）。
enum WriteChannel {
  /// 巩固管线：唯一可以写 L1 与 L2 的通道。
  consolidation,

  /// 人工编辑：只能经修订提案写 L1（§3.7.3），不能直接写。
  manualEdit,

  /// 导入：只能写 L3，不触发巩固（§10.5.2）。
  import,

  /// 系统修复：只能把崩溃遗留回退，不产生新内容。
  systemRepair,

  /// 对话热路径：伙伴本体回复时的路径。**不得写 L1 / L2**。
  hotPath,

  /// DSH 引擎会话（Worker）。**不得写伙伴域任何东西**（C1）。
  engineSession,
}

/// 某通道对某层的写权限（§3.2.1 的写入权限矩阵）。
enum LayerPermission {
  /// 允许直接写。
  allowed,

  /// 允许写，但必须经提案/基线校验（人工编辑 L1）。
  viaProposal,

  /// 禁止，且有检查手段。
  forbidden,
}

/// 权限矩阵的唯一实现。
///
/// 判据的形式是「查表」，不是「if 判断散布在各处」——散落的 if 会在新加
/// 通道时漏改，而查表漏改会直接让枚举不全（编译期就能发现）。
abstract final class WritePermissionMatrix {
  /// 四层：L0 / L1 / L2 / L3。
  static LayerPermission perm(WriteChannel channel, MemoryLayer layer) {
    return switch ((channel, layer)) {
      // L0 任何通道都不许（只有人改资产文件，那不在应用内）。
      (_, MemoryLayer.l0) => LayerPermission.forbidden,

      // L1：只有巩固直接写；人工编辑经提案。
      (WriteChannel.consolidation, MemoryLayer.l1) => LayerPermission.allowed,
      (WriteChannel.manualEdit, MemoryLayer.l1) => LayerPermission.viaProposal,
      (WriteChannel.hotPath, MemoryLayer.l1) => LayerPermission.forbidden,
      (WriteChannel.engineSession, MemoryLayer.l1) =>
        LayerPermission.forbidden,
      (WriteChannel.import, MemoryLayer.l1) => LayerPermission.forbidden,
      (WriteChannel.systemRepair, MemoryLayer.l1) => LayerPermission.forbidden,

      // L2：只由巩固重算。人工不许改（重算即得，改它无意义）。
      (WriteChannel.consolidation, MemoryLayer.l2) => LayerPermission.allowed,
      (_, MemoryLayer.l2) => LayerPermission.forbidden,

      // L3：巩固与人工/导入可写；热路径只经水位（不是直接写）。
      (WriteChannel.consolidation, MemoryLayer.l3) => LayerPermission.allowed,
      (WriteChannel.manualEdit, MemoryLayer.l3) => LayerPermission.allowed,
      (WriteChannel.import, MemoryLayer.l3) => LayerPermission.allowed,
      (WriteChannel.systemRepair, MemoryLayer.l3) => LayerPermission.allowed,
      (WriteChannel.hotPath, MemoryLayer.l3) => LayerPermission.forbidden,
      (WriteChannel.engineSession, MemoryLayer.l3) => LayerPermission.forbidden,
    };
  }

  static bool canWrite(WriteChannel channel, MemoryLayer layer) {
    final LayerPermission permission = perm(channel, layer);
    return permission == LayerPermission.allowed ||
        permission == LayerPermission.viaProposal;
  }

  /// 该通道**绝不能**写的层（供反向断言测试穷举）。
  static Set<MemoryLayer> forbiddenLayers(WriteChannel channel) {
    return <MemoryLayer>{
      for (final MemoryLayer layer in MemoryLayer.values)
        if (perm(channel, layer) == LayerPermission.forbidden) layer,
    };
  }
}

/// 四层（§3.2.1）。
enum MemoryLayer {
  /// L0 锚点：资产 YAML，不在伙伴域目录树内。
  l0('L0'),

  /// L1 自我叙事。
  l1('L1'),

  /// L2 自我状态量。
  l2('L2'),

  /// L3 经历（六类）。
  l3('L3');

  const MemoryLayer(this.wire);

  final String wire;
}

/// L1 段的状态表：**结构层强制 active 唯一**（G3 / 规则一 / 6a）。
///
/// 为什么需要一张表而不是每次扫目录：扫目录得到的"当前 active 集合"取决于
/// 文件遍历顺序与并发写入时机，而"每个 section 至多一条 active"必须是一个
/// **原子判定**。这里用进程内表 + 写入前登记的方式实现，与 person 写锁配合
/// （§4.3.4：锁粒度是 persona）。
///
/// 注意：这是**派生状态**，不是第二真源。启动时由目录扫描重建（[rebuild]），
/// 判定失败一律 fail-closed。
class NarrativeSectionIndex {
  final Map<String, Map<String, String>> _activeByPersona =
      <String, Map<String, String>>{};

  /// 从给定段集合重建索引（启动时用）。
  void rebuild(String personaKey, Iterable<NarrativeSegmentState> segments) {
    final Map<String, String> map = <String, String>{};
    for (final NarrativeSegmentState segment in segments) {
      if (segment.status != 'active') continue;
      final String? existing = map[segment.sectionKey];
      if (existing != null && existing != segment.objectId) {
        // 目录里已经出现两条 active：这是被外部改动破坏的状态。
        // 保留 objectId 字典序靠前的那个（确定性），并让上层记一条冲突观察。
        if (segment.objectId.compareTo(existing) < 0) {
          map[segment.sectionKey] = segment.objectId;
        }
        continue;
      }
      map[segment.sectionKey] = segment.objectId;
    }
    _activeByPersona[personaKey] = map;
  }

  /// 当前 active 的 objectId；没有则 null。
  String? activeObjectId(String personaKey, String sectionKey) =>
      _activeByPersona[personaKey]?[sectionKey];

  /// 判定一次 L1 写入是否被允许。
  ///
  /// 返回 null 表示允许；返回非 null 是拒绝原因（供 `memory-conflict` 的 detail）。
  String? checkWrite({
    required String personaKey,
    required String sectionKey,
    required String objectId,
    required String status,
    required bool supersedesActive,
  }) {
    if (status != 'active') return null; // 非 active 不受唯一性约束
    final String? existing = activeObjectId(personaKey, sectionKey);
    if (existing == null) return null;
    if (existing == objectId) return null; // 同一对象再写：是 revision 更新
    if (supersedesActive) return null; // 本次同时把旧 active 置 stale
    return 'section_active_conflict:$sectionKey(existing=$existing)';
  }

  /// 写入成功后登记（写锁内调用）。
  void commit({
    required String personaKey,
    required String sectionKey,
    required String objectId,
    required String status,
  }) {
    final Map<String, String> map =
        _activeByPersona.putIfAbsent(personaKey, () => <String, String>{});
    if (status == 'active') {
      map[sectionKey] = objectId;
    } else if (map[sectionKey] == objectId) {
      map.remove(sectionKey);
    }
  }

  /// 该 persona 是否已有任一 active 段（供装配器判断"是不是首轮"）。
  bool hasAnyActive(String personaKey) =>
      (_activeByPersona[personaKey] ?? const <String, String>{}).isNotEmpty;

  /// 当前 active 的 section 集合（排序后，保证可复现）。
  List<String> activeSections(String personaKey) {
    final List<String> keys =
        (_activeByPersona[personaKey] ?? const <String, String>{}).keys.toList()
          ..sort();
    return keys;
  }
}

/// 段状态的最小描述（重建索引用）。
class NarrativeSegmentState {
  const NarrativeSegmentState({
    required this.sectionKey,
    required this.objectId,
    required this.status,
  });

  final String sectionKey;
  final String objectId;
  final String status;
}

/// 情绪标签的闭集纪律（契约 `03` §3.4.1、C6；G9）。
///
/// **情绪永不写入 L1。** 这里的检查手段是「扫 L1 正文里有没有情绪标签词」，
/// 而不是「相信巩固管线不会写」——后者是约定，前者是判据。
///
/// 标签集合本身由 pack manifest 的 `emotionIds` 决定（§3.10），所以本类
/// 只做**词表检查**，词表由调用方注入（默认取一个最小保守集）。
abstract final class EmotionLeakChecker {
  /// 保守默认词表。真实词表应由 pack manifest 的 `emotionIds` 提供。
  ///
  /// 为什么给默认值而不是强制注入：漏注入时应该有一条保守防线，
  /// 而不是退化成"不检查"。宁可误报（人工复核）不可漏报。
  static const Set<String> defaultEmotionWords = <String>{
    '开心',
    '难过',
    '生气',
    '焦虑',
    '兴奋',
    '害怕',
    '委屈',
    '沮丧',
  };

  /// 检查 L1 正文是否出现情绪标签词。
  ///
  /// 返回命中的词列表（空 = 未泄漏）。
  static List<String> findLeaks(
    String body, {
    Set<String>? emotionWords,
  }) {
    final Set<String> words = emotionWords ?? defaultEmotionWords;
    final List<String> hits = <String>[];
    for (final String word in words) {
      if (body.contains(word)) hits.add(word);
    }
    hits.sort();
    return hits;
  }

  /// 存储层 `type` 闭集里不得有情绪类型（G9 的第二半判据）。
  static bool hasEmotionTypeInClosedSet() {
    for (final MemoryType type in MemoryType.values) {
      for (final String word in defaultEmotionWords) {
        if (type.wire.contains(word)) return true;
      }
      if (type.wire == 'emotion' || type.wire == 'mood') return true;
    }
    return false;
  }
}
