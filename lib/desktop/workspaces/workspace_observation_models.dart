/// 授权目录观察的纯数据模型与边界工具。
///
/// 观察默认关闭。只有调用方明确登记 [WorkspaceRootGrant] 后，目录后端才会
/// 订阅通知并读取该根目录内的元数据；获准内容摘要也必须由授权显式开启。
/// 事实只保留来源、工作区、相对位置、材料版本、时间、缺口与权限，不复制正文。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 一个已由用户明确授权观察的目录根。
class WorkspaceRootGrant {
  const WorkspaceRootGrant({
    required this.rootId,
    required this.path,
    this.workspaceId,
    this.allowContentDigest = false,
  });

  /// 稳定根标识，不能由标题或连接号替代。
  final String rootId;

  /// 明确授权的绝对根目录；后端读取前还会再次校验其真实边界。
  final String path;

  /// 所属工作区身份；可稍后由宿主同步绑定。
  final String? workspaceId;

  /// 是否额外允许计算内容摘要；默认不读取文件内容。
  final bool allowContentDigest;

  WorkspaceRootGrant copyWith({
    String? workspaceId,
    bool clearWorkspaceId = false,
    bool? allowContentDigest,
  }) {
    return WorkspaceRootGrant(
      rootId: rootId,
      path: path,
      workspaceId: clearWorkspaceId ? null : (workspaceId ?? this.workspaceId),
      allowContentDigest: allowContentDigest ?? this.allowContentDigest,
    );
  }
}

/// 可随观察结论一起展示或同步的最小权限事实；不包含本机绝对路径。
class WorkspaceRootPermission {
  const WorkspaceRootPermission({
    required this.rootId,
    this.workspaceId,
    this.allowContentDigest = false,
  });

  final String rootId;
  final String? workspaceId;
  final bool allowContentDigest;
}

enum WorkspaceObservationStatus { scanning, active, disconnected, revoked }

enum WorkspaceGapKind {
  overflow,
  disconnected,
  scanIncomplete,
  boundaryRejected,
}

enum WorkspaceChangeKind { baseline, created, modified, renamed, deleted }

enum WorkspaceTimeConfidence { exact, withinGap, observed }

enum WorkspaceFileProbeStatus { present, missing, blocked, unavailable }

/// 对候选授权根做的只读身份核对。内容不包含正文或绝对路径。
class WorkspaceRootInspection {
  const WorkspaceRootInspection({
    required this.canonicalPath,
    required this.identityDigest,
  });

  final String canonicalPath;
  final String identityDigest;
}

/// 后端扫描到的单个文件元数据。
class WorkspaceScannedEntry {
  const WorkspaceScannedEntry({
    required this.relativePath,
    required this.size,
    required this.modifiedAt,
    this.contentDigest,
  });

  final String relativePath;
  final int size;
  final DateTime modifiedAt;
  final String? contentDigest;
}

/// 一次有界只读扫描的结果。
class WorkspaceScanResult {
  const WorkspaceScanResult({
    required this.entries,
    this.rejectedPaths = const <String>[],
    this.unreadablePaths = const <String>[],
    this.truncated = false,
  });

  final List<WorkspaceScannedEntry> entries;

  /// 扫描时识别到但没有跟随的软链接、目录联接等拒绝项。
  final List<String> rejectedPaths;

  /// 本应属于根目录但本次读不到的相对位置。
  final List<String> unreadablePaths;

  /// 达到条目或深度上限后的截断标记。
  final bool truncated;
}

/// 单个相对位置的实时探测结果。
class WorkspaceFileProbe {
  const WorkspaceFileProbe._(this.status, this.entry, this.reason);

  const WorkspaceFileProbe.present(WorkspaceScannedEntry entry)
    : this._(WorkspaceFileProbeStatus.present, entry, null);

  const WorkspaceFileProbe.missing()
    : this._(WorkspaceFileProbeStatus.missing, null, null);

  const WorkspaceFileProbe.blocked(String reason)
    : this._(WorkspaceFileProbeStatus.blocked, null, reason);

  const WorkspaceFileProbe.unavailable(String reason)
    : this._(WorkspaceFileProbeStatus.unavailable, null, reason);

  final WorkspaceFileProbeStatus status;
  final WorkspaceScannedEntry? entry;
  final String? reason;
}

sealed class WorkspaceWatchSignal {
  const WorkspaceWatchSignal();
}

final class WorkspaceWatchChanged extends WorkspaceWatchSignal {
  const WorkspaceWatchChanged({
    required this.relativePath,
    required this.change,
    this.isDirectory = false,
  });

  final String relativePath;
  final WorkspaceChangeKind change;
  final bool isDirectory;
}

final class WorkspaceWatchMoved extends WorkspaceWatchSignal {
  const WorkspaceWatchMoved({
    required this.fromRelativePath,
    required this.toRelativePath,
    this.isDirectory = false,
  });

  final String fromRelativePath;
  final String toRelativePath;
  final bool isDirectory;
}

final class WorkspaceWatchOverflow extends WorkspaceWatchSignal {
  const WorkspaceWatchOverflow({this.detail = ''});

  final String detail;
}

final class WorkspaceWatchDisconnected extends WorkspaceWatchSignal {
  const WorkspaceWatchDisconnected({this.detail = ''});

  final String detail;
}

final class WorkspaceWatchReconnected extends WorkspaceWatchSignal {
  const WorkspaceWatchReconnected({this.detail = ''});

  final String detail;
}

/// 材料在某一稳定时刻的版本指纹。
class WorkspaceVersionStamp {
  const WorkspaceVersionStamp({
    required this.versionId,
    required this.size,
    required this.modifiedAt,
    this.contentDigest,
  });

  final String versionId;
  final int size;
  final DateTime modifiedAt;
  final String? contentDigest;

  /// 有获准内容摘要时只按内容判同一版；无摘要才退回大小与修改时刻。
  bool sameVersionAs(WorkspaceVersionStamp other) {
    if (contentDigest != null && other.contentDigest != null) {
      return contentDigest == other.contentDigest;
    }
    return size == other.size &&
        modifiedAt.toUtc().microsecondsSinceEpoch ==
            other.modifiedAt.toUtc().microsecondsSinceEpoch;
  }
}

/// 当前仍在授权根内的一个稳定材料。
class WorkspaceObservedFile {
  const WorkspaceObservedFile({
    required this.materialId,
    required this.rootId,
    required this.relativePath,
    required this.version,
  });

  final String materialId;
  final String rootId;
  final String relativePath;
  final WorkspaceVersionStamp version;

  WorkspaceObservedFile movedTo(String nextPath, WorkspaceVersionStamp next) {
    return WorkspaceObservedFile(
      materialId: materialId,
      rootId: rootId,
      relativePath: nextPath,
      version: next,
    );
  }
}

/// 一条已归并的稳定版本事实。
class WorkspaceObservationFact {
  const WorkspaceObservationFact({
    required this.factId,
    required this.rootId,
    required this.materialId,
    required this.relativePath,
    required this.change,
    required this.version,
    required this.occurredAt,
    required this.observedAt,
    this.workspaceId,
    this.previousRelativePath,
    this.previousVersionId,
    this.timeConfidence = WorkspaceTimeConfidence.exact,
    this.baseline = false,
    this.acrossGap = false,
    this.gapIds = const <String>[],
    this.countsAsNewWork = true,
    this.source = 'directory_observer',
  });

  final String factId;
  final String rootId;
  final String? workspaceId;
  final String materialId;
  final String relativePath;
  final String? previousRelativePath;
  final WorkspaceChangeKind change;
  final WorkspaceVersionStamp version;
  final String? previousVersionId;
  final DateTime occurredAt;
  final DateTime observedAt;
  final WorkspaceTimeConfidence timeConfidence;
  final bool baseline;
  final bool acrossGap;
  final List<String> gapIds;
  final bool countsAsNewWork;
  final String source;

  WorkspaceObservationFact withWorkspaceId(String? nextWorkspaceId) {
    return WorkspaceObservationFact(
      factId: factId,
      rootId: rootId,
      workspaceId: nextWorkspaceId,
      materialId: materialId,
      relativePath: relativePath,
      previousRelativePath: previousRelativePath,
      change: change,
      version: version,
      previousVersionId: previousVersionId,
      occurredAt: occurredAt,
      observedAt: observedAt,
      timeConfidence: timeConfidence,
      baseline: baseline,
      acrossGap: acrossGap,
      gapIds: gapIds,
      countsAsNewWork: countsAsNewWork,
      source: source,
    );
  }
}

/// 一次监听溢出、断线或重扫不完整留下的覆盖缺口。
class WorkspaceObservationGap {
  const WorkspaceObservationGap({
    required this.id,
    required this.rootId,
    required this.kind,
    required this.startedAt,
    this.endedAt,
    this.rescanCompletedAt,
    this.detail = '',
  });

  final String id;
  final String rootId;
  final WorkspaceGapKind kind;
  final DateTime startedAt;
  final DateTime? endedAt;
  final DateTime? rescanCompletedAt;
  final String detail;

  bool get isOpen => rescanCompletedAt == null;

  WorkspaceObservationGap copyWith({
    DateTime? endedAt,
    DateTime? rescanCompletedAt,
    String? detail,
  }) {
    return WorkspaceObservationGap(
      id: id,
      rootId: rootId,
      kind: kind,
      startedAt: startedAt,
      endedAt: endedAt ?? this.endedAt,
      rescanCompletedAt: rescanCompletedAt ?? this.rescanCompletedAt,
      detail: detail ?? this.detail,
    );
  }
}

/// 一个授权根的监听状态、当前文件与待稳定路径。
class WorkspaceRootCoverage {
  const WorkspaceRootCoverage({
    required this.rootId,
    required this.status,
    this.subscribedAt,
    this.baselineCompletedAt,
    this.lastScanCompletedAt,
    this.observedThrough,
    this.savingPaths = const <String>[],
    this.blockedPaths = const <String>[],
  });

  final String rootId;
  final WorkspaceObservationStatus status;
  final DateTime? subscribedAt;
  final DateTime? baselineCompletedAt;
  final DateTime? lastScanCompletedAt;
  final DateTime? observedThrough;
  final List<String> savingPaths;
  final List<String> blockedPaths;

  bool get baselineComplete => baselineCompletedAt != null;
  bool get hasPendingChanges => savingPaths.isNotEmpty;
}

class WorkspaceRootSnapshot {
  const WorkspaceRootSnapshot({required this.coverage, required this.files});

  final WorkspaceRootCoverage coverage;
  final List<WorkspaceObservedFile> files;
}

/// 进程可读取的一次完整观察镜像；撤销根后其事实不再出现。
class WorkspaceObservationSnapshot {
  const WorkspaceObservationSnapshot({
    required this.at,
    required this.roots,
    required this.facts,
    required this.gaps,
    required this.permissions,
  });

  static final WorkspaceObservationSnapshot empty =
      WorkspaceObservationSnapshot(
        at: DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true),
        roots: const <WorkspaceRootSnapshot>[],
        facts: const <WorkspaceObservationFact>[],
        gaps: const <WorkspaceObservationGap>[],
        permissions: const <WorkspaceRootPermission>[],
      );

  final DateTime at;
  final List<WorkspaceRootSnapshot> roots;
  final List<WorkspaceObservationFact> facts;
  final List<WorkspaceObservationGap> gaps;
  final List<WorkspaceRootPermission> permissions;

  bool get isEmpty =>
      roots.isEmpty && facts.isEmpty && gaps.isEmpty && permissions.isEmpty;

  List<WorkspaceObservedFile> get files =>
      List<WorkspaceObservedFile>.unmodifiable(
        roots.expand((WorkspaceRootSnapshot root) => root.files),
      );

  List<WorkspaceObservationGap> get openGaps => gaps
      .where((WorkspaceObservationGap gap) => gap.isOpen)
      .toList(growable: false);

  List<WorkspaceObservationFact> factsForRoot(String rootId) => facts
      .where((WorkspaceObservationFact fact) => fact.rootId == rootId)
      .toList(growable: false);

  List<WorkspaceObservationGap> gapsForRoot(String rootId) => gaps
      .where((WorkspaceObservationGap gap) => gap.rootId == rootId)
      .toList(growable: false);
}

/// 目录观察所需的最小 IO 端口；业务层不直接假定真实设备路径。
abstract interface class WorkspaceDirectoryBackend {
  Future<void> validateRoot(WorkspaceRootGrant grant);

  Future<WorkspaceScanResult> scan(WorkspaceRootGrant grant);

  Stream<WorkspaceWatchSignal> watch(WorkspaceRootGrant grant);

  Future<WorkspaceFileProbe> probe(
    WorkspaceRootGrant grant,
    String relativePath,
  );
}

class WorkspaceBoundaryException implements Exception {
  const WorkspaceBoundaryException(this.reason);

  final String reason;

  @override
  String toString() => 'WorkspaceBoundaryException($reason)';
}

class WorkspaceRootUnavailableException implements Exception {
  const WorkspaceRootUnavailableException(this.reason);

  final String reason;

  @override
  String toString() => 'WorkspaceRootUnavailableException($reason)';
}

String _shortHash(String input) =>
    sha256.convert(utf8.encode(input)).toString().substring(0, 24);

/// 由根身份、路径与本次出现次序生成的材料身份；后续改名保留，删除重建另建。
String workspaceMaterialId({
  required String rootId,
  required String relativePath,
  String occurrence = '',
}) {
  return 'm_${_shortHash('$rootId|$relativePath|$occurrence')}';
}

/// 稳定版本号；摘要获准时按内容，未获准时按元数据。
String workspaceVersionId({
  required String materialId,
  required int size,
  required DateTime modifiedAt,
  String? contentDigest,
}) {
  final String versionBasis = contentDigest != null
      ? 'content:$contentDigest'
      : 'meta:$size:${modifiedAt.toUtc().microsecondsSinceEpoch}';
  return 'v_${_shortHash('$materialId|$versionBasis')}';
}

WorkspaceVersionStamp workspaceVersionFromEntry({
  required String materialId,
  required WorkspaceScannedEntry entry,
}) {
  return WorkspaceVersionStamp(
    versionId: workspaceVersionId(
      materialId: materialId,
      size: entry.size,
      modifiedAt: entry.modifiedAt,
      contentDigest: entry.contentDigest,
    ),
    size: entry.size,
    modifiedAt: entry.modifiedAt.toUtc(),
    contentDigest: entry.contentDigest,
  );
}

/// 把事件或扫描返回的路径规范成根内 POSIX 相对路径；越界或绝对路径返回空。
String normalizeWorkspaceRelativePath(String raw) {
  final String text = raw.trim().replaceAll(r'\', '/');
  if (text.isEmpty || text.startsWith('/')) return '';
  if (RegExp(r'^[A-Za-z]:').hasMatch(text)) return '';
  final List<String> segments = <String>[];
  for (final String segment in text.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') return '';
    segments.add(segment);
  }
  return segments.join('/');
}

/// 锁文件、编辑器临时件和系统缓存不进入材料版本。
bool isTransientWorkspaceFile(String relativePath) {
  final String path = normalizeWorkspaceRelativePath(relativePath);
  if (path.isEmpty) return true;
  final String name = path.split('/').last.toLowerCase();
  return name == '.ds_store' ||
      name == 'thumbs.db' ||
      name.startsWith(r'~$') ||
      name.endsWith('.tmp') ||
      name.endsWith('.swp') ||
      name.endsWith('.part') ||
      name.endsWith('.crdownload');
}

String workspaceDisplayName(String relativePath) {
  final String path = normalizeWorkspaceRelativePath(relativePath);
  if (path.isEmpty) return '';
  return path.split('/').last;
}

String workspacePathBasename(String raw) {
  final String text = raw.trim().replaceAll(r'\', '/');
  final List<String> segments = text
      .split('/')
      .where((String part) => part.isNotEmpty)
      .toList(growable: false);
  return segments.isEmpty ? text : segments.last;
}

String normalizeWorkspaceRootPathForBinding(String raw) {
  String text = raw.trim().replaceAll(r'\', '/');
  while (text.length > 1 && text.endsWith('/')) {
    text = text.substring(0, text.length - 1);
  }
  if (RegExp(r'^[A-Za-z]:').hasMatch(text)) return text.toLowerCase();
  return text;
}
