/// 「已停下，未汇报」（`stopped_unreported`）终态收敛追踪器（方案 §3.1 + Pillar 4 #2）。
///
/// 判定条件（严禁硬编码猜窗，宽限期来自 `partnerCapabilities.tenacityAutoContinueGraceMs`，默认 15000ms）：
/// 1. 宿主根会话满足 `running == false && !waitingChildren && !waitingSubagents && pendingAsks == 0`；
/// 2. 在 `tenacityAutoContinueGraceMs` 宽限期内未重新回到 `running == true`（排除 `dsh-tenacity` 自动续跑）；
/// 3. 会话未通过 `report_to_orchestrator` 发出 `completed` / `failed` 终态报告；
///
/// 收敛动作：
/// - 标记为 `stopped_unreported`（**不标成已完成**，看板上呈青蓝点 +「已停下」标签）；
/// - 释放 `continuity_key` 并撤销过期超时定时器，保留模型最后一轮回复摘录（`lastReplyExcerpt`）
///   供用户在掌控卡片上就地输入续跑指令。
/// - 一旦会话重新进入 `running == true`，自动清除 `stopped_unreported` 状态。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show immutable, visibleForTesting;

import '../remote/partner_capabilities.dart';

/// 停下未汇报时的单条只读收敛快照。
@immutable
class StoppedUnreportedRecord {
  const StoppedUnreportedRecord({
    required this.sessionId,
    required this.convergedAt,
    required this.idleSince,
    this.lastReplyExcerpt,
  });

  final String sessionId;
  final DateTime convergedAt;
  final DateTime idleSince;
  final String? lastReplyExcerpt;

  Map<String, Object?> toJson() => <String, Object?>{
    'sessionId': sessionId,
    'convergedAt': convergedAt.toUtc().toIso8601String(),
    'idleSince': idleSince.toUtc().toIso8601String(),
    if (lastReplyExcerpt != null && lastReplyExcerpt!.isNotEmpty)
      'lastReplyExcerpt': lastReplyExcerpt,
  };

  static StoppedUnreportedRecord? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? sid = raw['sessionId'];
    if (sid is! String || sid.trim().isEmpty) return null;
    final DateTime? convergedAt = raw['convergedAt'] is String
        ? DateTime.tryParse(raw['convergedAt'] as String)?.toUtc()
        : null;
    final DateTime? idleSince = raw['idleSince'] is String
        ? DateTime.tryParse(raw['idleSince'] as String)?.toUtc()
        : null;
    if (convergedAt == null || idleSince == null) return null;
    final Object? excerpt = raw['lastReplyExcerpt'];
    return StoppedUnreportedRecord(
      sessionId: sid.trim(),
      convergedAt: convergedAt,
      idleSince: idleSince,
      lastReplyExcerpt: excerpt is String && excerpt.trim().isNotEmpty
          ? excerpt.trim()
          : null,
    );
  }
}

/// 进程级「已停下，未汇报」末句摘录注册表（内存实时读 + 轻量 JSON 持久化兜底）。
///
/// 由 `HostSessionObserver` 在收敛时写入、重新运行时清除；
/// `MissionBoardAggregator.forLayer` 默认接入 [lookup]，确保生产看板卡片
/// 直接呈现模型停下前最后一段回复原文而非回退旧摘要。
class StoppedUnreportedRegistry {
  StoppedUnreportedRegistry();

  static final StoppedUnreportedRegistry shared = StoppedUnreportedRegistry();

  final Map<String, StoppedUnreportedRecord> _records =
      <String, StoppedUnreportedRecord>{};
  StoppedUnreportedRecord? Function(String sessionId)? _liveObserverLookup;
  File? _storeFile;
  bool _hydrated = false;

  /// 绑定运行态观察器实时查询口（可为空，摘除观察器时清 null）。
  void bindLiveLookup(
    StoppedUnreportedRecord? Function(String sessionId)? lookup,
  ) {
    _liveObserverLookup = lookup;
  }

  /// 装配持久化文件并加载已保存的末句摘录（幂等、容错）。
  Future<void> configurePersistence(File file) async {
    _storeFile = file;
    _hydrated = false;
    await hydrate();
  }

  /// 从持久化 JSON 回读上次停下未汇报摘录。
  Future<void> hydrate() async {
    if (_hydrated) return;
    _hydrated = true;
    final File? file = _storeFile;
    if (file == null) return;
    try {
      if (!await file.exists()) return;
      final String raw = await file.readAsString();
      if (raw.trim().isEmpty) return;
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final Object? value in decoded.values) {
        final StoppedUnreportedRecord? rec =
            StoppedUnreportedRecord.tryFromJson(value);
        if (rec != null) {
          _records.putIfAbsent(rec.sessionId, () => rec);
        }
      }
    } on Object {
      // 派生摘录缓存损坏时不阻塞主流程。
    }
  }

  /// 查询某根会话的停下未汇报记录（实时观察器优先，冷启/重建回退持久化摘录）。
  StoppedUnreportedRecord? lookup(String sessionId) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return null;
    final StoppedUnreportedRecord? live = _liveObserverLookup?.call(sid);
    if (live != null) {
      if (live.lastReplyExcerpt != null &&
          live.lastReplyExcerpt!.trim().isNotEmpty) {
        return live;
      }
      final StoppedUnreportedRecord? persisted = _records[sid];
      if (persisted?.lastReplyExcerpt != null) {
        return StoppedUnreportedRecord(
          sessionId: live.sessionId,
          convergedAt: live.convergedAt,
          idleSince: live.idleSince,
          lastReplyExcerpt: persisted!.lastReplyExcerpt,
        );
      }
      return live;
    }
    return _records[sid];
  }

  /// 写入或更新停下未汇报摘录并异步持久化。
  void record(StoppedUnreportedRecord record) {
    _records[record.sessionId] = record;
    _persistAsync();
  }

  /// 会话重新运行或人工结项后清除摘录。
  void clear(String sessionId) {
    final String sid = sessionId.trim();
    if (_records.remove(sid) != null) {
      _persistAsync();
    }
  }

  void _persistAsync() {
    final File? file = _storeFile;
    if (file == null) return;
    final Map<String, Object?> payload = <String, Object?>{
      for (final MapEntry<String, StoppedUnreportedRecord> e in _records.entries)
        e.key: e.value.toJson(),
    };
    Future<void>(() async {
      try {
        await file.parent.create(recursive: true);
        final File tmp = File('${file.path}.tmp');
        await tmp.writeAsString(jsonEncode(payload));
        await tmp.rename(file.path);
      } on Object {
        // 忽略派生缓存写盘异常。
      }
    });
  }

  @visibleForTesting
  void resetForTesting() {
    _records.clear();
    _liveObserverLookup = null;
    _storeFile = null;
    _hydrated = false;
  }
}

/// 根会话停下未汇报状态追踪器（进程内轻量缓存，按需配合镜像库 `lastStopReason = 'stopped_unreported'`）。
class StoppedUnreportedTracker {
  StoppedUnreportedTracker({
    DateTime Function()? clock,
    int Function()? graceMsProvider,
  }) : _clock = clock ?? DateTime.now,
       _graceMsProvider =
           graceMsProvider ??
           (() => PartnerCapabilities.defaultTenacityAutoContinueGraceMs);

  /// 镜像 `lastStopReason` 落库常量。
  static const String kStopReasonStoppedUnreported = 'stopped_unreported';

  /// 回复摘录展示字符上限。
  static const int kMaxExcerptChars = 240;

  final DateTime Function() _clock;
  final int Function() _graceMsProvider;

  final Map<String, DateTime> _idleSinceBySession = <String, DateTime>{};
  final Map<String, StoppedUnreportedRecord> _convergedBySession =
      <String, StoppedUnreportedRecord>{};

  /// 当前生效的 `dsh-tenacity` 宽限时长（来自 `partnerCapabilities`，钳制在合法区间）。
  Duration get effectiveGraceDuration {
    final int raw = _graceMsProvider();
    final int clamped = raw.clamp(
      PartnerCapabilities.minTenacityAutoContinueGraceMs,
      PartnerCapabilities.maxTenacityAutoContinueGraceMs,
    );
    return Duration(milliseconds: clamped);
  }

  /// 查询某根会话是否已收敛为「已停下，未汇报」。
  StoppedUnreportedRecord? recordOf(String? sessionId) {
    if (sessionId == null || sessionId.trim().isEmpty) return null;
    return _convergedBySession[sessionId.trim()];
  }

  /// 仅做只读查询：全部已收敛记录。
  Map<String, StoppedUnreportedRecord> get convergedRecords =>
      Map<String, StoppedUnreportedRecord>.unmodifiable(_convergedBySession);

  /// 评估单条根会话当前是否应进入或退出 `stopped_unreported` 终态。
  ///
  /// 返回值非空表示**本次评估刚刚触发新收敛**（调用方据此释放 `continuity_key`、
  /// 停超时定时器并写镜像 `lastStopReason = 'stopped_unreported'`）；返回 null 表示未新触发。
  StoppedUnreportedRecord? evaluate({
    required String sessionId,
    required bool running,
    required bool waitingChildren,
    required bool waitingSubagents,
    required int pendingAsks,
    required bool hasTerminalReport,
    String? lastReplyText,
    DateTime? now,
  }) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return null;
    final DateTime current = now ?? _clock();

    // 重新进入运行、等待子任务/子代理、有未处理提问或已发终态报告：立即保活并清除停下未汇报状态。
    if (running ||
        waitingChildren ||
        waitingSubagents ||
        pendingAsks > 0 ||
        hasTerminalReport) {
      _idleSinceBySession.remove(sid);
      _convergedBySession.remove(sid);
      return null;
    }

    // 已经收敛过：仅在有更新的回复摘录时原地刷新摘录，不重复触发收敛事件。
    final StoppedUnreportedRecord? existing = _convergedBySession[sid];
    if (existing != null) {
      final String? clip = clipReplyExcerpt(lastReplyText);
      if (clip != null && clip != existing.lastReplyExcerpt) {
        _convergedBySession[sid] = StoppedUnreportedRecord(
          sessionId: sid,
          convergedAt: existing.convergedAt,
          idleSince: existing.idleSince,
          lastReplyExcerpt: clip,
        );
      }
      return null;
    }

    // 记录首次满足四条件时刻，等满 tenacityAutoContinueGraceMs 后收敛。
    final DateTime idleSince = _idleSinceBySession.putIfAbsent(
      sid,
      () => current,
    );
    if (current.difference(idleSince) < effectiveGraceDuration) {
      return null;
    }

    final StoppedUnreportedRecord record = StoppedUnreportedRecord(
      sessionId: sid,
      convergedAt: current,
      idleSince: idleSince,
      lastReplyExcerpt: clipReplyExcerpt(lastReplyText),
    );
    _convergedBySession[sid] = record;
    return record;
  }

  /// 显式清除单条会话状态（如会话被删除、用户手动结项或已重新发指令续跑）。
  void clearSession(String sessionId) {
    final String sid = sessionId.trim();
    _idleSinceBySession.remove(sid);
    _convergedBySession.remove(sid);
  }

  /// 清空全部缓存。
  void clearAll() {
    _idleSinceBySession.clear();
    _convergedBySession.clear();
  }

  /// 裁剪模型最后回复作为看板卡片续跑上下文摘录。
  static String? clipReplyExcerpt(String? raw) {
    if (raw == null) return null;
    final String trimmed = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (trimmed.isEmpty) return null;
    if (trimmed.length <= kMaxExcerptChars) return trimmed;
    return '${trimmed.substring(0, kMaxExcerptChars - 1)}…';
  }
}
