/// 巩固管线证据模型、独立性校验与置信度调整。
///
/// 由 `lib/router/consolidation.dart` 重新 `export`。
library;

import '../consolidation_schedule.dart';

/// 一条输入证据（L3 对象 / 会话归档 episode / 用户纠正）。
class ConsolidationEvidenceItem {
  const ConsolidationEvidenceItem({
    required this.objectId,
    required this.revision,
    required this.kind,
    this.causeId,
    this.sourceId,
    this.restatedFrom,
    this.isModelRestatement = false,
    this.occurredAt,
    this.salience = 0,
    this.confidence,
    this.type,
    this.status = 'active',
    this.personaKey,
  });

  /// 对象 ID。
  final String objectId;

  /// 当前 revision。
  final int revision;

  /// `episode` / `impression` / `belief` / `memory` / `session_entry`。
  final String kind;

  /// 事件因：同一 `causeId` 只计一次。
  final String? causeId;

  /// 独立来源标识（说话的人 / 系统）。null = 无来源的模型断言。
  final String? sourceId;

  /// 模型转述所指向的原对象（转述不是独立证据）。
  final String? restatedFrom;

  /// 是否是模型转述。
  final bool isModelRestatement;

  /// 发生时间（L2 重算用）。
  final DateTime? occurredAt;

  /// 显著度（L2 重算用）。
  final double salience;

  /// 置信度（L2 重算用）。
  final double? confidence;

  /// L3 类型（`episode` / `impression_relation` / `belief`）。
  final String? type;

  /// 对象状态。
  final String status;

  /// 来源伙伴键（供跨伙伴共享画像溯源用；单人格场景可为 null）。
  final String? personaKey;
}

/// 证据独立性校验的结果。
class EvidenceIndependenceResult {
  const EvidenceIndependenceResult({
    required this.independent,
    required this.independentSourceIds,
    required this.duplicateCount,
    required this.restatementCount,
    required this.sourcelessObjectIds,
  });

  /// 去重后的独立证据（同一 causeId 只留一条；模型转述不计入）。
  final List<ConsolidationEvidenceItem> independent;

  /// 独立来源集合（转述不增加来源；同一来源重复出现只算一次）。
  final Set<String> independentSourceIds;

  /// 被 causeId 去重掉的条数。
  final int duplicateCount;

  /// 被判为模型转述而剔除的条数。
  final int restatementCount;

  /// 无来源的模型断言（只能落成 candidate，不能落成 active）。
  final List<String> sourcelessObjectIds;

  int get independentCount => independent.length;

  int get sourceCount => independentSourceIds.length;
}

/// 证据独立性校验。
///
/// 四条规则的可执行版本：
/// 1. 同一 `causeId` 只计一次；
/// 2. 模型转述不是独立来源；
/// 3. 无来源的模型断言只能落成 `candidate`，不能落成 `active`；
/// 4. `confidence` 按独立来源计数，不按事件次数。
abstract final class EvidenceIndependence {
  /// 执行校验。
  static EvidenceIndependenceResult analyze(
    List<ConsolidationEvidenceItem> items,
  ) {
    final Map<String, ConsolidationEvidenceItem> byId =
        <String, ConsolidationEvidenceItem>{
          for (final ConsolidationEvidenceItem item in items)
            item.objectId: item,
        };

    final Map<String, String?> effectiveSource = <String, String?>{};
    for (final ConsolidationEvidenceItem item in items) {
      effectiveSource[item.objectId] = _resolveSource(item, byId, <String>{});
    }

    final List<ConsolidationEvidenceItem> restatements =
        <ConsolidationEvidenceItem>[];
    final Map<String, List<ConsolidationEvidenceItem>> groups =
        <String, List<ConsolidationEvidenceItem>>{};
    for (final ConsolidationEvidenceItem item in items) {
      if (item.isModelRestatement) {
        restatements.add(item);
        continue;
      }
      final String key = item.causeId ?? item.objectId;
      groups.putIfAbsent(key, () => <ConsolidationEvidenceItem>[]).add(item);
    }

    final List<ConsolidationEvidenceItem> independent =
        <ConsolidationEvidenceItem>[];
    final Set<String> sources = <String>{};
    final List<String> sourceless = <String>[];
    int duplicates = 0;

    final List<String> groupKeys = groups.keys.toList()..sort();
    for (final String key in groupKeys) {
      final List<ConsolidationEvidenceItem> members = groups[key]!;
      final List<ConsolidationEvidenceItem> sorted =
          List<ConsolidationEvidenceItem>.of(members)..sort(
            (ConsolidationEvidenceItem a, ConsolidationEvidenceItem b) =>
                a.objectId.compareTo(b.objectId),
          );
      independent.add(sorted.first);
      duplicates += sorted.length - 1;
      for (final ConsolidationEvidenceItem member in sorted) {
        final String? source = effectiveSource[member.objectId];
        if (source == null) {
          if (member.objectId == sorted.first.objectId) {
            sourceless.add(member.objectId);
          }
          continue;
        }
        sources.add(source);
      }
    }

    for (final ConsolidationEvidenceItem item in restatements) {
      final String? source = effectiveSource[item.objectId];
      if (source != null) sources.add(source);
    }

    independent.sort(
      (ConsolidationEvidenceItem a, ConsolidationEvidenceItem b) =>
          a.objectId.compareTo(b.objectId),
    );
    sourceless.sort();

    return EvidenceIndependenceResult(
      independent: independent,
      independentSourceIds: sources,
      duplicateCount: duplicates,
      restatementCount: restatements.length,
      sourcelessObjectIds: sourceless,
    );
  }

  /// 解析一条证据的有效来源。
  static String? _resolveSource(
    ConsolidationEvidenceItem item,
    Map<String, ConsolidationEvidenceItem> byId,
    Set<String> visiting,
  ) {
    if (!item.isModelRestatement) return item.sourceId;
    if (!visiting.add(item.objectId)) return null;
    final String? originId = item.restatedFrom;
    if (originId == null) return null;
    final ConsolidationEvidenceItem? origin = byId[originId];
    if (origin == null) return null;
    return _resolveSource(origin, byId, visiting);
  }
}

/// confidence 的独立来源调整（按独立来源计数，不按事件次数）。
abstract final class ConsolidationConfidence {
  /// 按独立来源数调整 confidence。
  static double adjust({
    required double base,
    required int independentSourceCount,
    required ConsolidationScheduleConfig config,
  }) {
    if (independentSourceCount <= 0) return base;
    final double raw =
        base + config.confidenceStepPerSource * (independentSourceCount - 1);
    return raw > config.confidenceCap ? config.confidenceCap : raw;
  }
}
