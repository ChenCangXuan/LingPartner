/// `deliverables/presented` 会话日志事件抽取与当轮交付物提取（契约 02 §2.5.9、方案 §3.2 #1）。
///
/// 职责边界：
/// - 从 `SessionLogEvent` 中识别 `deliverables/presented`（以及 `present` 工具调用回执），
///   抽取真实面向用户的交付成果（图片、文档、图表、页面、附件等），上限为当轮最新 4 项；
/// - 将真实面向用户的交付物（`file` / `screenshot` / `link` / `release`）与底层工程证明
///   （`gate` / `commit` / `note`）分离，供掌控卡片直接挂载 0–4 项真成果预览、
///   工程细节下沉到详情页底部折叠「工程明细」段。
library;

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' show SessionLogEvent, ToolCallEvent;

import '../core/events/partner_domain_event_bus.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/worker_assignment_store.dart';
import 'models/workpad_proof_models.dart';

/// 单条掌控卡片上默认直接展示的当轮真交付物上限（0–4 项）。
const int kMaxPresentedDeliverables = 4;

/// `deliverables/presented` 事件类型名闭集。
const Set<String> kPresentedDeliverableEventTypes = <String>{
  'deliverables/presented',
  'deliverable/presented',
  'artifact/presented',
};

/// `present` 类工具名称闭集（兼容宿主以 `tool/call` 形式落日志的 `present` 工具）。
const Set<String> kPresentToolNames = <String>{
  'present',
  'present_deliverable',
  'present_file',
};

/// 判断事件是否携带当轮面向用户的交付物展示记录。
bool isPresentedDeliverableEvent(SessionLogEvent event) {
  if (kPresentedDeliverableEventTypes.contains(event.type)) return true;
  if (event is ToolCallEvent && kPresentToolNames.contains(event.name)) {
    return true;
  }
  return false;
}

/// 从单条 `deliverables/presented` 或 `present` 日志事件中提取真实交付物列表。
///
/// 容错兼容以下宿主结构：
/// - `data['items']` / `data['deliverables']` / `data['files']` 列表；
/// - 顶层单个 `{ path, title/label, mimeType/kind, url }` 对象；
/// - `ToolCallEvent(name: 'present')` 的 `arguments` JSON 对象或字符串。
List<ProofItem> extractPresentedDeliverablesFromEvent(SessionLogEvent event) {
  return List<ProofItem>.unmodifiable(
    extractPresentedDeliverableRecordsFromEvent(event).map((e) => e.item),
  );
}

/// Same extraction as [extractPresentedDeliverablesFromEvent], plus the
/// producer-supplied structured entry. The extra fields are only provenance
/// hints for the trusted delivery adapter; they never verify a requirement.
List<({ProofItem item, Map<String, Object?> raw})>
extractPresentedDeliverableRecordsFromEvent(SessionLogEvent event) {
  Map<String, Object?> payload;
  if (kPresentedDeliverableEventTypes.contains(event.type)) {
    payload = event.data;
  } else if (event is ToolCallEvent && kPresentToolNames.contains(event.name)) {
    final Map<String, Object?>? decoded = _decodeArguments(event.arguments);
    if (decoded == null) {
      return const <({ProofItem item, Map<String, Object?> raw})>[];
    }
    payload = decoded;
  } else {
    return const <({ProofItem item, Map<String, Object?> raw})>[];
  }

  final List<Object?> rawEntries = <Object?>[];
  for (final String listKey in const <String>[
    'items',
    'deliverables',
    'files',
    'artifacts',
    'paths',
  ]) {
    final Object? list = payload[listKey];
    if (list is List && list.isNotEmpty) {
      rawEntries.addAll(list);
    }
  }
  if (rawEntries.isEmpty) {
    rawEntries.add(payload);
  }

  final List<({ProofItem item, Map<String, Object?> raw})> extracted = [];
  for (final Object? entry in rawEntries) {
    final raw = _rawEntryMap(entry);
    if (raw == null) continue;
    final ProofItem? item = _parseSingleEntry(raw);
    if (item != null) extracted.add((item: item, raw: raw));
  }
  if (extracted.isEmpty) {
    return const <({ProofItem item, Map<String, Object?> raw})>[];
  }
  final deduped = <({ProofItem item, Map<String, Object?> raw})>[];
  final indexByKey = <String, int>{};
  for (final entry in extracted) {
    final key = _proofItemKey(entry.item);
    final index = indexByKey[key];
    if (index != null) {
      deduped[index] = entry;
    } else {
      indexByKey[key] = deduped.length;
      deduped.add(entry);
    }
  }
  final bounded = deduped.length > kMaxPresentedDeliverables
      ? deduped.sublist(deduped.length - kMaxPresentedDeliverables)
      : deduped;
  return List<({ProofItem item, Map<String, Object?> raw})>.unmodifiable(
    bounded,
  );
}

/// 将全量 `ProofItem` 拆分为「卡片直挂的当轮真交付物（0–4 项）」与「工程明细（可折叠）」。
({List<ProofItem> deliverables, List<ProofItem> engineering})
partitionDeliverablesAndEngineering(List<ProofItem> allProofs) {
  final List<ProofItem> rawDeliverables = <ProofItem>[];
  final List<ProofItem> engineering = <ProofItem>[];
  for (final ProofItem item in allProofs) {
    if (isUserFacingDeliverable(item)) {
      rawDeliverables.add(item);
    } else {
      engineering.add(item);
    }
  }
  return (
    deliverables: trimPresentedDeliverables(rawDeliverables),
    engineering: List<ProofItem>.unmodifiable(engineering),
  );
}

/// 判断单条凭证是否属于直接给用户看的交付成果（文件/截图/链接/发布产物）。
bool isUserFacingDeliverable(ProofItem item) => switch (item.kind) {
  ProofKind.file ||
  ProofKind.screenshot ||
  ProofKind.link ||
  ProofKind.release => true,
  ProofKind.gate || ProofKind.commit || ProofKind.note => false,
};

/// 幂等去重并截断为当轮最新 0–4 项交付物（按路径/值去重，保留最新尾部）。
List<ProofItem> trimPresentedDeliverables(List<ProofItem> items) {
  if (items.isEmpty) return const <ProofItem>[];
  final List<ProofItem> deduped = <ProofItem>[];
  final Map<String, int> indexByKey = <String, int>{};
  for (final ProofItem item in items) {
    final String dedupKey = _proofItemKey(item);
    final int? idx = indexByKey[dedupKey];
    if (idx != null) {
      deduped[idx] = item;
    } else {
      indexByKey[dedupKey] = deduped.length;
      deduped.add(item);
    }
  }
  if (deduped.length > kMaxPresentedDeliverables) {
    return List<ProofItem>.unmodifiable(
      deduped.sublist(deduped.length - kMaxPresentedDeliverables),
    );
  }
  return List<ProofItem>.unmodifiable(deduped);
}

String _proofItemKey(ProofItem item) =>
    '${item.kind.wireValue}|${(item.pathOrUrl ?? item.value).trim()}';

Map<String, Object?>? _rawEntryMap(Object? raw) {
  if (raw is String) {
    final path = raw.trim();
    return path.isEmpty ? null : <String, Object?>{'path': path};
  }
  if (raw is! Map) return null;
  return <String, Object?>{
    for (final MapEntry<Object?, Object?> entry in raw.entries)
      '${entry.key}': entry.value,
  };
}

/// 合并当轮新呈现的交付物到既有凭证列表中，并保留工程类证明不被挤丢。
List<ProofItem> mergePresentedDeliverables(
  List<ProofItem> existing,
  List<ProofItem> newlyPresented,
) {
  if (newlyPresented.isEmpty) return existing;
  return ProofItem.mergeProofItems(existing, newlyPresented);
}

/// 将 `deliverables/presented` 或 `present` 事件抽取出的当轮真交付物幂等落库。
///
/// 返回实际入库的交付物条数（0 表示非有效交付物事件）。
Future<int> persistPresentedDeliverables({
  required WorkerAssignmentStore store,
  required String sessionId,
  required String personaKey,
  required WorkerAssignmentRow? row,
  required SessionLogEvent event,
  required DateTime Function() clock,
  Future<void> Function(String sessionId, int seq)? advanceCursor,
  String? presentationId,
  List<Future<void> Function()>? afterCommit,
}) async {
  final List<ProofItem> presented = extractPresentedDeliverablesFromEvent(
    event,
  );
  if (presented.isEmpty) return 0;

  final DateTime now = clock();
  void notify(WorklineUpdatedEvent update) {
    if (afterCommit == null) {
      PartnerDomainEventBus.shared.emit(update);
    } else {
      afterCommit.add(() async => PartnerDomainEventBus.shared.emit(update));
    }
  }

  if (row != null) {
    await store.updateWorkpadAndProof(
      assignmentId: row.id,
      incomingProof: presented,
    );
    await advanceCursor?.call(sessionId, event.seq);
    notify(
      WorklineUpdatedEvent(
        assignmentId: row.id,
        activity: row.activity,
        stopState: row.stopState,
        occurredAt: now,
      ),
    );
    return presented.length;
  }

  final HostSessionMirrorStore mirrorStore = HostSessionMirrorStore(
    db: store.db,
    clock: clock,
  );
  final HostSessionMirrorRow? mirror = await mirrorStore.mirrorOf(sessionId);
  final HostSessionReportRow? previous = await mirrorStore
      .latestReportForSession(sessionId);
  final List<ProofItem> existing = previous == null
      ? const <ProofItem>[]
      : HostSessionMirrorStore.decodeProofJson(previous.proofJson);
  final List<ProofItem> merged = mergePresentedDeliverables(
    existing,
    presented,
  );
  final bool isDispatchedChild =
      (mirror?.dispatchedParentId?.trim().isNotEmpty ?? false) ||
      (mirror?.hierarchyDepth ?? 0) > 0;
  final MissionReviewState reviewState = isDispatchedChild
      ? MissionReviewState.none
      : (previous != null && previous.state == 'completed'
            ? MissionReviewState.pendingReview
            : (previous == null
                  ? MissionReviewState.none
                  : HostSessionMirrorStore.decodeReviewState(
                      previous.reviewState,
                    )));
  await store.db.transaction(() async {
    await mirrorStore.insertReport(
      callId: presentationId ?? 'presented:$sessionId@${event.seq}',
      sessionId: sessionId,
      rootSessionId: mirror?.rootSessionId,
      parentSessionId: mirror?.dispatchedParentId,
      hierarchyDepth: mirror?.hierarchyDepth ?? 0,
      personaKey: personaKey,
      assignmentId: null,
      state: previous?.state ?? 'progress',
      summary: (previous?.summary ?? '').trim().isNotEmpty
          ? previous!.summary
          : '已产出 ${presented.first.label}',
      expectsReply: false,
      planJson: previous?.planJson,
      nextText: previous?.nextText,
      blocker: previous?.blocker,
      seq: event.seq,
      reportedAt: event.time.toIso8601String(),
      ingestedAt: now.toIso8601String(),
      proof: merged,
      needsReview: true,
      reviewState: reviewState,
      mutedOnBoard: previous?.mutedOnBoard == 1,
      linkedTaskId: previous?.linkedTaskId,
    );
    if (previous != null && previous.seq > event.seq) {
      // 补旧成果时同步更新当前展示行，不改变较新的状态、摘要或验收结果。
      await mirrorStore.updateSessionReportBoardState(
        sessionId: sessionId,
        incomingProof: presented,
      );
    }
    await advanceCursor?.call(sessionId, event.seq);
  });
  notify(
    WorklineUpdatedEvent(
      assignmentId: sessionId,
      activity: mirror?.activity ?? 'working',
      occurredAt: now,
    ),
  );
  return presented.length;
}

ProofItem? _parseSingleEntry(Object? raw) {
  if (raw is String) {
    final String path = raw.trim();
    if (path.isEmpty) return null;
    final ProofKind kind = _inferKindFromPathOrMime(path, null);
    final String name = _basenameOf(path);
    return ProofItem(
      kind: kind,
      label: kind == ProofKind.screenshot ? '成果图' : '成果文件',
      value: name,
      pathOrUrl: path,
    );
  }
  if (raw is! Map) return null;
  final String? pathOrUrl = _firstNonEmpty(<Object?>[
    raw['path'],
    raw['filePath'],
    raw['file_path'],
    raw['pathOrUrl'],
    raw['path_or_url'],
    raw['url'],
    raw['uri'],
  ]);
  final String? mime = _firstNonEmpty(<Object?>[
    raw['mimeType'],
    raw['mime_type'],
    raw['mime'],
    raw['contentType'],
  ]);
  final String? rawTitle = _firstNonEmpty(<Object?>[
    raw['title'],
    raw['displayName'],
    raw['display_name'],
    raw['name'],
    raw['label'],
    raw['caption'],
  ]);
  final String? rawValue = _firstNonEmpty(<Object?>[
    raw['value'],
    rawTitle,
    if (pathOrUrl != null) _basenameOf(pathOrUrl),
  ]);
  if (pathOrUrl == null && rawValue == null) return null;

  final ProofKind kind =
      ProofKind.tryParse(raw['kind']) ??
      _inferKindFromPathOrMime(pathOrUrl ?? rawValue ?? '', mime);
  final String label =
      rawTitle ??
      switch (kind) {
        ProofKind.screenshot => '界面截图',
        ProofKind.link => '预览链接',
        ProofKind.release => '发布产物',
        _ => '交付文件',
      };
  final String value = rawValue ?? _basenameOf(pathOrUrl!);
  return ProofItem(
    kind: kind,
    label: label,
    value: value,
    pathOrUrl: pathOrUrl,
  );
}

ProofKind _inferKindFromPathOrMime(String pathOrUrl, String? mime) {
  final String lowerMime = (mime ?? '').toLowerCase();
  if (lowerMime.startsWith('image/')) return ProofKind.screenshot;
  final String lower = pathOrUrl.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return ProofKind.link;
  }
  for (final String ext in const <String>[
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
    '.bmp',
  ]) {
    if (lower.endsWith(ext)) return ProofKind.screenshot;
  }
  if (lower.endsWith('.apk')) return ProofKind.release;
  return ProofKind.file;
}

String _basenameOf(String pathOrUrl) {
  final String cleaned = pathOrUrl.trim().replaceAll('\\', '/');
  final int slash = cleaned.lastIndexOf('/');
  if (slash >= 0 && slash < cleaned.length - 1) {
    return cleaned.substring(slash + 1);
  }
  return cleaned;
}

String? _firstNonEmpty(List<Object?> candidates) {
  for (final Object? c in candidates) {
    if (c is String && c.trim().isNotEmpty) return c.trim();
  }
  return null;
}

Map<String, Object?>? _decodeArguments(Object? raw) {
  if (raw is Map<String, Object?>) return raw;
  if (raw is Map) {
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> e in raw.entries)
        if (e.key is String) e.key! as String: e.value,
    };
  }
  if (raw is String && raw.trim().isNotEmpty) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) return _decodeArguments(decoded);
    } on FormatException {
      return null;
    }
  }
  return null;
}
