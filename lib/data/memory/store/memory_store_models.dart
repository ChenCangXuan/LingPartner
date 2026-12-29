/// 心智存储的数据值类型与 journal 事件常量。
///
/// 由 `lib/data/memory/memory_store.dart` 统一对外 re-export，外部调用方保持
/// 单入口导入不变。
library;

import '../memory_write_validator.dart';

/// 写入结果：成功时的稳定信息。
class MemoryWriteResult {
  const MemoryWriteResult({
    required this.objectId,
    required this.revision,
    required this.path,
    required this.contentHash,
  });

  final String objectId;
  final int revision;

  /// 相对 persona 根的路径。
  final String path;

  /// 写入内容的 sha256（回读校验通过后才有意义）。
  final String contentHash;
}

/// 一个可遗忘的心智对象的只读摘要（G7-3，「忘掉这件事」页的数据源）。
///
/// 只带做选择所需的字段；正文、hash、来源一律不带。[objectId] 是
/// `MemoryStore.forget` 唯一认的键，盘上无 id 的对象该字段为空串。
class MemoryObjectBrief {
  const MemoryObjectBrief({
    required this.objectId,
    required this.relativePath,
    required this.summary,
    required this.type,
    required this.status,
    required this.updatedAt,
    required this.revision,
  });

  /// front-matter 的 id；没有 id 时为空串。
  final String objectId;

  /// 相对 persona 根的路径（分隔符统一为 `/`）。
  final String relativePath;

  /// front-matter 的摘要；没有摘要时为空串（页面用路径兜底显示）。
  final String summary;

  /// 类型的人话标签来源（wire 值，如 `episode`）；解析不出为 `unknown`。
  final String type;

  /// 状态的人话标签来源（wire 值，如 `active`）；解析不出为 `unknown`。
  final String status;

  /// front-matter 的 `updated_at`；缺失或格式不对为 null（不编造时间）。
  final DateTime? updatedAt;

  /// front-matter 的 revision；缺失为 0。
  final int revision;
}

/// 一条 journal 事件的字段（§4.9.2）。
///
/// 一行一事件的纯文本格式用 `key=value` 以空格分隔，便于 grep 与人工定位。
class JournalEvent {
  const JournalEvent({
    required this.at,
    required this.kind,
    required this.objectId,
    required this.path,
    required this.revision,
    required this.afterHash,
    this.actorKind = 'consolidation',
    this.note = '',
  });

  final DateTime at;

  /// `write` / `revision` / `system_repair` / `delete` / `import` /
  /// `memory_change` / `forgotten`。
  final String kind;
  final String objectId;
  final String path;
  final int revision;
  final String afterHash;

  /// `consolidation` / `manual` / `import` / `system`。
  final String actorKind;
  final String note;

  String format() {
    final String ts = at.toIso8601String();
    final StringBuffer out = StringBuffer()
      ..write('$ts | $kind | id=$objectId | rev=$revision | ')
      ..write('path=$path | hash=$afterHash | actor=$actorKind');
    if (note.isNotEmpty) out.write(' | note=$note');
    return out.toString();
  }

  /// [format] 的逆运算：把一行 journal 文本解析回事件；坏行返回 null 而不是抛。
  static JournalEvent? parseLine(String raw) {
    final List<String> parts = raw.split(' | ');
    if (parts.length < 7) return null;
    final DateTime? at = DateTime.tryParse(parts[0].trim());
    if (at == null) return null;
    final String kind = parts[1].trim();
    if (kind.isEmpty) return null;
    final String? objectId = _valueOf(parts[2], 'id');
    final int? revision = int.tryParse(_valueOf(parts[3], 'rev') ?? '');
    final String? path = _valueOf(parts[4], 'path');
    final String? afterHash = _valueOf(parts[5], 'hash');
    final String? actorKind = _valueOf(parts[6], 'actor');
    if (objectId == null ||
        revision == null ||
        path == null ||
        afterHash == null ||
        actorKind == null) {
      return null;
    }
    final String note = parts.length > 7
        ? (_valueOf(parts.sublist(7).join(' | '), 'note') ?? '')
        : '';
    return JournalEvent(
      at: at,
      kind: kind,
      objectId: objectId,
      path: path,
      revision: revision,
      afterHash: afterHash,
      actorKind: actorKind,
      note: note,
    );
  }

  static String? _valueOf(String segment, String key) {
    final String prefix = '$key=';
    final String trimmed = segment.trim();
    if (!trimmed.startsWith(prefix)) return null;
    final String value = trimmed.substring(prefix.length);
    return value.isEmpty ? null : value;
  }
}

/// 崩溃恢复的处置档位（契约 `09` §9.4.4、`04` §4.3.3 的三档表）。
enum MemoryRepairTier {
  /// 第 1 档：上一 revision 快照在，回退到它。
  restoredFromSnapshot('restored_from_snapshot'),

  /// 第 2 档：没有快照，但盘上内容还能解析——保留不动，只记「可疑」。
  keptUnsnapshotted('kept_unsnapshotted'),

  /// 第 3 档：没有快照且解析不出——原地改名隔离，内容一个字节不动。
  quarantinedCorrupt('quarantined_corrupt');

  const MemoryRepairTier(this.wire);

  /// 稳定字符串码。journal 的 note 与巡检记录都按它判档，不按枚举名。
  final String wire;
}

/// 一个心智对象在盘上的当前状态（净差观察器的输入，G4-1）。
///
/// **判据是 [sha256] 而不是 [mtimeMs]**：mtime 在复制、touch、整目录同步时
/// 会变而内容不变，拿 mtime 判「变了」会让伙伴每轮都收到一条假净差。
/// 毫秒整数列落库（而不是 DateTime）是为了让基线表与 SQLite 的整数比较
/// 一致，不跨时区做字符串比较。
class MemoryObjectState {
  const MemoryObjectState({
    required this.relativePath,
    required this.sha256,
    required this.sizeBytes,
    required this.mtimeMs,
    required this.revision,
  });

  /// 相对 persona 根的路径（分隔符统一为 `/`）。
  final String relativePath;

  /// 内容的 sha256（十六进制小写，64 位）。
  final String sha256;

  /// 内容字节数。
  final int sizeBytes;

  /// 文件 mtime（Unix 毫秒）。只做记录与人工排查，不参与净差判定。
  final int mtimeMs;

  /// 对象声明的 revision；文件存在却解析不出时为 -1。
  final int revision;
}

/// 一次遗忘的执行结果（G4-4，任务书 §四）。
///
/// **不做整单拒绝**：四步里任何一步失败只记进 [failedParts]，其余步骤照做，
/// 调用方据此如实告知「哪部分没做到」，而不是回一句「失败」把已完成的步骤
/// 一起抹掉。字符串是稳定标识（不含正文），可直接进日志与报告。
class ForgetReport {
  const ForgetReport({
    required this.objectRemoved,
    required this.staleMarked,
    required this.auditWritten,
    required this.failedParts,
  });

  /// 目标对象是否已从活对象区移入回收站。
  final bool objectRemoved;

  /// 被标成 stale 的引用方数量（已经是 stale 的也算，它确实处于 stale）。
  final int staleMarked;

  /// forgotten 审计行是否落账。
  final bool auditWritten;

  /// 失败分段：target_not_found / l0_anchor / delete 加路径 / stale 加路径 /
  /// audit / index / scan 加异常类型。
  final List<String> failedParts;
}

/// journal 的事件种类：一次净差观察的汇总事件（G4-1）。
///
/// 只带路径与条数，**不带正文**——它是给「哪天记忆被动过」留痕的，
/// 不是第二份心智内容（契约 `04` §4.3.7）。
const String kJournalKindMemoryChange = 'memory_change';

/// journal 的事件种类：一次遗忘的审计事件（G4-4）。
const String kJournalKindForgotten = 'forgotten';

/// journal 的事件种类：一次删除（G4-3 起删除先入回收站再记这一行）。
///
/// **删除也留痕**：回收站 7 天后真删，那时对象已经不在盘上，只有 journal
/// 能回答「它是什么时候被谁删的」。`afterHash` 写 `none` 而不是真 hash——
/// 崩溃恢复只认 64 位 hash，拿删除事件的 hash 去比对一个已经不存在的文件
/// 会把正常删除误判成「崩在两步之间」。
const String kJournalKindDelete = 'delete';

/// 校验器的额外上下文（不把 MemoryValidationContext 直接暴露给调用方，
/// 免得每个调用点都要构造一个「已知 ID 全集」）。
class MemoryValidationContextExtra {
  const MemoryValidationContextExtra({
    this.hasOtherActiveForSection = false,
    this.knownObjectIds = const <String>{},
    this.knownCauseIds = const <String>{},
    this.knownTaskIds = const <String>{},
    this.knownRecordIds = const <String>{},
    this.knownFilePaths = const <String>{},
    this.knownSessionIds = const <String>{},
  });

  final bool hasOtherActiveForSection;
  final Set<String> knownObjectIds;
  final Set<String> knownCauseIds;
  final Set<String> knownTaskIds;
  final Set<String> knownRecordIds;
  final Set<String> knownFilePaths;
  final Set<String> knownSessionIds;

  MemoryValidationContext toContext(int existingRevision) =>
      MemoryValidationContext(
        existingRevision: existingRevision,
        hasOtherActiveForSection: hasOtherActiveForSection,
        knownObjectIds: knownObjectIds,
        knownCauseIds: knownCauseIds,
        knownTaskIds: knownTaskIds,
        knownRecordIds: knownRecordIds,
        knownFilePaths: knownFilePaths,
        knownSessionIds: knownSessionIds,
      );
}

/// 一次修复的完整描述。
class MemoryRepairOutcome {
  const MemoryRepairOutcome({
    required this.relativePath,
    required this.tier,
    required this.objectId,
    required this.revisionAfter,
    required this.hashAfter,
    this.quarantinedPath = '',
  });

  /// 被修复的对象相对路径（persona 根相对）。
  final String relativePath;
  final MemoryRepairTier tier;

  /// 修复确定的对象 ID（第 3 档解析不出，记空串）。
  final String objectId;

  /// 修复后磁盘上的 revision 与实算 sha256（第 3 档按「无对象」记 0 与空内容 hash）。
  final int revisionAfter;
  final String hashAfter;

  /// 第 3 档的隔离文件名（同一目录内的相对路径）；其余档为空串。
  final String quarantinedPath;
}

/// 一次启动修复的汇总。
class MemoryRepairReport {
  const MemoryRepairReport(this.outcomes);

  final List<MemoryRepairOutcome> outcomes;

  /// 被修复的相对路径清单（`repairOnStart` 的旧返回语义）。
  List<String> get paths => outcomes
      .map((MemoryRepairOutcome outcome) => outcome.relativePath)
      .toList(growable: false);

  bool get isEmpty => outcomes.isEmpty;
}

/// 批量处置「未决对象」的一条失败（`09` §9.4.4 第 2 档出口的批量形状）。
///
/// 字段全是稳定标识：[relativePath] 给人工定位，[code] 是
/// `MemoryErrorCode.wire`（如 `memory-conflict`），[detail] 是写入链给出的
/// 稳定短码。**不带异常原文、不带对象正文**——它可以直接进日志与报告。
class DismissFailure {
  const DismissFailure({
    required this.relativePath,
    required this.objectId,
    required this.code,
    required this.detail,
  });

  /// 目标对象相对 persona 根的路径。
  final String relativePath;

  /// 目标对象的 front-matter id；解析不出时为空串。
  final String objectId;

  /// `MemoryErrorCode` 的 wire 值；不是 `MemoryWriteException` 的失败归到
  /// `memory-invalid` 或 `memory-unavailable` 两档。
  final String code;

  /// 稳定短码（如 `raw_missing` / `parse_failed` / 写入链的 detail）。
  final String detail;

  @override
  String toString() => 'DismissFailure($relativePath: $code $detail)';
}

/// 一次批量转正的汇总（`09` §9.4.4 第 2 档出口的批量形状）。
///
/// 三个字段各自回答一个问题：[dismissed] 是「这次真的转正了几条」，
/// [auditAppended] 是「journal 是否真的多了审计行」，[failures] 是「哪几条没成、
/// 为什么」。**不做整单拒绝**：一条失败不影响其余条，也不把已完成的转正抹掉。
class DismissUnresolvedResult {
  const DismissUnresolvedResult({
    required this.dismissed,
    required this.auditAppended,
    required this.failures,
  });

  /// 本次真正转正成功的条数（以重查未决集合的差值为准，不数自己的循环）。
  final int dismissed;

  /// 本次是否真的往 journal 追加了至少一行审计。
  ///
  /// `MemoryStore.recordInspectionAudit` 返回 void 且自带去重（§9.8.3「审计行去重」段），
  /// 所以只能靠「追加前后的 journal 事件条数」判断；重放一次命中去重时为 false。
  final bool auditAppended;

  /// 逐条失败原因（稳定码，不含正文）。
  final List<DismissFailure> failures;

  bool get ok => failures.isEmpty;
}
