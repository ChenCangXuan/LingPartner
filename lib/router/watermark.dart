/// 巩固水位（契约 `04` §4.8.4；M17）。
///
/// 水位 = 上次巩固覆盖到的 `(对象 ID, revision)` 集合，**按 persona 存**。
/// 两个用途：
/// 1. **重放**：从当前库状态重算缺口——哪些对象 revision 高于水位、哪些新对象未处理；
/// 2. **幂等**：同一批输入重跑时，靠水位 + `(对象 ID, revision, evidence_set_hash)`
///    判重，不产生新 revision。
///
/// **导入的数据不进水位的起点**（§4.8.4）：导入的数据在导入时刻被登记为「已覆盖」，
/// 水位从导入时刻起算——这样同一段经历不会被二次派生。
///
/// 存储走**注入的 KV 端口**（[WatermarkKv]），不引入新的数据库表：
/// 水位是派生状态，不是业务事实（与 L1 段状态表同理，见 `write_permissions.dart`）。
library;

import 'dart:convert';

/// 水位的 KV 端口。
///
/// 端口只暴露「按 key 读一坨 JSON」这一件事：水位不需要查询、不需要索引、
/// 不需要事务——它是可重算的派生状态。把它做成 SQL 表会让人误以为它有权威性。
abstract class WatermarkKv {
  Future<String?> read(String key);

  Future<void> write(String key, String value);
}

/// 内存实现（测试与默认）。
class InMemoryWatermarkKv implements WatermarkKv {
  final Map<String, String> _data = <String, String>{};

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async {
    _data[key] = value;
  }

  /// 便于测试断言「没有额外 key 被写」。
  Set<String> get keys => _data.keys.toSet();
}

/// 水位里的一条记录：一个对象覆盖到的 revision。
class WatermarkEntry {
  const WatermarkEntry({required this.objectId, required this.revision});

  final String objectId;
  final int revision;

  Map<String, Object?> toJson() => <String, Object?>{
    'objectId': objectId,
    'revision': revision,
  };

  static WatermarkEntry? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['objectId'];
    final Object? rev = json['revision'];
    if (id is! String || id.isEmpty) return null;
    if (rev is! int || rev < 0) return null;
    return WatermarkEntry(objectId: id, revision: rev);
  }

  @override
  bool operator ==(Object other) =>
      other is WatermarkEntry &&
      other.objectId == objectId &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(objectId, revision);

  @override
  String toString() => '$objectId@$revision';
}

/// 一次重算出来的缺口（§4.8.4「哪些对象有 revision 高于水位、哪些新对象未处理」）。
class WatermarkGap {
  const WatermarkGap({
    required this.objectId,
    required this.currentRevision,
    required this.coveredRevision,
    required this.isNewObject,
  });

  /// 对象 ID。
  final String objectId;

  /// 当前库里的 revision。
  final int currentRevision;

  /// 水位覆盖到的 revision（新对象为 0）。
  final int coveredRevision;

  /// 是否是水位里没有的新对象。
  final bool isNewObject;

  /// 缺口性质：`new`（未处理过）/ `advanced`（revision 高于水位）。
  String get kind => isNewObject ? 'new' : 'advanced';

  @override
  String toString() =>
      '$objectId current=$currentRevision covered=$coveredRevision kind=$kind';
}

/// 一个 persona 的水位快照。
class PersonaWatermark {
  PersonaWatermark({
    required this.personaKey,
    Map<String, int>? covered,
    Set<String>? importedObjectIds,
    this.importedAt,
    this.lastCompletedAt,
    this.reviewedWatermark,
  }) : covered = <String, int>{...?covered},
       importedObjectIds = <String>{...?importedObjectIds};

  /// persona key（多 persona 隔离的依据）。
  final String personaKey;

  /// 对象 ID → 已覆盖到的 revision。
  final Map<String, int> covered;

  /// 导入的对象 ID。**它们不进水位起点**：不会被算成缺口，也不会二次派生。
  final Set<String> importedObjectIds;

  /// 导入时刻（水位从导入时刻起算）。
  DateTime? importedAt;

  /// 最后一次**跑成并结算**的巩固时刻（可空）。
  ///
  /// 语义：这是「这一轮巩固真的落完了」的记号，不是「打算什么时候跑」。
  /// 调度闸的最小间隔闸读它——闸门据此知道上次成功是什么时候。
  /// 跑失败、闸拒、证据源缺席都不写这里。
  DateTime? lastCompletedAt;

  /// 回看位：最近一次被人工/流程回看过的对象 ID（可空）。
  ///
  /// 语义：只记「回看到哪个对象」，不做大小比较、不做水位推进判断。
  /// 回看位与覆盖水位是两件事：覆盖水位回答「这批对象派生到哪了」，
  /// 回看位回答「人回头翻到哪一条了」。
  String? reviewedWatermark;

  /// 已覆盖到的 revision；未覆盖返回 0。
  int coveredRevision(String objectId) => covered[objectId] ?? 0;

  /// 是否已被覆盖到该 revision（幂等判重用）。
  bool covers(String objectId, int revision) =>
      coveredRevision(objectId) >= revision;

  /// 记一次「这一轮巩固跑成并结算了」。
  ///
  /// 只写时刻，不动覆盖水位：覆盖水位由 [WatermarkStore.advance] 负责推进，
  /// 这里记的是「结算时刻」这一维，两者互不覆盖。
  void markCompleted(DateTime at) {
    lastCompletedAt = at;
  }

  /// 记一次回看位。
  ///
  /// 只写字符串，**不做水位比较**：回看位不是「推进到哪」，不许用它推断
  /// 哪个对象已派生、哪个还没。
  void markReviewed(String objectId) {
    reviewedWatermark = objectId;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'personaKey': personaKey,
    'covered': <String, int>{...covered},
    'importedObjectIds': importedObjectIds.toList()..sort(),
    'importedAt': importedAt?.toIso8601String(),
    'lastCompletedAt': lastCompletedAt?.toIso8601String(),
    'reviewedWatermark': reviewedWatermark,
  };

  static PersonaWatermark? tryParse(String personaKey, Object? json) {
    if (json is! Map) return null;
    final Map<String, int> covered = <String, int>{};
    final Object? rawCovered = json['covered'];
    if (rawCovered is Map) {
      for (final MapEntry<Object?, Object?> e in rawCovered.entries) {
        final Object? v = e.value;
        if (e.key is String && v is int) covered[e.key! as String] = v;
      }
    }
    final Set<String> imported = <String>{};
    final Object? rawImported = json['importedObjectIds'];
    if (rawImported is List) {
      for (final Object? item in rawImported) {
        if (item is String) imported.add(item);
      }
    }
    final Object? rawAt = json['importedAt'];
    // 结算时刻：只认 ISO 串。串坏、类型不对、键缺失一律取 null，**绝不抛**——
    // 水位是派生状态，读坏了不该让整轮巩固崩掉。
    final Object? rawCompleted = json['lastCompletedAt'];
    final DateTime? lastCompletedAt = rawCompleted is String
        ? DateTime.tryParse(rawCompleted)
        : null;
    // 回看位：只接受非空字符串，其余一律 null（不猜、不兜底成空串）。
    final Object? rawReviewed = json['reviewedWatermark'];
    final String? reviewedWatermark = rawReviewed is String && rawReviewed.isNotEmpty
        ? rawReviewed
        : null;
    return PersonaWatermark(
      personaKey: personaKey,
      covered: covered,
      importedObjectIds: imported,
      importedAt: rawAt is String ? DateTime.tryParse(rawAt) : null,
      lastCompletedAt: lastCompletedAt,
      reviewedWatermark: reviewedWatermark,
    );
  }
}

/// 水位仓库：按 persona 存，覆盖写与重算缺口。
class WatermarkStore {
  WatermarkStore({required this.kv, this.keyPrefix = 'partner.consolidation'});

  /// 注入的 KV 端口（不引入新表）。
  final WatermarkKv kv;

  /// key 前缀。默认值让水位落在伙伴域自己的命名空间里。
  final String keyPrefix;

  /// 某个 persona 的水位 key。
  String keyFor(String personaKey) => '$keyPrefix.watermark.$personaKey';

  /// 读一个 persona 的水位；不存在返回空水位（不是错误）。
  Future<PersonaWatermark> load(String personaKey) async {
    final String? raw = await kv.read(keyFor(personaKey));
    if (raw == null || raw.isEmpty) {
      return PersonaWatermark(personaKey: personaKey);
    }
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      // 水位是派生状态：读坏了就当空的，重新算一遍即可（不丢事实，缺口会重新出现）。
      return PersonaWatermark(personaKey: personaKey);
    }
    return PersonaWatermark.tryParse(personaKey, decoded) ??
        PersonaWatermark(personaKey: personaKey);
  }

  /// 覆盖写一个 persona 的水位。
  Future<void> save(PersonaWatermark watermark) async {
    await kv.write(keyFor(watermark.personaKey), jsonEncode(watermark.toJson()));
  }

  /// 推进水位：只前进，不后退。
  ///
  /// 返回实际发生变化的条目数。同一 `(objectId, revision)` 重复推进不计数——
  /// 这是「重放幂等」在水位侧的体现。
  Future<int> advance(
    String personaKey,
    Iterable<WatermarkEntry> entries,
  ) async {
    final PersonaWatermark current = await load(personaKey);
    int changed = 0;
    for (final WatermarkEntry entry in entries) {
      final int before = current.coveredRevision(entry.objectId);
      if (entry.revision <= before) continue;
      current.covered[entry.objectId] = entry.revision;
      changed += 1;
    }
    if (changed > 0) {
      await save(current);
    }
    return changed;
  }

  /// 登记一次导入（§4.8.4「导入的数据不进水位的起点」）。
  ///
  /// 导入的对象被登记为「已覆盖」并记进导入集合：从导入时刻起算水位，
  /// 这些对象不会变成缺口，也就不会被二次派生。
  Future<PersonaWatermark> markImport(
    String personaKey,
    Iterable<String> objectIds, {
    DateTime? at,
  }) async {
    final PersonaWatermark current = await load(personaKey);
    for (final String id in objectIds) {
      current.importedObjectIds.add(id);
      // 覆盖到当前 revision：水位从导入时刻起算，而不是从 0 起算。
      current.covered.putIfAbsent(id, () => 1);
    }
    current.importedAt = at ?? current.importedAt ?? DateTime.now();
    await save(current);
    return current;
  }

  /// 记一次「这一轮巩固跑成并结算了」。
  ///
  /// 读改写三步：读出当前水位 → 打上结算时刻 → 覆盖写回。
  /// 复用既有 [load] / [save]，不引入第二套存储口径。
  Future<void> markCompleted(String personaKey, DateTime at) async {
    final PersonaWatermark current = await load(personaKey);
    current.markCompleted(at);
    await save(current);
  }

  /// 记一次回看位。
  ///
  /// 与 [markCompleted] 同构：读改写三步，只写字符串、不做水位比较。
  Future<void> markReviewed(String personaKey, String objectId) async {
    final PersonaWatermark current = await load(personaKey);
    current.markReviewed(objectId);
    await save(current);
  }

  /// 从当前库状态重算缺口（§4.8.4「重放 = 从当前库状态重算缺口」）。
  ///
  /// [currentObjects] 是调用方从库里读到的 `(objectId, revision)` 现状。
  /// 导入的对象被排除：它们不是待办。
  static List<WatermarkGap> computeGaps(
    PersonaWatermark watermark,
    Iterable<WatermarkEntry> currentObjects,
  ) {
    final List<WatermarkGap> gaps = <WatermarkGap>[];
    for (final WatermarkEntry obj in currentObjects) {
      if (watermark.importedObjectIds.contains(obj.objectId)) continue;
      final int covered = watermark.coveredRevision(obj.objectId);
      if (obj.revision > covered) {
        gaps.add(
          WatermarkGap(
            objectId: obj.objectId,
            currentRevision: obj.revision,
            coveredRevision: covered,
            isNewObject: covered == 0,
          ),
        );
      }
    }
    gaps.sort((WatermarkGap a, WatermarkGap b) =>
        a.objectId.compareTo(b.objectId));
    return gaps;
  }

  /// 从当前库状态重算缺口（异步版：先读水位）。
  Future<List<WatermarkGap>> computeGapsFrom(
    String personaKey,
    Iterable<WatermarkEntry> currentObjects,
  ) async {
    final PersonaWatermark watermark = await load(personaKey);
    return computeGaps(watermark, currentObjects);
  }
}
