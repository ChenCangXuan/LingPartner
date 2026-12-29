/// `MissionAck` 持久化存储实现（内存与原子 JSON 文件）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show immutable;

import '../../ui/partner/partner_context_anchor.dart' show PartnerContextAnchor;

/// 水位线确认来源端。
enum MissionAckOrigin {
  cockpit('cockpit'),
  remoteWorkbench('remoteWorkbench'),
  desktopSync('desktopSync');

  const MissionAckOrigin(this.wireValue);

  final String wireValue;

  static MissionAckOrigin parseOrDefault(
    Object? raw, {
    MissionAckOrigin fallback = MissionAckOrigin.cockpit,
  }) {
    if (raw is! String) return fallback;
    final String normalized = raw.trim().toLowerCase();
    for (final MissionAckOrigin origin in MissionAckOrigin.values) {
      if (origin.wireValue.toLowerCase() == normalized ||
          origin.name.toLowerCase() == normalized) {
        return origin;
      }
    }
    if (normalized == 'desktop' || normalized == 'host') {
      return MissionAckOrigin.desktopSync;
    }
    if (normalized == 'remote' ||
        normalized == 'workbench' ||
        normalized == 'remote_workbench') {
      return MissionAckOrigin.remoteWorkbench;
    }
    return fallback;
  }
}

/// 水位线确认动作类型闭集。
enum MissionAckAction {
  read('read'),
  approve('approve'),
  complete('complete'),
  followup('followup'),
  retry('retry'),
  stop('stop'),
  dismissError('dismiss_error'),
  reopen('reopen');

  const MissionAckAction(this.wireValue);

  final String wireValue;

  /// 是否允许同 `uptoReportSeq` 下以更新时间戳重复触发（如连续下发两条快车道追问）。
  bool get allowsSameSeqWithNewerTimestamp =>
      this == MissionAckAction.followup ||
      this == MissionAckAction.retry ||
      this == MissionAckAction.reopen;

  static MissionAckAction parseOrDefault(
    Object? raw, {
    MissionAckAction fallback = MissionAckAction.read,
  }) {
    if (raw is! String) return fallback;
    final String normalized = raw.trim().toLowerCase();
    for (final MissionAckAction action in MissionAckAction.values) {
      if (action.wireValue == normalized ||
          action.name.toLowerCase() == normalized) {
        return action;
      }
    }
    if (normalized == 'human_message' || normalized == 'rework') {
      return MissionAckAction.followup;
    }
    if (normalized == 'approval' || normalized == 'question_reply') {
      return MissionAckAction.approve;
    }
    if (normalized == 'dismiss' || normalized == 'ack_error') {
      return MissionAckAction.dismissError;
    }
    return fallback;
  }
}

/// 单条根会话的水位线确认事实（三端统一结构）。
@immutable
class MissionAck {
  const MissionAck({
    required this.rootSessionId,
    required this.uptoReportSeq,
    required this.action,
    required this.origin,
    required this.at,
    this.assignmentId,
    this.missionTitle,
    this.receiptSummary,
    this.anchor,
    this.extraMeta,
  });

  final String rootSessionId;
  final int uptoReportSeq;
  final MissionAckAction action;
  final MissionAckOrigin origin;
  final DateTime at;
  final String? assignmentId;
  final String? missionTitle;
  final String? receiptSummary;
  final PartnerContextAnchor? anchor;
  final Map<String, Object?>? extraMeta;

  /// 原地答复与最终验收沿用相同线值；只有验收可折叠报错并完成任务。
  bool get isFinalReview =>
      action == MissionAckAction.approve && extraMeta?['missionAction'] == 'approve';

  MissionAck copyWith({
    int? uptoReportSeq,
    MissionAckAction? action,
    MissionAckOrigin? origin,
    DateTime? at,
  }) => MissionAck(
    rootSessionId: rootSessionId,
    uptoReportSeq: uptoReportSeq ?? this.uptoReportSeq,
    action: action ?? this.action,
    origin: origin ?? this.origin,
    at: at ?? this.at,
    assignmentId: assignmentId,
    missionTitle: missionTitle,
    receiptSummary: receiptSummary,
    anchor: anchor,
    extraMeta: extraMeta,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'rootSessionId': rootSessionId,
    'uptoReportSeq': uptoReportSeq,
    'action': action.wireValue,
    if (isFinalReview) 'finalReview': true,
    'origin': origin.wireValue,
    'at': at.toUtc().toIso8601String(),
    if (assignmentId != null && assignmentId!.isNotEmpty)
      'assignmentId': assignmentId,
  };

  static MissionAck? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? rawId = raw['rootSessionId'];
    if (rawId is! String || rawId.trim().isEmpty) return null;
    final Object? rawSeq = raw['uptoReportSeq'];
    final int? seq = switch (rawSeq) {
      final int n => n,
      final num n when n.isFinite => n.toInt(),
      _ => null,
    };
    if (seq == null || seq < 0) return null;
    final DateTime at =
        (raw['at'] is String
            ? DateTime.tryParse(raw['at'] as String)?.toUtc()
            : null) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    return MissionAck(
      rootSessionId: rawId.trim(),
      uptoReportSeq: seq,
      action: MissionAckAction.parseOrDefault(raw['action']),
      extraMeta: raw['finalReview'] == true
          ? const <String, Object?>{'missionAction': 'approve'}
          : null,
      origin: MissionAckOrigin.parseOrDefault(raw['origin']),
      at: at,
      assignmentId: raw['assignmentId'] is String
          ? raw['assignmentId'] as String
          : null,
    );
  }
}

/// 单次 [MissionControlSyncCoordinator.applyAck] 的可观测结果。
@immutable
class MissionAckApplyResult {
  const MissionAckApplyResult({
    required this.applied,
    required this.previousWatermark,
    required this.currentWatermark,
    this.revokedInboxCount = 0,
    this.toldCursorAdvanced = false,
    this.overdueCancelled = false,
    this.receiptRecorded = false,
  });

  final bool applied;
  final int previousWatermark;
  final int currentWatermark;
  final int revokedInboxCount;
  final bool toldCursorAdvanced;
  final bool overdueCancelled;
  final bool receiptRecorded;
}

/// 水位线持久化存储抽象。
abstract interface class MissionAckStore {
  Future<Map<String, MissionAck>> loadAll();
  Future<void> save(MissionAck ack);
  Future<void> clear();
}

/// 内存水位线存储（默认及单测使用）。
class MemoryMissionAckStore implements MissionAckStore {
  final Map<String, MissionAck> _entries = <String, MissionAck>{};

  @override
  Future<Map<String, MissionAck>> loadAll() async =>
      Map<String, MissionAck>.of(_entries);

  @override
  Future<void> save(MissionAck ack) async {
    _entries[ack.rootSessionId] = ack;
  }

  @override
  Future<void> clear() async {
    _entries.clear();
  }
}

/// 独立 JSON 文件水位线存储（原子临时文件替换写入，零数据库结构变更）。
class FileMissionAckStore implements MissionAckStore {
  FileMissionAckStore(this._file);

  final File _file;

  @override
  Future<Map<String, MissionAck>> loadAll() async {
    try {
      if (!await _file.exists()) return <String, MissionAck>{};
      final String text = await _file.readAsString();
      if (text.trim().isEmpty) return <String, MissionAck>{};
      final Object? decoded = jsonDecode(text);
      if (decoded is! Map) return <String, MissionAck>{};
      final Map<String, MissionAck> out = <String, MissionAck>{};
      for (final MapEntry<Object?, Object?> entry in decoded.entries) {
        if (entry.key is! String) continue;
        final MissionAck? parsed = MissionAck.tryFromJson(entry.value);
        if (parsed != null) out[parsed.rootSessionId] = parsed;
      }
      return out;
    } on Object {
      return <String, MissionAck>{};
    }
  }

  @override
  Future<void> save(MissionAck ack) async {
    final Map<String, MissionAck> all = await loadAll();
    all[ack.rootSessionId] = ack;
    await _file.parent.create(recursive: true);
    final String encoded = jsonEncode(<String, Object?>{
      for (final MapEntry<String, MissionAck> e in all.entries)
        e.key: e.value.toJson(),
    });
    final File tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(encoded, flush: true);
    if (await _file.exists()) {
      await _file.delete();
    }
    await tmp.rename(_file.path);
  }

  @override
  Future<void> clear() async {
    try {
      if (await _file.exists()) await _file.delete();
    } on Object {
      // 忽略清理异常
    }
  }
}
