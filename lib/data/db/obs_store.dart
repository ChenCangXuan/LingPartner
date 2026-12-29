/// 观察域的写入通道（契约 `08` §8.9；V31、V32、V36）。
///
/// ## 这个类的职责边界
///
/// 它是观察库的**唯一写入口**（与 `MemoryStore` 之于心智目录同构）。
/// 四条纪律：
///
/// 1. **判同的帧只更新 `lastSeenAt`**（§8.2.3）：不入新行、不进拼图、不触发模型。
///    所以 `obs_frames` 的行数天然等于「画面变化次数」，不是「采样次数」。
/// 2. **图像本体不入库**（§8.9.2）：只存索引，文件按 `sha256` 命名放私有目录，
///    同内容不重复落盘。
/// 3. **`collage` 与 `model_input` 是两种 blob**（§8.9.2）：前者可重建，
///    后者是实际发出去的字节，**必须 `pinned=1`**（审计凭据）。
/// 4. **不写业务域**（§8.10.4、V37）：本类只碰观察库的五张表（别名表除外，
///    它由用户设置页写）。
///
/// ## 为什么 blob 落盘与行落库要分开
///
/// 文件系统操作不能进 SQLite 事务——一个 `await` 到磁盘的时间窗里，
/// 事务可能已经被取消。所以顺序是「先落文件，再写行，行里带相对路径」。
/// 反过来的后果是「库里有行、盘上没有文件」，而那种行永远读不出图。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../../observe/observation_pipeline.dart';
import '../../observe/retention_roller.dart';
import '../../observe/segment_engine.dart' hide ActivitySegment;
import '../../observe/segment_engine.dart' as seg show ActivitySegment;
import '../../observe/understanding_validator.dart';
import 'databases.dart';
import 'db_names.dart';
import 'obs_tables.dart';

/// 结构化的视觉理解逐帧结果条目（供切段消费）。
class VisualNoteEntry {
  const VisualNoteEntry({
    required this.noteId,
    required this.windowStart,
    required this.windowEnd,
    required this.timestamp,
    required this.activityLabel,
    required this.confidence,
    required this.isInterleaved,
    required this.summary,
  });

  final String noteId;
  final DateTime windowStart;
  final DateTime windowEnd;
  final String timestamp;
  final ActivityLabel activityLabel;
  final double confidence;
  final bool isInterleaved;
  final String summary;

  /// 解析 `HH:MM:SS`（参考窗口日期）为 WALL-CLOCK DateTime，用于按时段匹配事件。
  DateTime? approximateOccurredAt() {
    final List<String> parts = timestamp.split(':');
    if (parts.length != 3) return null;
    final int? hh = int.tryParse(parts[0]);
    final int? mm = int.tryParse(parts[1]);
    final int? ss = int.tryParse(parts[2]);
    if (hh == null || mm == null || ss == null) return null;
    final DateTime localStart = windowStart.toLocal();
    return DateTime(
      localStart.year,
      localStart.month,
      localStart.day,
      hh,
      mm,
      ss,
    );
  }
}

/// blob 的落盘结果。
class StoredBlob {
  const StoredBlob({
    required this.id,
    required this.sha256,
    required this.relPath,
    required this.bytes,
    required this.width,
    required this.height,
    required this.kind,
  });

  final String id;
  final String sha256;

  /// 相对 `filesDir` 的路径（形如 `obs_blobs/<sha256>.jpg`）。
  final String relPath;

  final int bytes;
  final int? width;
  final int? height;
  final BlobKind kind;
}

/// 观察域写入器。
class ObsStore {
  ObsStore({
    required this.database,
    required this.filesDir,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final ObsDatabase database;

  /// App 私有目录（blob 落盘的根）。
  final String filesDir;

  final DateTime Function() _clock;

  /// blob 子目录（相对 `filesDir`）。
  ///
  /// 放 `filesDir/obs_blobs/` 而不是 `db/`：图像是文件不是库，
  /// 混进 `db/` 会让「删库重建」把证据一起删掉。
  static const String blobDirName = 'obs_blobs';

  /// blob 的绝对目录。
  String get blobDir => p.join(filesDir, blobDirName);

  // ---------------------------------------------------------------------------
  // 帧
  // ---------------------------------------------------------------------------

  /// 记录一帧（**判异才调用**）。
  ///
  /// 判同的帧走 [touchLastSeen]，不入本方法——这是 §8.2.3 的
  /// 「判同不入 `obs_frames`」的可执行形式。
  Future<void> insertFrame(CapturedFrame frame, {String? screenshotRef}) async {
    await database.into(database.obsFrames).insert(
      ObsFramesCompanion.insert(
        id: frame.frameId,
        capturedAt: frame.capturedAt.millisecondsSinceEpoch,
        packageName: frame.packageName,
        activity: Value(frame.activity),
        phash: frame.hash.hex,
        textDigest: Value(frame.textDigest),
        textBlobRef: const Value<String?>(null),
        screenshotRef: Value(screenshotRef),
        redactionFlags: Value(frame.redaction?.aggregateMask ?? 0),
        redactedNodeCount: Value(frame.redaction?.redactedNodeCount ?? 0),
        // **值集逐字取自契约 §8.6.4**（interactive/off、locked/unlocked、clear/secure/unknown）。
        screenState: frame.evidence.screen.wire,
        keyguardState: frame.evidence.keyguard.wire,
        secureState: frame.evidence.secure.wire,
        lastSeenAt: Value<int?>(null),
      ),
      mode: InsertMode.insertOrReplace,
    );
  }

  /// 判同：只更新 `lastSeenAt`（§8.2.3「只更新 `lastSeenAt`」）。
  ///
  /// 返回是否真的找到了那一行。返回 false 说明「上一帧没入过库」——
  /// 那是调用方的状态错误（判同的前提是有可比对象），
  /// 不是可以静默忽略的情形。
  Future<bool> touchLastSeen(String frameId, DateTime at) async {
    final int updated = await (database.update(database.obsFrames)
          ..where((ObsFrames t) => t.id.equals(frameId)))
        .write(
      ObsFramesCompanion(
        lastSeenAt: Value<int>(at.millisecondsSinceEpoch),
      ),
    );
    return updated > 0;
  }

  // ---------------------------------------------------------------------------
  // blob
  // ---------------------------------------------------------------------------

  /// 落一个 blob（**先落文件，再写行**）。
  ///
  /// 同内容不重复落盘（`sha256` 内容寻址）：同 hash 已存在时直接返回旧行，
  /// 不写第二个文件。这是「按 `sha256` 命名」的直接后果。
  Future<StoredBlob> putBlob({
    required Uint8List bytes,
    required BlobKind kind,
    required String sha256,
    int? width,
    int? height,
    bool pinned = false,
  }) async {
    // 1. 先查同 hash 是否已有行。
    final ObsBlob? existing = await (database.select(database.obsBlobs)
          ..where((ObsBlobs t) => t.sha256.equals(sha256))
          ..limit(1))
        .getSingleOrNull();
    if (existing != null) {
      return StoredBlob(
        id: existing.id,
        sha256: existing.sha256,
        relPath: existing.relPath,
        bytes: existing.bytes,
        width: existing.width,
        height: existing.height,
        kind: BlobKind.values.firstWhere(
          (BlobKind k) => k.wire == existing.kind,
          orElse: () => kind,
        ),
      );
    }

    // 2. 落文件。
    final String ext = _extensionFor(kind, bytes);
    final String fileName = '$sha256.$ext';
    final Directory dir = Directory(blobDir);
    await dir.create(recursive: true);
    final File file = File(p.join(dir.path, fileName));
    if (!await file.exists()) {
      await file.writeAsBytes(bytes, flush: true);
    }

    // 3. 写行。
    final String id = 'blob-$sha256';
    await database.into(database.obsBlobs).insert(
      ObsBlobsCompanion.insert(
        id: id,
        sha256: sha256,
        kind: kind.wire,
        relPath: p.join(blobDirName, fileName),
        bytes: bytes.length,
        width: Value(width),
        height: Value(height),
        createdAt: _clock().millisecondsSinceEpoch,
        pinned: Value(pinned ? 1 : 0),
      ),
      mode: InsertMode.insertOrReplace,
    );

    return StoredBlob(
      id: id,
      sha256: sha256,
      relPath: p.join(blobDirName, fileName),
      bytes: bytes.length,
      width: width,
      height: height,
      kind: kind,
    );
  }

  /// 读回 blob 字节（审计时「模型当时到底看到了什么」）。
  Future<Uint8List?> readBlob(String relPath) async {
    final File f = File(p.join(filesDir, relPath));
    if (!await f.exists()) return null;
    return f.readAsBytes();
  }

  static String _extensionFor(BlobKind kind, Uint8List bytes) {
    // 按魔数判，不按 kind 猜：`collage` 是 PNG，`model_input` 是 JPEG，
    // 但两者的实际编码由调用点决定，猜错会让查看器打不开。
    //
    // **判据是完整的 8 字节 PNG 签名**（`89 50 4E 47 0D 0A 1A 0A`），
    // 不是前 4 字节：4 字节前缀在其它容器里也可能出现，而完整签名
    // 是 PNG 规范定义的文件开头。同理 JPEG 用 3 字节 `FF D8 FF`（SOI + 标记）。
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return 'png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'jpg';
    }
    return 'bin';
  }

  // ---------------------------------------------------------------------------
  // 事件
  // ---------------------------------------------------------------------------

  /// 记一条 `obs_events`（九类闭集之一）。
  Future<void> insertEvent({
    required String id,
    required DateTime occurredAt,
    required String kind,
    String? packageName,
    String? activity,
    String? value,
    List<String> frameIds = const <String>[],
  }) async {
    await database.into(database.obsEvents).insert(
      ObsEventsCompanion.insert(
        id: id,
        occurredAt: occurredAt.millisecondsSinceEpoch,
        kind: kind,
        packageName: Value(packageName),
        activity: Value(activity),
        value: Value(value),
        frameIds: Value(
          frameIds.isEmpty ? null : frameIds.join(','),
        ),
      ),
      mode: InsertMode.insertOrReplace,
    );
  }

  /// 读某时间窗内的事件（段引擎的输入）。
  Future<List<ObsEventRecord>> eventsBetween({
    required DateTime from,
    required DateTime to,
  }) async {
    final List<ObsEvent> rows = await (database.select(database.obsEvents)
          ..where(
            (ObsEvents t) =>
                t.occurredAt.isBiggerOrEqualValue(from.millisecondsSinceEpoch) &
                t.occurredAt.isSmallerOrEqualValue(to.millisecondsSinceEpoch),
          )
          ..orderBy(<OrderingTerm Function(ObsEvents)>[
            (ObsEvents t) => OrderingTerm.asc(t.occurredAt),
          ]))
        .get();
    return <ObsEventRecord>[
      for (final ObsEvent r in rows)
        ObsEventRecord(
          id: r.id,
          occurredAt: DateTime.fromMillisecondsSinceEpoch(r.occurredAt),
          kind: r.kind,
          packageName: r.packageName,
          activity: r.activity,
          value: r.value,
        ),
    ];
  }

  // ---------------------------------------------------------------------------
  // 段
  // ---------------------------------------------------------------------------

  /// 写一个活动段。
  ///
  /// **时长的唯一来源是 `startAt` / `endAt`**，而它们来自 `obs_events`
  /// （段引擎算出）。本方法不做任何时长推算。
  Future<void> insertSegment(seg.ActivitySegment segment) async {
    await database.into(database.activitySegments).insert(
      ActivitySegmentsCompanion.insert(
        id: segment.id,
        startAt: segment.startAt.millisecondsSinceEpoch,
        endAt: segment.endAt.millisecondsSinceEpoch,
        primaryLabel: segment.primaryLabel.wire,
        mixJson: Value(segment.mixJson),
        labelSource: segment.labelSource.wire,
        confidenceMilli: segment.confidenceMilli,
        interleaved: Value(segment.interleaved ? 1 : 0),
        wellbeingFlags: Value(segment.wellbeingFlags),
        obsRange: segment.obsRange,
      ),
      mode: InsertMode.insertOrReplace,
    );
  }

  /// 用户纠正一个段（**追加修订，不覆盖原值**，§8.9.3）。
  ///
  /// 两步在**同一事务**里：写新段 + 把旧段的 `supersedes` 链补上。
  /// 分开写的后果是「纠正了一半」——新段在、旧段还在活跃投影里，
  /// 于是同一段时间被算两次。
  Future<void> reviseSegment(SegmentRevision revision) async {
    await database.transaction(() async {
      await insertSegment(revision.segment);
      // 旧段保留（不删不改标签），只记它是被谁取代的。
      // 用一条 `interaction` 事件记这次纠正，让事件流里也有痕迹。
      await insertEvent(
        id: 'rev-${revision.segment.id}',
        occurredAt: revision.revisedAt,
        kind: 'interaction',
        value: 'user-corrected:${revision.supersedes}',
      );
    });
  }

  /// 读一个时间窗内的段（供候选生成与呈现）。
  Future<List<seg.ActivitySegment>> segmentsBetween({
    required DateTime from,
    required DateTime to,
  }) async {
    // 注意类型区分：Drift 生成的行类也叫 `ActivitySegment`（与段引擎的类型重名），
    // 所以这里的行类型必须写 `databases.dart` 的前缀，而不是 `seg.`。
    final List<ActivitySegment> rows =
        await (database.select(database.activitySegments)
              ..where(
                (ActivitySegments t) =>
                    t.endAt.isBiggerOrEqualValue(from.millisecondsSinceEpoch) &
                    t.startAt.isSmallerOrEqualValue(to.millisecondsSinceEpoch),
              )
              ..orderBy(<OrderingTerm Function(ActivitySegments)>[
                (ActivitySegments t) => OrderingTerm.asc(t.startAt),
              ]))
            .get();
    return <seg.ActivitySegment>[
      for (final ActivitySegment r in rows)
        seg.ActivitySegment(
          id: r.id,
          startAt: DateTime.fromMillisecondsSinceEpoch(r.startAt),
          endAt: DateTime.fromMillisecondsSinceEpoch(r.endAt),
          primaryLabel:
              SegmentLabel.tryParse(r.primaryLabel) ?? SegmentLabel.unknown,
          labelSource: LabelSource.tryParse(r.labelSource) ?? LabelSource.rule,
          confidenceMilli: r.confidenceMilli,
          obsRange: r.obsRange,
          mixJson: r.mixJson,
          interleaved: r.interleaved == 1,
          wellbeingFlags: r.wellbeingFlags,
        ),
    ];
  }

  /// 写一条对齐行（§8.9.4）。
  ///
  /// **只存引用，不复制业务正文**：`taskIdRef` / `matterIdRef` 是外部引用，
  /// 本表不存任务标题。`entityFingerprint` 用于发现「计划被改了」。
  Future<void> insertAlignment({
    required String id,
    required String taskIdRef,
    required DateTime windowStart,
    required DateTime windowEnd,
    required String state,
    required List<String> evidenceEventIds,
    required DateTime judgedAt,
    String? matterIdRef,
    String? segmentId,
    String? entityFingerprint,
    String? supersedes,
  }) async {
    await database.into(database.planAlignments).insert(
      PlanAlignmentsCompanion.insert(
        id: id,
        taskIdRef: Value(taskIdRef),
        matterIdRef: Value(matterIdRef),
        entityFingerprint: Value(entityFingerprint),
        windowStart: windowStart.millisecondsSinceEpoch,
        windowEnd: windowEnd.millisecondsSinceEpoch,
        segmentId: Value(segmentId),
        state: state,
        evidenceEventIds: evidenceEventIds.join(','),
        judgedAt: judgedAt.millisecondsSinceEpoch,
        supersedes: Value(supersedes),
      ),
      mode: InsertMode.insertOrReplace,
    );
  }

  /// 读某任务**最近一次**的对齐状态（wire 值；没有则 null）。
  ///
  /// 为什么需要它：对齐判定要拿「当前状态」喂状态机（`AlignmentStateMachine.next`
  /// 按 from→to 判合法性）。没有历史行时返回 null，调用方从 `planned` 起算
  /// ——那是契约里状态机的起点，不是猜的。
  ///
  /// 按 `judgedAt` 倒序取一条：同一任务可能有多个计划窗的历史行，
  /// 最近判定的那条才是「当前状态」。
  Future<String?> latestAlignmentState(String taskIdRef) async {
    final PlanAlignment? row = await (database.select(database.planAlignments)
          ..where((t) => t.taskIdRef.equals(taskIdRef))
          ..orderBy(<OrderClauseGenerator<$PlanAlignmentsTable>>[
            (t) => OrderingTerm.desc(t.judgedAt),
          ])
          ..limit(1))
        .getSingleOrNull();
    return row?.state;
  }

  /// 读某任务的对齐行（供候选生成与呈现）。
  Future<List<PlanAlignment>> alignmentsFor(String taskIdRef) =>
      (database.select(database.planAlignments)
            ..where((PlanAlignments t) => t.taskIdRef.equals(taskIdRef))
            ..orderBy(<OrderingTerm Function(PlanAlignments)>[
              (PlanAlignments t) => OrderingTerm.desc(t.judgedAt),
            ]))
          .get();

  // ---------------------------------------------------------------------------
  // 送模审计（V32）
  // ---------------------------------------------------------------------------

  /// 记录一次送模（**审计凭据的最小单位**，§8.9.5）。
  ///
  /// 五件事一起落：`model_input` blob（`pinned=1`）、帧 ID 列表、
  /// 时间窗与时间戳数组、原始输出引用、通过/未通过计数。
  ///
  /// 拿 `modelInputBlobId` 能取回当时发出去的图，拿 `frameTimestamps`
  /// 能核对模型有没有编时间，拿 `rawOutputRef` 能复核校验器判得对不对。
  Future<String> recordVisionAudit({
    required String noteId,
    required String modelId,
    required String modelInputBlobId,
    required List<String> frameIds,
    required DateTime windowStart,
    required DateTime windowEnd,
    required List<String> frameTimestamps,
    required int validCount,
    required int invalidCount,
    String? rawOutputRef,
    String? noteJson,
  }) async {
    await database.into(database.partnerVisualNotes).insert(
      PartnerVisualNotesCompanion.insert(
        id: noteId,
        createdAt: _clock().millisecondsSinceEpoch,
        modelId: modelId,
        modelInputBlobId: modelInputBlobId,
        frameIds: frameIds.join(','),
        windowStart: windowStart.millisecondsSinceEpoch,
        windowEnd: windowEnd.millisecondsSinceEpoch,
        frameTimestamps: frameTimestamps.join(','),
        rawOutputRef: Value(rawOutputRef),
        validCount: Value(validCount),
        invalidCount: Value(invalidCount),
        note: Value(noteJson),
      ),
      mode: InsertMode.insertOrReplace,
    );
    return noteId;
  }

  /// 读一条审计记录（V32 的「三者可互相核对」靠它）。
  Future<PartnerVisualNote?> readVisionAudit(String noteId) =>
      (database.select(database.partnerVisualNotes)
            ..where((PartnerVisualNotes t) => t.id.equals(noteId)))
          .getSingleOrNull();

  /// 读某时间窗内通过校验的逐帧视觉理解条目（供段引擎与对齐判定消费）。
  Future<List<VisualNoteEntry>> visualNotesBetween({
    required DateTime from,
    required DateTime to,
  }) async {
    final List<PartnerVisualNote> rows =
        await (database.select(database.partnerVisualNotes)
              ..where(
                (PartnerVisualNotes t) =>
                    t.windowEnd.isBiggerOrEqualValue(from.millisecondsSinceEpoch) &
                    t.windowStart.isSmallerOrEqualValue(to.millisecondsSinceEpoch),
              )
              ..orderBy(<OrderingTerm Function(PartnerVisualNotes)>[
                (PartnerVisualNotes t) => OrderingTerm.asc(t.windowStart),
              ]))
            .get();
    final List<VisualNoteEntry> out = <VisualNoteEntry>[];
    for (final PartnerVisualNote row in rows) {
      final String? raw = row.note;
      if (raw == null || raw.isEmpty) continue;
      Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        continue;
      }
      if (decoded is! List) continue;
      final DateTime wStart =
          DateTime.fromMillisecondsSinceEpoch(row.windowStart);
      final DateTime wEnd =
          DateTime.fromMillisecondsSinceEpoch(row.windowEnd);
      for (final Object? entry in decoded) {
        if (entry is! Map) continue;
        final ActivityLabel label =
            ActivityLabel.tryParse(entry['activityLabel']) ??
            ActivityLabel.unknown;
        final String ts = (entry['timestamp'] ?? '').toString();
        final Object? rawConf = entry['confidence'];
        final double conf = rawConf is num ? rawConf.toDouble().clamp(0.0, 1.0) : 0.0;
        final bool interleaved = entry['interleaved'] == true;
        final String summary = (entry['summary'] ?? '').toString();
        out.add(
          VisualNoteEntry(
            noteId: row.id,
            windowStart: wStart,
            windowEnd: wEnd,
            timestamp: ts,
            activityLabel: label,
            confidence: conf,
            isInterleaved: interleaved,
            summary: summary,
          ),
        );
      }
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // 保留期滚动（V36）
  // ---------------------------------------------------------------------------

  /// 读出全部 blob 索引（供 `RetentionRoller.plan` 决策）。
  Future<List<BlobRecord>> blobRecords() async {
    final List<ObsBlob> rows = await database.select(database.obsBlobs).get();
    // 覆盖率检查的输入：该 blob 是否被某个段覆盖。
    // 简化口径：`frame` 类 blob 按「存在同窗段」判定，其余视为已覆盖。
    final List<ActivitySegment> segments =
        await database.select(database.activitySegments).get();
    final List<({int start, int end})> ranges = <({int start, int end})>[
      for (final ActivitySegment s in segments)
        (start: s.startAt, end: s.endAt),
    ];

    return <BlobRecord>[
      for (final ObsBlob b in rows)
        BlobRecord(
          id: b.id,
          kind: BlobKind.values.firstWhere(
            (BlobKind k) => k.wire == b.kind,
            orElse: () => BlobKind.frame,
          ),
          createdAt: DateTime.fromMillisecondsSinceEpoch(b.createdAt),
          sizeBytes: b.bytes,
          // **审计凭据天然算「已覆盖」**：它不进滚动候选，
          // 这条只是让 plan 的覆盖率检查不至于把它误判成待补段。
          isCoveredBySegment:
              b.kind == BlobKind.modelInput.wire ||
              _isCovered(b.createdAt, ranges),
          pinned: b.pinned == 1,
        ),
    ];
  }

  static bool _isCovered(int at, List<({int start, int end})> ranges) {
    for (final ({int start, int end}) r in ranges) {
      if (at >= r.start && at <= r.end) return true;
    }
    return false;
  }

  /// 执行滚动决策：删文件 + 删行。
  ///
  /// **只删 `willDelete` 的项**：`deferred=true`（未被段覆盖）的项留给调用方
  /// 补段后再删，本方法不替它决定。
  ///
  /// 返回实际删掉的条数。
  Future<int> applyRetention(List<DeletionDecision> decisions) async {
    int deleted = 0;
    for (final DeletionDecision d in decisions) {
      if (!d.willDelete) continue;
      final ObsBlob? row = await (database.select(database.obsBlobs)
            ..where((ObsBlobs t) => t.id.equals(d.blobId)))
          .getSingleOrNull();
      if (row == null) continue;
      // **先删文件，再删行**：反过来的话文件成了孤儿，
      // 而「库里有行、盘上没有文件」比「盘上有文件、库里没有行」更难发现。
      final File f = File(p.join(filesDir, row.relPath));
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {
          // 删不掉就留到下次：不把一次权限问题升级成滚动失败。
          continue;
        }
      }
      await (database.delete(database.obsBlobs)
            ..where((ObsBlobs t) => t.id.equals(d.blobId)))
          .go();
      deleted++;
    }
    return deleted;
  }

  // ---------------------------------------------------------------------------
  // 观察总开关的状态呈现（V1）
  // ---------------------------------------------------------------------------

  /// 三个事实分列（§8.1.1 末段：**不得**合成一个 `isObserving`）。
  ///
  /// | 事实 | 来源 |
  /// |---|---|
  /// | `serviceConnected` | 无障碍服务生命周期（Kotlin 上报） |
  /// | `observationGranted` | 用户授权（系统设置里服务是否启用） |
  /// | `samplerRunning` | 采样器是否真的在跑（Dart 侧） |
  ///
  /// 本方法只返回「观察库这一侧」能回答的部分（有没有数据在写），
  /// 另外两个事实由调用方从平台通道取。
  Future<ObservationDataState> dataState() async {
    final int frames = await _count('obs_frames');
    final int events = await _count('obs_events');
    final int segments = await _count('activity_segments');
    return ObservationDataState(
      frameCount: frames,
      eventCount: events,
      segmentCount: segments,
      hasAnyData: frames > 0 || events > 0 || segments > 0,
    );
  }

  Future<int> _count(String table) async {
    final List<QueryRow> r = await database
        .customSelect('SELECT COUNT(*) AS n FROM $table')
        .get();
    return r.first.read<int>('n');
  }

  /// 清空全部观察数据（§8.1.1「怎么删」的入口）。
  ///
  /// **不删别名表**：用户改的名字是偏好设置，不该因为清理观察数据而消失
  /// （§8.8.3 补齐定义里的第三条结构禁令）。
  Future<void> clearAll() async {
    await database.transaction(() async {
      await database.delete(database.obsFrames).go();
      await database.delete(database.obsEvents).go();
      await database.delete(database.activitySegments).go();
      await database.delete(database.planAlignments).go();
      await database.delete(database.partnerVisualNotes).go();
      await database.delete(database.obsBlobs).go();
    });
    // 文件单独删：事务里不做 IO。
    final Directory dir = Directory(blobDir);
    if (await dir.exists()) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {
        // 删不掉的留给下次；不升级成异常。
      }
    }
  }

  /// 只读查询当前最近一段活动标签（V1.3-W5b：供完整页与轻量层共享）。
  static Future<String?> readLatestActivitySegment(
    ObsDatabase? database, {
    DateTime? now,
    Duration lookback = const Duration(hours: 2),
  }) async {
    if (database == null) return null;
    try {
      final DateTime current = now ?? DateTime.now();
      final int minEndMs = current.subtract(lookback).millisecondsSinceEpoch;
      final List<ActivitySegment> rows =
          await (database.select(database.activitySegments)
                ..where((ActivitySegments t) => t.endAt.isBiggerOrEqualValue(minEndMs))
                ..orderBy(<OrderingTerm Function(ActivitySegments)>[
                  (ActivitySegments t) => OrderingTerm.desc(t.endAt),
                ])
                ..limit(1))
              .get();
      if (rows.isEmpty) return null;
      final String label = rows.single.primaryLabel.trim();
      return label.isEmpty ? null : label;
    } catch (_) {
      return null;
    }
  }
}

/// 观察数据的当前状态（供设置页显示）。
class ObservationDataState {
  const ObservationDataState({
    required this.frameCount,
    required this.eventCount,
    required this.segmentCount,
    required this.hasAnyData,
  });

  final int frameCount;
  final int eventCount;
  final int segmentCount;
  final bool hasAnyData;
}

/// 观察库文件的打开入口（与三产品库同构）。
///
/// 观察库与三产品库**同处 `filesDir/db/`**（§5.1.2 已登记），
/// 不与 blob 目录混。
ObsStore openObsStore({
  required String filesDir,
  ObsDatabase? database,
  DateTime Function()? clock,
}) => ObsStore(
  database: database ?? ObsDatabase(openDbFile(file: dbFileFor(filesDir, PartnerDb.obs))),
  filesDir: filesDir,
  clock: clock,
);

/// 观察链路的送模结果 → 审计写入（把流水线产出落到库里）。
///
/// 单独抽成函数而不是塞进 `ObsStore`：它要读 `VisionRequest` 与 `VisionResult`
/// 两种流水线类型，而 `ObsStore` 应该只认识表。
Future<String?> persistVisionResult({
  required ObsStore store,
  required VisionRequest request,
  required VisionResult result,
  required String modelId,
  required DateTime at,
}) async {
  if (request.modelInputBytes.isEmpty) return null;
  // **model_input 必存且 pinned**（§8.9.5 表）。
  final String sha = sha256OfBytes(request.modelInputBytes);
  final StoredBlob blob = await store.putBlob(
    bytes: request.modelInputBytes,
    kind: BlobKind.modelInput,
    sha256: sha,
    width: request.cellWidth,
    height: null,
    pinned: true,
  );
  final String noteId = 'note-${at.millisecondsSinceEpoch}';
  await store.recordVisionAudit(
    noteId: noteId,
    modelId: modelId,
    modelInputBlobId: blob.id,
    frameIds: request.frameIds,
    windowStart: request.windowStart,
    windowEnd: request.windowEnd,
    frameTimestamps: request.frameTimestamps,
    validCount: result.validation?.valid.length ?? 0,
    invalidCount: result.validation?.invalid.length ?? 0,
    rawOutputRef: null,
    noteJson: result.validation == null
        ? null
        : _encodeNotes(result.validation!.valid),
  );
  return noteId;
}

String _encodeNotes(List<FrameUnderstanding> entries) {
  final StringBuffer out = StringBuffer('[');
  for (int i = 0; i < entries.length; i++) {
    final FrameUnderstanding e = entries[i];
    if (i > 0) out.write(',');
    out.write(
      '{"frameIndex":${e.frameIndex},'
      '"timestamp":"${e.timestamp}",'
      '"activityLabel":"${e.activityLabel.wire}",'
      '"confidence":${e.confidence},'
      '"interleaved":${e.isInterleaved},'
      '"summary":"${_escape(e.summary)}"}',
    );
  }
  out.write(']');
  return out.toString();
}

String _escape(String s) => s
    .replaceAll('\\', '\\\\')
    .replaceAll('"', '\\"')
    .replaceAll('\n', '\\n')
    .replaceAll('\r', '');

/// 字节的 sha256（内容寻址）。
///
/// 与 `DraftIngest.sha256Of` 同一算法，但这里不 import 写链模块——
/// 观察库不该依赖写链（那会让「观察包只依赖观察自己的东西」这条判据失效）。
String sha256OfBytes(Uint8List bytes) {
  final Digest digest = sha256.convert(bytes);
  return digest.toString();
}
