/// 三方统一已读/已处置水位线事实（`MissionAck`）与实时同步协调器（契约 02、08 §8.19）。
///
/// 掌控页（`cockpit`）、远控页（`remoteWorkbench`）、电脑端 `partner.sync`（`desktopSync`）
/// 三处共享这一份单调不减的水位线事实：
/// 1. 按 `rootSessionId` 单调推进 `uptoReportSeq`，离线乱序回放绝不回退；
/// 2. 幂等派生清理 `AttentionInbox` 陈旧提醒、对齐 `PartnerToldStorage` 游标、
///    撤销 `SpeakDeadlineWatch` 过期超时退避定时器、同步本地镜像 `activity`；
/// 3. 仅在水位线推进或新动作生效时**唯一**产生一条零 Token 伙伴感知回执
///    （绝不冒充 `role: 'user'`，绝不重复写回执），并广播域事件即时刷新看板与顶栏面板。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../core/events/partner_domain_event_bus.dart';
import '../../core/logging/app_logger.dart';
import '../../core/partner/persona_keys.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../data/db/partner_told_store.dart';
import '../../present/speak_deadline_watch.dart';
import '../../router/attention_inbox.dart';
import '../../router/event_batch.dart' show AttentionItem;
import '../../ui/partner/partner_context_anchor.dart' show PartnerContextAnchor;
import 'mission_ack_store.dart';

export 'mission_ack_store.dart';

/// 零 Token 感知回执写入签名。
typedef MissionReceiptWriter =
    Future<bool> Function({
      required String summary,
      PartnerContextAnchor? anchor,
      Map<String, Object?>? extraMeta,
    });

/// 三方实时状态同步协调器（掌控页 / 远控页 / 电脑端 `partner.sync` 唯一水位线入口）。
class MissionControlSyncCoordinator {
  MissionControlSyncCoordinator({
    MissionAckStore? store,
    AttentionInbox? inbox,
    this.toldStoreOf,
    SpeakDeadlineWatch? Function()? deadlineWatchOf,
    this.mirrorStoreOf,
    this.recordReceipt,
    PartnerDomainEventBus? eventBus,
    String Function()? activePersonaKeyOf,
    DateTime Function()? clock,
  }) : _store = store ?? MemoryMissionAckStore(),
       _inbox = inbox ?? AttentionInbox.instance,
       _deadlineWatchOf = deadlineWatchOf ?? _defaultDeadlineWatch,
       _eventBus = eventBus ?? PartnerDomainEventBus.shared,
       _activePersonaKeyOf =
           activePersonaKeyOf ?? (() => PartnerPersonaKeys.dafeiyu),
       _clock = clock ?? DateTime.now;

  static MissionControlSyncCoordinator _shared = _createDefaultShared();
  static Future<void>? _configureInFlight;
  static bool _sharedConfigured = false;

  static MissionControlSyncCoordinator _createDefaultShared() {
    final MissionControlSyncCoordinator instance =
        MissionControlSyncCoordinator();
    AttentionInbox.globalWatermarkGuard =
        (AttentionItem item) => _shared.isAttentionItemCovered(item);
    return instance;
  }

  /// 进程级唯一协调器实例。
  static MissionControlSyncCoordinator get shared => _shared;

  /// 是否已完成持久化装配（启动期装配后为 true）。
  static bool get isSharedConfigured => _sharedConfigured;

  /// 等待进行中的 `configureShared` 与水合完成，避免与 `partner.sync` 竞态。
  static Future<void> ensureSharedReady() async {
    final Future<void>? inFlight = _configureInFlight;
    if (inFlight != null) {
      await inFlight;
    }
    await _shared.hydrate();
  }

  /// 运行期装配持久化存储与外部端口（幂等，自动合并水合前内存水位线，绝不丢弃离线操作）。
  static Future<void> configureShared({
    required MissionAckStore store,
    AttentionInbox? inbox,
    PartnerToldStorage? Function()? toldStoreOf,
    SpeakDeadlineWatch? Function()? deadlineWatchOf,
    HostSessionMirrorStore? Function()? mirrorStoreOf,
    MissionReceiptWriter? recordReceipt,
    PartnerDomainEventBus? eventBus,
    String Function()? activePersonaKeyOf,
    DateTime Function()? clock,
  }) async {
    final Future<void>? prevInFlight = _configureInFlight;
    if (prevInFlight != null) {
      try {
        await prevInFlight;
      } catch (_) {}
    }
    final Completer<void> gate = Completer<void>();
    _configureInFlight = gate.future;
    try {
      final MissionControlSyncCoordinator previous = _shared;
      final MissionControlSyncCoordinator next = MissionControlSyncCoordinator(
        store: store,
        inbox: inbox,
        toldStoreOf: toldStoreOf,
        deadlineWatchOf: deadlineWatchOf,
        mirrorStoreOf: mirrorStoreOf,
        recordReceipt: recordReceipt,
        eventBus: eventBus,
        activePersonaKeyOf: activePersonaKeyOf,
        clock: clock,
      );
      await next.hydrate();
      // 合并水合前在旧内存实例上产生的离线操作，绝不整包丢弃。
      await next._mergePreHydrationStateFrom(previous);
      _shared = next;
      _sharedConfigured = true;
      AttentionInbox.globalWatermarkGuard =
          (AttentionItem item) => _shared.isAttentionItemCovered(item);
      gate.complete();
    } catch (error, stackTrace) {
      if (!gate.isCompleted) {
        gate.completeError(error, stackTrace);
      }
      rethrow;
    } finally {
      if (identical(_configureInFlight, gate.future)) {
        _configureInFlight = null;
      }
    }
  }

  @visibleForTesting
  static void resetSharedForTesting([MissionControlSyncCoordinator? custom]) {
    _configureInFlight = null;
    _sharedConfigured = false;
    _shared = custom ?? MissionControlSyncCoordinator();
    AttentionInbox.globalWatermarkGuard =
        (AttentionItem item) => _shared.isAttentionItemCovered(item);
  }

  static SpeakDeadlineWatch? _defaultDeadlineWatch() =>
      SpeakDeadlineWatch.shared;

  final MissionAckStore _store;
  final AttentionInbox _inbox;
  final PartnerToldStorage? Function()? toldStoreOf;
  final SpeakDeadlineWatch? Function() _deadlineWatchOf;
  final HostSessionMirrorStore? Function()? mirrorStoreOf;
  final MissionReceiptWriter? recordReceipt;
  final PartnerDomainEventBus _eventBus;
  final String Function() _activePersonaKeyOf;
  final DateTime Function() _clock;

  final Map<String, MissionAck> _latestByRoot = <String, MissionAck>{};
  final Map<String, int> _dismissedErrorSeqByRoot = <String, int>{};
  final Set<String> _appliedDedupKeys = <String>{};
  bool _hydrated = false;

  /// 从持久化存储加载水位线快照（幂等）。
  Future<void> hydrate() async {
    if (_hydrated) return;
    _hydrated = true;
    final Map<String, MissionAck> loaded = await _store.loadAll();
    for (final MapEntry<String, MissionAck> entry in loaded.entries) {
      final MissionAck? existing = _latestByRoot[entry.key];
      if (existing == null ||
          entry.value.uptoReportSeq > existing.uptoReportSeq) {
        _latestByRoot[entry.key] = entry.value;
      }
      if (entry.value.action == MissionAckAction.dismissError ||
          entry.value.isFinalReview ||
          entry.value.action == MissionAckAction.complete) {
        final int prev = _dismissedErrorSeqByRoot[entry.key] ?? -1;
        if (entry.value.uptoReportSeq > prev) {
          _dismissedErrorSeqByRoot[entry.key] = entry.value.uptoReportSeq;
        }
      }
    }
  }

  Future<void> _mergePreHydrationStateFrom(
    MissionControlSyncCoordinator previous,
  ) async {
    for (final MapEntry<String, MissionAck> entry
        in previous._latestByRoot.entries) {
      final MissionAck incoming = entry.value;
      final MissionAck? existing = _latestByRoot[entry.key];
      final bool incomingWins =
          existing == null ||
          incoming.uptoReportSeq > existing.uptoReportSeq ||
          (incoming.uptoReportSeq == existing.uptoReportSeq &&
              incoming.at.isAfter(existing.at));
      if (incomingWins) {
        _latestByRoot[entry.key] = incoming;
        await _store.save(incoming);
      }
    }
    for (final MapEntry<String, int> entry
        in previous._dismissedErrorSeqByRoot.entries) {
      final int existing = _dismissedErrorSeqByRoot[entry.key] ?? -1;
      if (entry.value > existing) {
        _dismissedErrorSeqByRoot[entry.key] = entry.value;
      }
    }
    for (final String key in previous._appliedDedupKeys) {
      _appliedDedupKeys.add(key);
    }
  }

  /// 解析报告/提醒条目 id（`<sessionId>@<seq>`）中的会话与序号。
  static ({String sessionId, int seq})? parseSessionAndSeq(String id) {
    final int at = id.lastIndexOf('@');
    if (at <= 0 || at >= id.length - 1) return null;
    final int? seq = int.tryParse(id.substring(at + 1));
    if (seq == null || seq < 0) return null;
    final String sid = id.substring(0, at).trim();
    if (sid.isEmpty) return null;
    return (sessionId: sid, seq: seq);
  }

  /// 判断一条 [AttentionItem] 是否已被当前水位线覆盖（用于离线/乱序入队与复读拦截）。
  bool isAttentionItemCovered(AttentionItem item) {
    final ({String sessionId, int seq})? parsed = parseSessionAndSeq(item.id);
    if (parsed != null) {
      if (isRead(parsed.sessionId, parsed.seq)) return true;
    }
    final String? src = item.sourceSessionId?.trim();
    if (src != null && src.isNotEmpty) {
      final int? seq = parsed?.seq ?? _extractSeqFromAttentionId(item.id);
      if (seq != null && isRead(src, seq)) return true;
    }
    return false;
  }

  /// 查询某根会话当前已确认的最高报告序号（未确认返回 -1）。
  int watermarkOf(String? rootSessionId) {
    final String key = (rootSessionId ?? '').trim();
    if (key.isEmpty) return -1;
    return _latestByRoot[key]?.uptoReportSeq ?? -1;
  }

  /// 查询某根会话最近一条水位线确认记录。
  MissionAck? latestAckOf(String? rootSessionId) {
    final String key = (rootSessionId ?? '').trim();
    if (key.isEmpty) return null;
    return _latestByRoot[key];
  }

  /// 判断某根会话截至 [reportSeq] 的更新是否已被任一端已读/处置。
  bool isRead(String? rootSessionId, int reportSeq) {
    final int wm = watermarkOf(rootSessionId);
    if (wm < 0) return false;
    return wm >= reportSeq;
  }

  /// 判断某出错根会话截至 [reportSeq] 的异常卡是否已被用户点过「我知道了 / 完成」。
  bool isErrorDismissed(String? rootSessionId, int reportSeq) {
    final String key = (rootSessionId ?? '').trim();
    if (key.isEmpty) return false;
    final int dismissed = _dismissedErrorSeqByRoot[key] ?? -1;
    if (dismissed < 0) return false;
    return dismissed >= reportSeq;
  }

  /// 应用一条 [MissionAck]：严格单调不回退、幂等去重、统一派生清理并唯一写零 Token 回执。
  Future<MissionAckApplyResult> applyAck(
    MissionAck ack, {
    MissionReceiptWriter? receiptWriterOverride,
  }) async {
    await hydrate();
    final String rootId = ack.rootSessionId.trim();
    if (rootId.isEmpty) {
      return const MissionAckApplyResult(
        applied: false,
        previousWatermark: -1,
        currentWatermark: -1,
      );
    }

    final MissionAck? prev = _latestByRoot[rootId];
    final int prevSeq = prev?.uptoReportSeq ?? -1;
    final String dedupKey =
        '$rootId|${ack.uptoReportSeq}|${ack.action.wireValue}|${ack.isFinalReview}|'
        '${ack.at.toUtc().millisecondsSinceEpoch}';
    if (_appliedDedupKeys.contains(dedupKey)) {
      return MissionAckApplyResult(
        applied: false,
        previousWatermark: prevSeq,
        currentWatermark: prevSeq,
      );
    }

    // 乱序离线回放保护：旧序号绝不回退水位线。
    if (prev != null && ack.uptoReportSeq < prev.uptoReportSeq) {
      return MissionAckApplyResult(
        applied: false,
        previousWatermark: prevSeq,
        currentWatermark: prevSeq,
      );
    }

    // 同序号重复确认去重（除非动作更重，或为更新时刻的快车道追问/重试）。
    if (prev != null && ack.uptoReportSeq == prev.uptoReportSeq) {
      final bool isDuplicateSameAction =
          ack.action == prev.action &&
          !(ack.isFinalReview && !prev.isFinalReview) &&
          !(ack.action.allowsSameSeqWithNewerTimestamp &&
              ack.at.isAfter(prev.at));
      final bool isReadAfterStrongerAction =
          ack.action == MissionAckAction.read &&
          prev.action != MissionAckAction.read;
      if (isDuplicateSameAction || isReadAfterStrongerAction) {
        return MissionAckApplyResult(
          applied: false,
          previousWatermark: prevSeq,
          currentWatermark: prevSeq,
        );
      }
    }

    final int effectiveSeq = ack.uptoReportSeq > prevSeq
        ? ack.uptoReportSeq
        : prevSeq;
    final MissionAck normalized = MissionAck(
      rootSessionId: rootId,
      uptoReportSeq: effectiveSeq,
      action: ack.action,
      origin: ack.origin,
      at: ack.at.toUtc(),
      assignmentId: ack.assignmentId,
      missionTitle: ack.missionTitle,
      receiptSummary: ack.receiptSummary,
      anchor: ack.anchor,
      extraMeta: ack.extraMeta,
    );

    _appliedDedupKeys.add(dedupKey);
    if (_appliedDedupKeys.length > 512) {
      _appliedDedupKeys.remove(_appliedDedupKeys.first);
    }
    _latestByRoot[rootId] = normalized;
    if (normalized.action == MissionAckAction.dismissError ||
        normalized.action == MissionAckAction.complete ||
        normalized.isFinalReview) {
      final int prevDismiss = _dismissedErrorSeqByRoot[rootId] ?? -1;
      if (effectiveSeq > prevDismiss) {
        _dismissedErrorSeqByRoot[rootId] = effectiveSeq;
      }
    } else if (normalized.action == MissionAckAction.followup ||
        normalized.action == MissionAckAction.retry ||
        normalized.action == MissionAckAction.reopen) {
      // 重开或追问后清除旧错误忽略记录，确保新一轮如果再失败仍可见。
      _dismissedErrorSeqByRoot.remove(rootId);
    }
    await _store.save(normalized);

    // 1. 清理 AttentionInbox 中 <= 水位线的陈旧提醒（failed / blocked / ask / overdue / completion）。
    final int revoked = _revokeStaleInboxItems(normalized);

    // 2. 推进 PartnerToldStorage 游标，防伙伴重复播报已处置事项。
    bool toldAdvanced = false;
    final PartnerToldStorage? told = toldStoreOf?.call();
    if (told != null) {
      try {
        await told.markTold(
          personaKey: _activePersonaKeyOf(),
          sessionId: rootId,
          state: 'mission_ack:${normalized.action.wireValue}',
          summaryHash: 'watermark:$effectiveSeq',
          at: normalized.at,
        );
        toldAdvanced = true;
      } on Object catch (error) {
        AppLogger.instance.w(
          'MissionAck 对齐已说过游标失败 session=$rootId type=${error.runtimeType}',
          tag: LogTag.worker,
        );
      }
    }

    // 3. 撤销陈旧 OverdueWake 退避定时器。
    bool overdueCancelled = false;
    final SpeakDeadlineWatch? watch = _deadlineWatchOf();
    if (watch != null) {
      watch.cancelOverdueForTarget(rootId);
      if (normalized.assignmentId != null &&
          normalized.assignmentId!.trim().isNotEmpty) {
        watch.cancelOverdueForTarget(normalized.assignmentId!.trim());
      }
      overdueCancelled = true;
    }

    // 4. 同步本地镜像 activity（快车道续跑翻为 working；完成/停止标停）。
    await _syncLocalMirror(normalized);

    // 5. 唯一产出一条零 Token 伙伴感知回执（绝不冒充 role: 'user'，绝不双写）。
    bool receiptRecorded = false;
    final String? summary = _resolveReceiptSummary(normalized);
    final MissionReceiptWriter? writer = receiptWriterOverride ?? recordReceipt;
    if (summary != null && summary.isNotEmpty && writer != null) {
      try {
        receiptRecorded = await writer(
          summary: summary,
          anchor: normalized.anchor,
          extraMeta: <String, Object?>{
            'missionAckOrigin': normalized.origin.wireValue,
            'missionAckAction': normalized.action.wireValue,
            'rootSessionId': rootId,
            'uptoReportSeq': effectiveSeq,
            ...?normalized.extraMeta,
          },
        );
      } on Object catch (error) {
        AppLogger.instance.w(
          'MissionAck 写入零Token感知回执失败 session=$rootId type=${error.runtimeType}',
          tag: LogTag.worker,
        );
      }
    }

    // 6. 广播域事件，刷新 <partner_senses>、掌控看板与顶栏电脑端面板。
    final DateTime now = _clock();
    _eventBus.emit(
      MissionAckUpdatedEvent(
        rootSessionId: rootId,
        uptoReportSeq: effectiveSeq,
        action: normalized.action.wireValue,
        origin: normalized.origin.wireValue,
        occurredAt: now,
      ),
    );
    _eventBus.emit(
      WorklineUpdatedEvent(
        assignmentId: normalized.assignmentId ?? rootId,
        activity: _derivedActivityOf(normalized),
        stopState: _derivedStopStateOf(normalized),
        occurredAt: now,
      ),
    );

    return MissionAckApplyResult(
      applied: true,
      previousWatermark: prevSeq,
      currentWatermark: effectiveSeq,
      revokedInboxCount: revoked,
      toldCursorAdvanced: toldAdvanced,
      overdueCancelled: overdueCancelled,
      receiptRecorded: receiptRecorded,
    );
  }

  int _revokeStaleInboxItems(MissionAck ack) {
    if (ack.action == MissionAckAction.reopen) return 0;
    final String rootId = ack.rootSessionId;
    final String? assignmentId = ack.assignmentId?.trim();
    return _inbox.revokeWhere((AttentionItem item) {
      final String id = item.id;
      final bool matchesTarget =
          id.contains(rootId) ||
          (assignmentId != null &&
              assignmentId.isNotEmpty &&
              id.contains(assignmentId));
      if (!matchesTarget) return false;
      final int? seq = _extractSeqFromAttentionId(id);
      if (seq != null && seq > ack.uptoReportSeq) {
        return false;
      }
      return true;
    });
  }

  static int? _extractSeqFromAttentionId(String id) {
    final RegExpMatch? atMatch = RegExp(r'@(\d+)\b').firstMatch(id);
    if (atMatch != null) return int.tryParse(atMatch.group(1)!);
    final RegExpMatch? tailMatch = RegExp(r'-(\d+)$').firstMatch(id);
    if (tailMatch != null) return int.tryParse(tailMatch.group(1)!);
    return null;
  }

  Future<void> _syncLocalMirror(MissionAck ack) async {
    final HostSessionMirrorStore? mirror = mirrorStoreOf?.call();
    if (mirror == null) return;
    try {
      switch (ack.action) {
        case MissionAckAction.followup:
        case MissionAckAction.retry:
        case MissionAckAction.reopen:
          await mirror.markBoardWorking(
            ack.rootSessionId,
            title: ack.missionTitle,
          );
        case MissionAckAction.stop:
          await mirror.markBoardStopped(
            ack.rootSessionId,
            title: ack.missionTitle,
            at: ack.at,
          );
        case MissionAckAction.approve:
          if (ack.isFinalReview) {
            await mirror.markBoardCompleted(
              ack.rootSessionId,
              title: ack.missionTitle,
              at: ack.at,
            );
          } else {
            await mirror.markBoardWorking(
              ack.rootSessionId,
              title: ack.missionTitle,
            );
          }
        case MissionAckAction.complete:
          await mirror.markBoardCompleted(
            ack.rootSessionId,
            title: ack.missionTitle,
            at: ack.at,
          );
        case MissionAckAction.read:
        case MissionAckAction.dismissError:
          break;
      }
    } on Object catch (error) {
      AppLogger.instance.w(
        'MissionAck 同步本地镜像失败 session=${ack.rootSessionId} type=${error.runtimeType}',
        tag: LogTag.worker,
      );
    }
  }

  String? _resolveReceiptSummary(MissionAck ack) {
    final String? explicit = ack.receiptSummary?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    if (ack.action == MissionAckAction.read) return null;
    final String title =
        (ack.missionTitle != null && ack.missionTitle!.trim().isNotEmpty)
        ? ack.missionTitle!.trim()
        : ack.rootSessionId;
    final String where = switch (ack.origin) {
      MissionAckOrigin.cockpit => '在看板上',
      MissionAckOrigin.remoteWorkbench => '在远控工作台',
      MissionAckOrigin.desktopSync => '在电脑端',
    };
    return switch (ack.action) {
      MissionAckAction.approve => ack.isFinalReview
          ? '我$where确认完成了「$title」'
          : ack.extraMeta?['remoteAction'] == 'answer'
          ? '我$where回答了「$title」的提问'
          : '我$where处理了「$title」的确认请求',
      MissionAckAction.complete => '我$where标记完成了「$title」',
      MissionAckAction.followup => '我$where给「$title」发出了下一步指令',
      MissionAckAction.retry => '我$where重试了「$title」',
      MissionAckAction.stop => '我$where停止了「$title」',
      MissionAckAction.dismissError => '我$where确认知晓了「$title」的异常情况',
      MissionAckAction.reopen => '我$where重新打开了「$title」',
      MissionAckAction.read => null,
    };
  }

  static String _derivedActivityOf(MissionAck ack) => switch (ack.action) {
    MissionAckAction.followup ||
    MissionAckAction.retry ||
    MissionAckAction.reopen => 'working',
    MissionAckAction.approve =>
      ack.isFinalReview ? 'idle' : 'working',
    MissionAckAction.complete ||
    MissionAckAction.stop ||
    MissionAckAction.dismissError ||
    MissionAckAction.read => 'idle',
  };

  static String? _derivedStopStateOf(MissionAck ack) => switch (ack.action) {
    MissionAckAction.followup ||
    MissionAckAction.retry ||
    MissionAckAction.reopen => 'running',
    MissionAckAction.approve =>
      ack.isFinalReview ? 'stopped' : 'running',
    MissionAckAction.complete || MissionAckAction.stop => 'stopped',
    MissionAckAction.dismissError || MissionAckAction.read => null,
  };
}
