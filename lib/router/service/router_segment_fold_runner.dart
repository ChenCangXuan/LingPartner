/// Router 分段折叠与审计落盘协作者。
///
/// 负责轮尾安全阀判定、重复 digest 去重、旁路 sink 转发与进程级单写者审计落盘队列。
library;

import 'dart:async';
import 'dart:io';

import '../../core/logging/app_logger.dart';
import '../../core/partner/persona_keys.dart';
import '../archive.dart';
import '../fold_audit_writer.dart';
import '../model_client.dart';
import '../segment_digest.dart';
import '../segment_selector.dart';
import '../session_rotation.dart';
import '../session_window.dart';
import 'router_turn_models.dart';

/// 调用底层 [SegmentDigest.fold] 的回调签名。
typedef SegmentFoldInvoker =
    Future<FoldResult> Function(
      SegmentDigest digest,
      SessionWindow window,
      SegmentSpan span,
    );

/// 分段折叠与折叠审计写回执行器。
class RouterSegmentFoldRunner {
  RouterSegmentFoldRunner({
    required this.segmentDigest,
    required this.sessionWindow,
    required this.foldAuditSink,
    required this.foldAuditDir,
    required this.generationProvider,
    required this.invokeFold,
  });

  final SegmentDigest? segmentDigest;
  final SessionWindow? sessionWindow;
  final FoldAuditSink? foldAuditSink;
  final String? foldAuditDir;
  final GenerationState Function() generationProvider;
  final SegmentFoldInvoker invokeFold;

  // ---- 折叠审计的进程级共享状态 ----

  static final Expando<int> _foldAuditPersistedByDigest = Expando<int>(
    'foldAuditPersisted',
  );

  static final Expando<int> _foldAuditEnqueuedByDigest = Expando<int>(
    'foldAuditEnqueued',
  );

  static final Expando<int> _foldAuditSinkCursorByDigest = Expando<int>(
    'foldAuditSinkCursor',
  );

  static final List<_FoldAuditPendingBatch> _foldAuditPending =
      <_FoldAuditPendingBatch>[];

  static final Map<String, FoldAuditWriter> _foldAuditWriters =
      <String, FoldAuditWriter>{};

  static Future<void> _foldAuditFlushTail = Future<void>.value();

  String? _unavailableReason;
  String _personaKey = PartnerPersonaKeys.dafeiyu;

  /// 本轮没折成的稳定原因码。
  String? get unavailableReason => _unavailableReason;

  /// 每轮入口复位当前轮人格键与折叠不可用原因。
  void resetForTurn(String personaKey) {
    _personaKey = personaKey;
    _unavailableReason = null;
  }

  /// 推动一次分段折叠，并在折叠后将新增审计记录转发与落盘。
  Future<FoldResult?> runSegmentFold({
    bool enforceSafetyValve = false,
    ModelUsage? occupancy,
    int? occupiedTokens,
    ArchivePolicy? archivePolicy,
    int? contextWindow,
  }) async {
    final SegmentDigest? digest = segmentDigest;
    if (digest == null) {
      _unavailableReason = 'no-segment-digest';
      return null;
    }
    final SessionWindow? window = sessionWindow;
    if (window == null) {
      _unavailableReason = 'no-session-window';
      return null;
    }
    FoldResult? result;
    try {
      final SegmentSpan? span = const SegmentSelector().pick(window);
      if (span == null) {
        _unavailableReason = 'no-fold-span';
        return null;
      }
      if (enforceSafetyValve &&
          !_foldSafetyValvePassed(
            window: window,
            span: span,
            occupancy: occupancy,
            occupiedTokens: occupiedTokens,
            archivePolicy: archivePolicy,
            contextWindow: contextWindow,
          )) {
        _unavailableReason = 'below-fold-threshold';
        AppLogger.instance.w(
          'fold-below-threshold span=${span.startSeq}-${span.endSeq}',
          tag: LogTag.router,
        );
        return null;
      }
      result = await invokeFold(digest, window, span);
      AppLogger.instance.i(
        '分段折叠 folded=${result.folded} span=${result.startSeq}-${result.endSeq} '
        'shadowed=${result.shadowedTokenCount} '
        'refusal=${result.refusalCode ?? 'none'}',
        tag: LogTag.router,
      );
      final int duplicates = _dedupeDuplicateDigests(window);
      if (duplicates > 0) {
        AppLogger.instance.w(
          'fold-dedup removed=$duplicates '
          'span=${result.startSeq}-${result.endSeq}',
          tag: LogTag.router,
        );
      }
    } catch (error) {
      _unavailableReason = 'fold-threw';
      AppLogger.instance.w(
        'fold-threw type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    // 审计搬移保持在 fold try 之外：fold 成败只看 fold，写盘失败只记 WARN。
    await _persistFoldAudit(digest);
    return result;
  }

  /// 轮尾折叠安全阀判据（真实样本看阈值占比；估算样本看覆盖条数与正文字符下限）。
  bool _foldSafetyValvePassed({
    required SessionWindow window,
    required SegmentSpan span,
    required ModelUsage? occupancy,
    required int? occupiedTokens,
    required ArchivePolicy? archivePolicy,
    required int? contextWindow,
  }) {
    if (occupancy?.isRealSample == true) {
      final int? tokens = occupiedTokens;
      final ArchivePolicy? policy = archivePolicy;
      final int? limit = contextWindow;
      if (tokens == null || policy == null || limit == null) return false;
      return tokens >= (limit * policy.thresholdRatio).round();
    }
    int covered = 0;
    int chars = 0;
    for (final SessionEntry entry in window.entries) {
      if (entry.seq < span.startSeq) continue;
      if (entry.seq > span.endSeq) continue;
      covered += 1;
      chars += entry.text.length;
    }
    return covered >= 3 && chars >= kFoldEstimatedMinChars;
  }

  /// 把窗口里同一个 block 的重复 digest 删掉，只留第一条。
  int _dedupeDuplicateDigests(SessionWindow window) {
    final List<SessionEntry> entries = window.entries;
    final Set<String> seen = <String>{};
    final List<int> duplicates = <int>[];
    for (int index = 0; index < entries.length; index++) {
      final SessionEntry entry = entries[index];
      if (entry.kind != SessionEntryKind.digest) continue;
      final List<int>? lineage = entry.lineage;
      if (lineage == null || lineage.isEmpty) continue;
      final String signature = '${lineage.first}-${lineage.last}';
      if (!seen.add(signature)) duplicates.add(index);
    }
    for (final int index in duplicates.reversed) {
      entries.removeAt(index);
    }
    return duplicates.length;
  }

  /// 将新增的审计记录转发给旁路 sink，并在配置了落盘目录时入队串行落盘。
  Future<void> _persistFoldAudit(SegmentDigest digest) async {
    final List<FoldAuditRecord> trail = digest.auditTrail;

    final FoldAuditSink? sink = foldAuditSink;
    final int sinkCursor = _foldAuditSinkCursorByDigest[digest] ?? 0;
    if (sink != null && trail.length > sinkCursor) {
      final List<FoldAuditRecord> fresh = trail.sublist(
        sinkCursor,
        trail.length,
      );
      _foldAuditSinkCursorByDigest[digest] = trail.length;
      for (final FoldAuditRecord record in fresh) {
        try {
          sink(record);
        } catch (error) {
          AppLogger.instance.w(
            'fold-audit-sink-failed type=${error.runtimeType}',
            tag: LogTag.router,
          );
        }
      }
    }

    final String? root = foldAuditDir;
    if (root == null) {
      _foldAuditPersistedByDigest[digest] = trail.length;
      _foldAuditEnqueuedByDigest[digest] = trail.length;
      return;
    }

    final int enqueued = _foldAuditEnqueuedByDigest[digest] ?? 0;
    if (trail.length > enqueued) {
      final List<FoldAuditRecord> fresh = trail.sublist(enqueued, trail.length);
      _foldAuditEnqueuedByDigest[digest] = trail.length;
      _foldAuditPending.add(
        _FoldAuditPendingBatch(
          digest: digest,
          root: root,
          generation: generationProvider().generationLabel,
          persona: _personaKey,
          records: fresh,
        ),
      );
    }

    await flushFoldAuditQueue();
  }

  /// 依次把待写批次落盘（全进程串行，不抛异常，失败留在队首待重试）。
  Future<void> flushFoldAuditQueue() {
    if (_foldAuditPending.isEmpty) return Future<void>.value();
    final Completer<void> done = Completer<void>();
    _foldAuditFlushTail = _foldAuditFlushTail.then<void>((_) async {
      try {
        await _drainFoldAuditQueue();
        done.complete();
      } catch (error, stackTrace) {
        done.completeError(error, stackTrace);
      }
    });
    return done.future;
  }

  Future<void> _drainFoldAuditQueue() async {
    while (_foldAuditPending.isNotEmpty) {
      final _FoldAuditPendingBatch batch = _foldAuditPending.first;
      final String persona;
      final String generation;
      try {
        persona = _auditPathSegment(batch.persona, 'personaKey');
        generation = _auditPathSegment(batch.generation, 'generation');
      } on ArgumentError {
        _foldAuditPending.removeAt(0);
        AppLogger.instance.w(
          'fold-audit-batch-dropped reason=bad-persona '
          'dropped=${batch.records.length}',
          tag: LogTag.router,
        );
        continue;
      }
      final List<FoldAuditRecord> remaining = batch.records.sublist(
        batch.written,
      );
      if (remaining.isEmpty) {
        _foldAuditPending.removeAt(0);
        continue;
      }
      final FoldAuditWriter writer = writerFor(batch.root, persona);
      final int confirmed;
      try {
        confirmed = await writer.appendAll(generation, remaining);
      } on FoldAuditAppendFailure catch (failure) {
        batch.written += failure.written;
        _foldAuditPersistedByDigest[batch.digest] =
            (_foldAuditPersistedByDigest[batch.digest] ?? 0) + failure.written;
        AppLogger.instance.w(
          'fold-audit-persist-failed type=${failure.cause.runtimeType} '
          'written=${batch.written}/${batch.records.length}',
          tag: LogTag.router,
        );
        return;
      } catch (error) {
        AppLogger.instance.w(
          'fold-audit-persist-failed type=${error.runtimeType}',
          tag: LogTag.router,
        );
        return;
      }
      batch.written += confirmed;
      _foldAuditPersistedByDigest[batch.digest] =
          (_foldAuditPersistedByDigest[batch.digest] ?? 0) + confirmed;
      _foldAuditPending.removeAt(0);
    }
  }

  /// 取（或首次创建）某个 persona 的审计写入器。
  FoldAuditWriter writerFor(String root, String persona) {
    final String sep = Platform.pathSeparator;
    return foldAuditWriterFor('$root$sep$persona${sep}fold_audit');
  }

  /// 解析并缓存某个 `fold_audit` 目录的写入器（全进程共享）。
  static FoldAuditWriter foldAuditWriterFor(String dir) {
    final String key = Directory(dir).absolute.uri.normalizePath().toFilePath();
    return _foldAuditWriters.putIfAbsent(
      key,
      () => FoldAuditWriter(root: key),
    );
  }

  /// 仅供测试：某条 digest 的 trail 里确认写成功的条数。
  static int debugFoldAuditPersistedCountFor(SegmentDigest digest) =>
      _foldAuditPersistedByDigest[digest] ?? 0;

  /// 仅供测试：清空进程级 writer 缓存与待写队列。
  static void debugResetFoldAuditSharedState() {
    _foldAuditWriters.clear();
    _foldAuditPending.clear();
    _foldAuditFlushTail = Future<void>.value();
  }

  static String _auditPathSegment(String value, String name) {
    if (value.isEmpty ||
        value == '.' ||
        value.contains('..') ||
        value.contains('/') ||
        value.contains(Platform.pathSeparator)) {
      throw ArgumentError('$name 不能作为路径段：$value');
    }
    return value;
  }
}

/// 一批待落盘的审计记录（绑定产生时的代际与 persona）。
class _FoldAuditPendingBatch {
  _FoldAuditPendingBatch({
    required this.digest,
    required this.root,
    required this.generation,
    required this.persona,
    required this.records,
  });

  final SegmentDigest digest;
  final String root;
  final String generation;
  final String persona;
  final List<FoldAuditRecord> records;
  int written = 0;
}
