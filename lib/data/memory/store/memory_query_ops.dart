/// 心智存储的查询、检索词元打分器、只读巡检视图与巡检审计协作者。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../core/logging/app_logger.dart';
import '../memory_document.dart';
import '../memory_errors.dart';
import '../memory_path_jail.dart';
import 'memory_fs_atomic.dart';
import 'memory_repair_ops.dart';
import 'memory_store_models.dart';

/// 记忆检索单条文本命中评估结果。
class MemorySearchMatch {
  const MemorySearchMatch({
    required this.score,
    required this.matchedTokens,
    required this.totalTokens,
    required this.summaryHits,
    required this.bodyHits,
  });

  /// 综合相关度分（0.0–1.0），按命中词元密度与命中位置加权。
  final double score;

  /// 命中的去重词元数。
  final int matchedTokens;

  /// 查询切分出的去重词元总数。
  final int totalTokens;

  /// 摘要区命中的词元数。
  final int summaryHits;

  /// 正文区命中的词元数（未在摘要命中但在正文命中）。
  final int bodyHits;

  /// 命中词元覆盖率（0.0–1.0）。
  double get coverage => totalTokens <= 0 ? 0.0 : matchedTokens / totalTokens;
}

/// 记忆检索词元切分与命中密度加权打分器。
///
/// 统一支持：
/// 1. 中文连续片段按双字滑动词元（bigram）切分，单字中文片段保留单字；
/// 2. 英文与数字连续片段按小写整词切分；
/// 3. 按命中词元覆盖密度、摘要/正文权重、完整短语加权与出现频次密度打分。
abstract final class MemorySearchMatcher {
  static const int maxQueryTokens = 32;
  static final RegExp _cjkRun = RegExp(r'[\u4e00-\u9fff]+');
  static final RegExp _alnumRun = RegExp(r'[a-z0-9]+');
  static const Set<String> _enStopWords = <String>{
    'a', 'an', 'and', 'are', 'as', 'at', 'be', 'by', 'can', 'could',
    'did', 'do', 'does', 'for', 'from', 'how', 'in', 'is', 'it', 'of',
    'on', 'or', 'should', 'that', 'the', 'this', 'to', 'was', 'were',
    'what', 'when', 'where', 'who', 'why', 'with', 'work', 'would',
  };

  /// 将查询串切分为去重后的「中文双字词元 + 英文数字词元」列表。
  static List<String> tokenize(String query) {
    final String normalized = query.trim().toLowerCase();
    if (normalized.isEmpty) return const <String>[];

    final List<String> tokens = <String>[];
    final Set<String> seen = <String>{};
    void addToken(String token) {
      if (token.isEmpty || tokens.length >= maxQueryTokens) return;
      if (seen.add(token)) tokens.add(token);
    }

    final List<String> rawAlnum = <String>[];
    for (final RegExpMatch match in _alnumRun.allMatches(normalized)) {
      rawAlnum.add(match.group(0)!);
    }
    final List<String> filteredAlnum = rawAlnum
        .where((String w) => !_enStopWords.contains(w))
        .toList(growable: false);
    for (final String w in filteredAlnum.isNotEmpty ? filteredAlnum : rawAlnum) {
      addToken(w);
    }

    for (final RegExpMatch match in _cjkRun.allMatches(normalized)) {
      final String run = match.group(0)!;
      if (run.length == 1) {
        addToken(run);
      } else {
        for (int i = 0; i <= run.length - 2; i++) {
          addToken(run.substring(i, i + 2));
        }
      }
    }

    if (tokens.isEmpty) {
      for (final String part in normalized.split(RegExp(r'\s+'))) {
        addToken(part);
      }
    }
    return List<String>.unmodifiable(tokens);
  }

  /// 对 `summary` 与 `body` 执行词元匹配与命中密度加权评分。
  ///
  /// - `query` 为空时返回中立分 `0.5`（用于时间排序浏览）；
  /// - `query` 非空但零词元命中时返回 `null`。
  static MemorySearchMatch? match({
    required String query,
    required String summary,
    required String body,
  }) {
    final String phrase = query.trim().toLowerCase();
    if (phrase.isEmpty) {
      return const MemorySearchMatch(
        score: 0.5,
        matchedTokens: 0,
        totalTokens: 0,
        summaryHits: 0,
        bodyHits: 0,
      );
    }

    final List<String> tokens = tokenize(phrase);
    if (tokens.isEmpty) return null;

    final String lowerSummary = summary.toLowerCase();
    final String lowerBody = body.toLowerCase();

    int summaryHits = 0;
    int bodyHits = 0;
    double creditSum = 0.0;
    int totalOccurrences = 0;

    for (final String token in tokens) {
      final bool inSummary = lowerSummary.contains(token);
      final int bodyPos = lowerBody.indexOf(token);
      final bool inBody = bodyPos >= 0;
      if (!inSummary && !inBody) continue;

      if (inSummary) {
        summaryHits += 1;
        creditSum += 1.0;
      } else {
        bodyHits += 1;
        final double posRatio =
            lowerBody.isEmpty ? 0.0 : bodyPos / lowerBody.length;
        creditSum += 0.72 + (1.0 - posRatio) * 0.16;
      }
      totalOccurrences += _countOccurrences(lowerSummary, token, cap: 3) +
          _countOccurrences(lowerBody, token, cap: 3);
    }

    final int matched = summaryHits + bodyHits;
    if (matched == 0) return null;

    final double weightedCoverage = creditSum / tokens.length;
    final bool exactInSummary = lowerSummary.contains(phrase);
    final bool exactInBody = !exactInSummary && lowerBody.contains(phrase);
    final double exactBonus = exactInSummary
        ? 0.12
        : exactInBody
            ? 0.07
            : 0.0;

    final int textLen = (lowerSummary.length + lowerBody.length).clamp(1, 4000);
    final double charDensity =
        ((totalOccurrences * 2.0) / (textLen / 20.0 + 1.0)).clamp(0.0, 1.0);
    final double densityBonus = charDensity * 0.06;

    final double rawScore =
        0.18 + 0.66 * weightedCoverage + exactBonus + densityBonus;
    return MemorySearchMatch(
      score: rawScore.clamp(0.15, 1.0),
      matchedTokens: matched,
      totalTokens: tokens.length,
      summaryHits: summaryHits,
      bodyHits: bodyHits,
    );
  }

  static int _countOccurrences(String text, String token, {required int cap}) {
    if (text.isEmpty || token.isEmpty) return 0;
    int count = 0;
    int start = 0;
    while (count < cap) {
      final int idx = text.indexOf(token, start);
      if (idx < 0) break;
      count += 1;
      start = idx + token.length;
    }
    return count;
  }
}

/// 读取、列举、状态快照、未决对象只读视图与巡检审计协作者。
class MemoryQueryOps {
  MemoryQueryOps({
    required this.personasRoot,
    required this.jail,
    required this.sharedUserRoot,
    required this.clock,
    required this.fs,
    required this.repairOps,
  });

  final String personasRoot;
  final MemoryPathJail jail;
  final String? sharedUserRoot;
  final DateTime Function() clock;
  final MemoryFsAtomic fs;
  final MemoryRepairOps repairOps;

  /// 读取用户共享画像 MD（`user/portrait/<date>.md`）。
  Future<String?> readSharedPortraitRaw(String relativePath) async {
    final String? root = sharedUserRoot;
    if (root == null || root.isEmpty) return null;
    final MemoryPathCheck check = jail.checkUserRelative(relativePath);
    if (!check.ok) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'path:${check.verdict.name}',
        pathVerdict: check.verdict,
      );
    }
    final File file = File(p.join(root, check.normalized));
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  /// 列出用户共享画像目录下的所有 `.md` 相对路径（`portrait/<YYYY-MM-DD>.md`）。
  Future<List<String>> listSharedPortraits() async {
    final String? root = sharedUserRoot;
    if (root == null || root.isEmpty) return const <String>[];
    final Directory dir = Directory(p.join(root, MemoryArea.portrait.segment));
    if (!await dir.exists()) return const <String>[];
    final List<String> out = <String>[];
    await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      if (!name.endsWith('.md') || name.contains('.tmp')) continue;
      out.add('${MemoryArea.portrait.segment}/$name');
    }
    out.sort();
    return out;
  }

  /// 读取一个心智对象的当前内容（回读/比对用）。
  Future<String?> readRaw(String personaKey, String relativePath) async {
    final MemoryPathCheck check = jail.check(personaKey, relativePath);
    if (!check.ok) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'path:${check.verdict.name}',
        pathVerdict: check.verdict,
      );
    }
    final File file = File(p.join(personasRoot, personaKey, check.normalized));
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  /// 列出某个 area 下的全部对象文件（读取侧用）。
  Future<List<String>> listArea(String personaKey, MemoryArea area) =>
      fs.listArea(personaKey, area);

  /// 列出某个 area 下的对象文件及其修改时间（只读元信息，不走写锁）。
  Future<List<({String relativePath, int mtimeMs})>> listAreaMeta(
    String personaKey,
    MemoryArea area,
  ) async {
    if (!area.isDirectory) {
      return const <({String relativePath, int mtimeMs})>[];
    }
    final Directory dir = Directory(
      p.join(personasRoot, personaKey, area.segment),
    );
    if (!await dir.exists()) {
      return const <({String relativePath, int mtimeMs})>[];
    }
    final List<({String relativePath, int mtimeMs})> out =
        <({String relativePath, int mtimeMs})>[];
    await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      if (!name.endsWith('.md')) continue;
      if (name.contains('.tmp')) continue;
      try {
        final FileStat stat = await entity.stat();
        out.add((
          relativePath: '${area.segment}/$name',
          mtimeMs: stat.modified.millisecondsSinceEpoch,
        ));
      } catch (_) {
        continue;
      }
    }
    out.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return out;
  }

  /// persona 根目录是否存在（净差观察器的前置判断，不抛）。
  Future<bool> personaDirExists(String personaKey) =>
      Directory(p.join(personasRoot, personaKey)).exists();

  /// 盘上全部对象的当前状态（净差观察器的输入，G4-1）。
  Future<List<MemoryObjectState>> objectStates(String personaKey) {
    return fs.serialize(personaKey, () async {
      final List<MemoryObjectState> out = <MemoryObjectState>[];
      for (final String relativePath in await fs.allObjectPaths(personaKey)) {
        try {
          final File file = File(p.join(personasRoot, personaKey, relativePath));
          if (!await file.exists()) continue;
          final List<int> bytes = await file.readAsBytes();
          final MemoryDocument? doc = MemoryDocument.tryParse(
            utf8.decode(bytes, allowMalformed: true),
          );
          final FileStat stat = await file.stat();
          out.add(
            MemoryObjectState(
              relativePath: relativePath.replaceAll(r'\', '/'),
              sha256: MemoryFsAtomic.sha256Bytes(bytes),
              sizeBytes: bytes.length,
              mtimeMs: stat.modified.millisecondsSinceEpoch,
              revision: doc?.revision ?? -1,
            ),
          );
        } catch (_) {
          continue;
        }
      }
      return out;
    });
  }

  /// 当前人格的可遗忘对象清单（G7-3，「忘掉这件事」页的数据源）。
  Future<List<MemoryObjectBrief>> listObjects(String personaKey) {
    return fs.serialize(personaKey, () async {
      final List<MemoryObjectBrief> out = <MemoryObjectBrief>[];
      for (final String relativePath in await fs.allObjectPaths(personaKey)) {
        try {
          final File file = File(
            p.join(personasRoot, personaKey, relativePath),
          );
          if (!await file.exists()) continue;
          final MemoryDocument? doc = MemoryDocument.tryParse(
            utf8.decode(await file.readAsBytes(), allowMalformed: true),
          );
          if (doc == null) continue;
          out.add(
            MemoryObjectBrief(
              objectId: doc.id ?? '',
              relativePath: relativePath.replaceAll(r'\', '/'),
              summary: doc.summary ?? '',
              type: doc.type?.wire ?? 'unknown',
              status: doc.status?.wire ?? 'unknown',
              updatedAt: DateTime.tryParse(doc.updatedAt ?? ''),
              revision: doc.revision ?? 0,
            ),
          );
        } catch (_) {
          continue;
        }
      }
      return out;
    });
  }

  /// 列出「等你决定去留」的可疑版本（契约 `09` §9.4.4 第 2 档只读出口）。
  Future<List<MemoryRepairOutcome>> pendingKeptUnsnapshotted(
    String personaKey,
  ) async {
    try {
      final List<MismatchedMemoryObject> mismatched =
          await repairOps.scanMismatchedObjects(
        personaKey,
        await fs.allObjectPaths(personaKey),
      );
      final List<MemoryRepairOutcome> out = <MemoryRepairOutcome>[];
      for (final MismatchedMemoryObject object in mismatched) {
        if (object.doc == null || object.restorableSnapshot != null) continue;
        final MemoryDocument doc = object.doc!;
        out.add(
          MemoryRepairOutcome(
            relativePath: object.relativePath,
            tier: MemoryRepairTier.keptUnsnapshotted,
            objectId: doc.id ?? '',
            revisionAfter: doc.revision ?? 0,
            hashAfter: object.hash,
          ),
        );
      }
      return out;
    } on Object catch (error) {
      AppLogger.instance.w(
        '可疑版本查询失败，按空表处理（${error.runtimeType}）',
        tag: LogTag.db,
      );
      return const <MemoryRepairOutcome>[];
    }
  }

  /// 只追加一行巡检审计（只写审计、不碰对象，带三键去重）。
  Future<void> recordInspectionAudit({
    required String personaKey,
    required String objectId,
    required String relativePath,
    required int revision,
    required String contentHash,
    required String note,
    String actorKind = 'system',
  }) async {
    if (!note.startsWith('inspector:')) {
      throw ArgumentError.value(note, 'note', '巡检审计的 note 必须以 inspector: 开头');
    }
    final String display = relativePath.replaceAll(r'\', '/');
    final File file = File(p.join(personasRoot, personaKey, display));
    String hash = MemoryFsAtomic.sha256Hex('');
    int actualRevision = 0;
    String actualId = objectId;
    if (await file.exists()) {
      final String raw = await file.readAsString();
      hash = MemoryFsAtomic.sha256Hex(raw);
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc != null) {
        actualRevision = doc.revision ?? revision;
        actualId = doc.id ?? objectId;
      } else {
        actualRevision = revision;
      }
      if (contentHash.isNotEmpty && contentHash != hash) {
        AppLogger.instance.w(
          '巡检审计 hash 与磁盘不一致 object=$display（以磁盘为准）',
          tag: LogTag.db,
        );
      }
    }
    // 去重（§9.8.3「审计行去重」段）：objectId + note + afterHash 三者全同则跳过。
    final List<JournalEvent> history = await fs.readJournal(personaKey);
    for (final JournalEvent event in history) {
      if (event.kind == 'system_repair' &&
          event.objectId == actualId &&
          event.note == note &&
          event.afterHash == hash) {
        return;
      }
    }
    await fs.appendJournal(
      personaKey,
      JournalEvent(
        at: clock(),
        kind: 'system_repair',
        objectId: actualId,
        path: display,
        revision: actualRevision,
        afterHash: hash,
        actorKind: actorKind,
        note: note,
      ),
    );
  }
}
