/// 双端统一活目标板（Workpad）、成果凭证（Proof）与验收状态（ReviewState）模型。
///
/// 供 `WorkerAssignments`、`HostSessionReports`、`host_kit 2.3.0` 编解码器、
/// 掌控看板聚合器与伙伴工具面共享，保持零数据库与零 UI 依赖。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart' show immutable, listEquals;

/// 单条事项保留的成果凭证条目上限。
const int kMaxProofItems = 12;

/// 成果凭证类别闭集（与 `host_kit 2.3.0` `update_task_progress.proof[].kind` 对齐）。
enum ProofKind {
  /// 门禁或自动化测试检查结果。
  gate('gate'),

  /// Git 提交记录。
  commit('commit'),

  /// 版本发布 / 发版产物。
  release('release'),

  /// 产出或修改的文件路径。
  file('file'),

  /// 界面截图或视觉证据。
  screenshot('screenshot'),

  /// 外部或本地可点击链接。
  link('link'),

  /// 轻量说明或补充摘记。
  note('note');

  const ProofKind(this.wireValue);

  /// 协议与持久化使用的稳定串。
  final String wireValue;

  /// 是否属于高分量交付产物凭证（触发智能分流进入待验收区）。
  bool get isDeliverableArtifact =>
      this == ProofKind.commit ||
      this == ProofKind.release ||
      this == ProofKind.file ||
      this == ProofKind.screenshot;

  /// 容错解析协议串；无法识别时返回 null。
  static ProofKind? tryParse(Object? raw) {
    if (raw is! String) return null;
    final String normalized = raw.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    for (final ProofKind kind in ProofKind.values) {
      if (kind.wireValue == normalized) return kind;
    }
    return null;
  }
}

/// 单条结构化成果凭证。
@immutable
class ProofItem {
  const ProofItem({
    required this.kind,
    required this.label,
    required this.value,
    this.pathOrUrl,
  });

  /// 凭证类别。
  final ProofKind kind;

  /// 面向用户的简洁标签（如「单测门禁」「提交」「发版包」）。
  final String label;

  /// 核心凭证值（如 commit hash、版本号、摘要数值或文件名）。
  final String value;

  /// 可点击展开或跳转的文件路径 / 链接（可空）。
  final String? pathOrUrl;

  /// 编码为 JSON 键值表。
  Map<String, Object?> toJson() => <String, Object?>{
        'kind': kind.wireValue,
        'label': label,
        'value': value,
        if (pathOrUrl != null && pathOrUrl!.isNotEmpty) 'pathOrUrl': pathOrUrl,
      };

  /// 从解码后的 JSON 对象容错还原；缺必填项或类别非法时返回 null。
  static ProofItem? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final ProofKind? kind = ProofKind.tryParse(raw['kind']);
    if (kind == null) return null;

    final Object? rawLabel = raw['label'];
    final Object? rawValue = raw['value'];
    if (rawLabel is! String || rawValue is! String) return null;
    final String label = rawLabel.trim();
    final String value = rawValue.trim();
    if (label.isEmpty || value.isEmpty) return null;

    final Object? rawPath = raw['pathOrUrl'] ?? raw['path_or_url'];
    final String? pathOrUrl = rawPath is String && rawPath.trim().isNotEmpty
        ? rawPath.trim()
        : null;

    return ProofItem(
      kind: kind,
      label: label,
      value: value,
      pathOrUrl: pathOrUrl,
    );
  }

  /// 从解码后的 JSON 列表容错还原凭证列表（自动按 `(kind, value)` 去重并限长 [kMaxProofItems]）。
  static List<ProofItem> tryListFromJson(Object? raw) {
    if (raw is! List) return const <ProofItem>[];
    final List<ProofItem> parsed = <ProofItem>[];
    for (final Object? entry in raw) {
      final ProofItem? item = tryFromJson(entry);
      if (item != null) parsed.add(item);
    }
    return mergeProofItems(const <ProofItem>[], parsed);
  }

  /// 从数据库 `proof_json` 文本列解码凭证列表；空串或损坏 JSON 回落为空列表。
  static List<ProofItem> decodeListJson(String? rawJson) {
    if (rawJson == null || rawJson.trim().isEmpty) {
      return const <ProofItem>[];
    }
    try {
      final Object? decoded = jsonDecode(rawJson);
      return tryListFromJson(decoded);
    } on FormatException {
      return const <ProofItem>[];
    }
  }

  /// 将凭证列表编码为可落库 JSON 数组字符串（自动去重并限长 [kMaxProofItems]）。
  static String encodeListJson(List<ProofItem> items) {
    final List<ProofItem> normalized =
        mergeProofItems(const <ProofItem>[], items);
    return jsonEncode(<Map<String, Object?>>[
      for (final ProofItem item in normalized) item.toJson(),
    ]);
  }

  /// 按 `(kind, value)` 幂等合并成果凭证，并强制上限 [kMaxProofItems]。
  ///
  /// 规则：
  /// 1. 先将 [incoming] 自身按 `(kind, value)` 去重并保留尾部至多 [kMaxProofItems] 项，
  ///    保证即使单次来稿超长，重复合入仍严格幂等；
  /// 2. 命中既有 `(kind, value)` 时原地覆写更新，不改变原位置且不产生重复行；
  /// 3. 合并后总数超出 [kMaxProofItems] 时保留最新尾部 [kMaxProofItems] 项，
  ///    确保最新的提交、发版与门禁结论不被早期旧条目挤出。
  static List<ProofItem> mergeProofItems(
    List<ProofItem> existing,
    List<ProofItem> incoming,
  ) {
    final List<ProofItem> normalizedExisting = _dedupAndTrimTail(existing);
    final List<ProofItem> normalizedIncoming = _dedupAndTrimTail(incoming);

    final List<ProofItem> merged = <ProofItem>[...normalizedExisting];
    final Map<(ProofKind, String), int> indexByKey = <(ProofKind, String), int>{
      for (int i = 0; i < merged.length; i++)
        (merged[i].kind, merged[i].value.trim()): i,
    };

    for (final ProofItem item in normalizedIncoming) {
      final (ProofKind, String) key = (item.kind, item.value.trim());
      final int? existingIndex = indexByKey[key];
      if (existingIndex != null) {
        merged[existingIndex] = item;
      } else {
        indexByKey[key] = merged.length;
        merged.add(item);
      }
    }

    if (merged.length > kMaxProofItems) {
      return List<ProofItem>.unmodifiable(
        merged.sublist(merged.length - kMaxProofItems),
      );
    }
    return List<ProofItem>.unmodifiable(merged);
  }

  static List<ProofItem> _dedupAndTrimTail(List<ProofItem> items) {
    if (items.isEmpty) return const <ProofItem>[];
    final List<ProofItem> deduped = <ProofItem>[];
    final Map<(ProofKind, String), int> indexByKey =
        <(ProofKind, String), int>{};
    for (final ProofItem item in items) {
      final (ProofKind, String) key = (item.kind, item.value.trim());
      final int? existingIndex = indexByKey[key];
      if (existingIndex != null) {
        deduped[existingIndex] = item;
      } else {
        indexByKey[key] = deduped.length;
        deduped.add(item);
      }
    }
    if (deduped.length > kMaxProofItems) {
      return deduped.sublist(deduped.length - kMaxProofItems);
    }
    return deduped;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ProofItem &&
        other.kind == kind &&
        other.label == label &&
        other.value == value &&
        other.pathOrUrl == pathOrUrl;
  }

  @override
  int get hashCode => Object.hash(kind, label, value, pathOrUrl);

  @override
  String toString() {
    final StringBuffer buffer = StringBuffer(
      'ProofItem(kind: ${kind.wireValue}, label: $label, value: $value',
    );
    if (pathOrUrl != null) {
      buffer.write(', pathOrUrl: $pathOrUrl');
    }
    buffer.write(')');
    return buffer.toString();
  }
}

/// 活目标板快照（总目标、硬约束、已拍板关键决策）。
@immutable
class WorkpadSnapshot {
  const WorkpadSnapshot({
    this.objective = '',
    this.constraints = const <String>[],
    this.decisions = const <String>[],
  });

  /// 空目标板常量。
  static const WorkpadSnapshot empty = WorkpadSnapshot();

  /// 一句话总目标。
  final String objective;

  /// 硬约束列表。
  final List<String> constraints;

  /// 已拍板的关键决策列表。
  final List<String> decisions;

  /// 是否已具备有效总目标（桌面根会话自动上板判据之一）。
  bool get hasMeaningfulObjective => objective.trim().isNotEmpty;

  /// 目标、约束与决策是否全部为空。
  bool get isEmpty =>
      !hasMeaningfulObjective && constraints.isEmpty && decisions.isEmpty;

  /// 是否包含任意有效目标板内容。
  bool get isNotEmpty => !isEmpty;

  /// 编码为 JSON 键值表。
  Map<String, Object?> toJson() => <String, Object?>{
        'objective': objective,
        'constraints': constraints,
        'decisions': decisions,
      };

  /// 编码为可落库 JSON 字符串。
  String toJsonString() => jsonEncode(toJson());

  /// 从解码对象或 JSON 字符串容错还原；空串、损坏 JSON 或非对象返回 null。
  static WorkpadSnapshot? tryFromJson(Object? raw) {
    if (raw is String) {
      if (raw.trim().isEmpty) return null;
      try {
        return tryFromJson(jsonDecode(raw));
      } on FormatException {
        return null;
      }
    }
    if (raw is! Map) return null;

    final Object? rawObjective = raw['objective'];
    final String objective =
        rawObjective is String ? rawObjective.trim() : '';
    final List<String> constraints = _extractStringList(raw['constraints']);
    final List<String> decisions = _extractStringList(raw['decisions']);

    return WorkpadSnapshot(
      objective: objective,
      constraints: constraints,
      decisions: decisions,
    );
  }

  /// 从数据库 `workpad_json` 文本列解码；为空或非法时回落 [WorkpadSnapshot.empty]。
  static WorkpadSnapshot fromJsonStringOrEmpty(String? rawJson) =>
      tryFromJson(rawJson) ?? WorkpadSnapshot.empty;

  static List<String> _extractStringList(Object? raw) {
    if (raw is! List) return const <String>[];
    final List<String> out = <String>[];
    for (final Object? entry in raw) {
      if (entry is! String) continue;
      final String trimmed = entry.trim();
      if (trimmed.isNotEmpty) out.add(trimmed);
    }
    return List<String>.unmodifiable(out);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is WorkpadSnapshot &&
        other.objective == objective &&
        listEquals(other.constraints, constraints) &&
        listEquals(other.decisions, decisions);
  }

  @override
  int get hashCode => Object.hash(
        objective,
        Object.hashAll(constraints),
        Object.hashAll(decisions),
      );

  @override
  String toString() => 'WorkpadSnapshot('
      'objective: $objective, '
      'constraints: $constraints, '
      'decisions: $decisions)';
}

/// 根事项在掌控看板上的验收状态闭集（与 `review_state` 列值一一对应）。
enum MissionReviewState {
  /// 无需验收或尚未进入验收环节（含存量历史行默认值）。
  none('none'),

  /// 成果已就位，等待用户确认完成或打回修改。
  pendingReview('pending_review'),

  /// 用户已确认验收通过。
  approved('approved'),

  /// 用户已打回修改，重开继续推进。
  reworkRequested('rework_requested');

  const MissionReviewState(this.wireValue);

  /// 落库与协议使用的稳定串。
  final String wireValue;

  /// 容错解析协议串或枚举名；无法识别时返回 null。
  static MissionReviewState? tryParse(Object? raw) {
    if (raw is! String) return null;
    final String normalized = raw.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    for (final MissionReviewState state in MissionReviewState.values) {
      if (state.wireValue == normalized ||
          state.name.toLowerCase() == normalized) {
        return state;
      }
    }
    return null;
  }
}

/// 按任务分量智能分流：判断已完成事项是否应进入「待你验收」区（`pending_review`）。
///
/// 规则：
/// - 轻查询与快轨自动化（本机任务、未显式标验收、无高分量交付产物凭证）直接归入完成历史；
/// - 满足以下任一条件时进入 `pendingReview`：
///   1. 远程宿主事项（`isRemote == true`，典型为研发与文档类重任务）；
///   2. 任务或宿主报告显式标记 `needsReviewFlag == true`；
///   3. 用户显式要求做完验收（`explicitlyRequestedReview == true`）；
///   4. 成果凭证包含 `commit`、`release`、`file` 或 `screenshot` 高分量交付物。
bool shouldEnterPendingReview({
  required bool isRemote,
  required bool needsReviewFlag,
  required List<ProofItem> proof,
  required bool explicitlyRequestedReview,
}) {
  if (explicitlyRequestedReview || needsReviewFlag || isRemote) {
    return true;
  }
  return proof.any((ProofItem item) => item.kind.isDeliverableArtifact);
}
