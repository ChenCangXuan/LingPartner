/// 报告通知的持久待投与消费台账。
///
/// 只复用既有 `report_cursor` 表：键里放来源、伙伴与真实事件引用，值只记
/// `0`（待投）或 `1`（已被运行时消费）。这里**不保存报告正文**，摘要仍从
/// `host_session_reports` 与 `worker_assignments` 的既有事实读取。
library;

import 'dart:convert';

import 'package:drift/drift.dart' show Variable;

import 'databases.dart';

/// 一条报告通知的持久处理阶段。
///
/// `expressed` 只表示伙伴回合产生了可见回复并成功写入历史；系统通知或悬浮窗
/// 是否真正送达另有运行态回执，不能由选择渠道或回合结束推断。
enum ReportDeliveryState {
  pending(0),
  historySaved(1),
  expressed(2),
  suppressed(3);

  const ReportDeliveryState(this.code);

  final int code;
}

/// 一条待投通知的最小引用。没有正文。
class PendingReportDelivery {
  const PendingReportDelivery({
    required this.hostId,
    required this.personaKey,
    required this.sessionId,
    required this.seq,
    required this.eventKey,
    required this.assignmentId,
    required this.ownerSessionId,
    required this.state,
    required this.wokeRouter,
    required this.askCreated,
    required this.reportedAt,
    required this.summaryHash,
    required this.storedCallId,
  });

  final String? hostId;
  final String personaKey;
  final String sessionId;
  final int seq;
  final String eventKey;
  final String? assignmentId;
  final String? ownerSessionId;
  final String state;
  final bool wokeRouter;
  final String? askCreated;
  final DateTime? reportedAt;
  final String summaryHash;
  final String? storedCallId;

  String get entryId => '$sessionId@$seq';

  String get storageKey => ReportDeliveryLedger.keyFor(this);

  String toToken() => base64Url.encode(
    utf8.encode(
      jsonEncode(<Object?>[
        1,
        hostId,
        personaKey,
        sessionId,
        seq,
        eventKey,
        assignmentId,
        ownerSessionId,
        state,
        wokeRouter ? 1 : 0,
        askCreated,
        reportedAt?.toIso8601String(),
        summaryHash,
        storedCallId,
      ]),
    ),
  );

  static PendingReportDelivery? tryFromToken(String token) {
    try {
      final Object? decoded = jsonDecode(utf8.decode(base64Url.decode(token)));
      if (decoded is! List || decoded.length != 14 || decoded[0] != 1) {
        return null;
      }
      final Object? host = decoded[1];
      final Object? persona = decoded[2];
      final Object? session = decoded[3];
      final Object? seq = decoded[4];
      final Object? eventKey = decoded[5];
      final Object? assignment = decoded[6];
      final Object? owner = decoded[7];
      final Object? state = decoded[8];
      final Object? woke = decoded[9];
      final Object? ask = decoded[10];
      final Object? reportedAt = decoded[11];
      final Object? summaryHash = decoded[12];
      final Object? storedCallId = decoded[13];
      if (host is! String? ||
          persona is! String ||
          session is! String ||
          seq is! int ||
          eventKey is! String ||
          assignment is! String? ||
          owner is! String? ||
          state is! String ||
          woke is! int ||
          ask is! String? ||
          reportedAt is! String? ||
          summaryHash is! String ||
          storedCallId is! String?) {
        return null;
      }
      if (persona.trim().isEmpty || session.trim().isEmpty || seq <= 0) {
        return null;
      }
      return PendingReportDelivery(
        hostId: host,
        personaKey: persona,
        sessionId: session,
        seq: seq,
        eventKey: eventKey,
        assignmentId: assignment,
        ownerSessionId: owner,
        state: state,
        wokeRouter: woke == 1,
        askCreated: ask,
        reportedAt: reportedAt == null ? null : DateTime.tryParse(reportedAt),
        summaryHash: summaryHash,
        storedCallId: storedCallId,
      );
    } on FormatException {
      return null;
    }
  }
}

/// `report_cursor` 上的报告通知台账。
class ReportDeliveryLedger {
  ReportDeliveryLedger({required this.db, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  static const String keyPrefix = '@report-v2:delivery:v1:';

  final PartnerDatabase db;
  final DateTime Function() _clock;

  static String keyFor(PendingReportDelivery ref) =>
      '$keyPrefix${ref.toToken()}';

  String? _keyOf(String? ref) {
    final String key = ref?.trim() ?? '';
    if (!key.startsWith(keyPrefix) || key.length == keyPrefix.length) {
      return null;
    }
    return key;
  }

  /// 报告落库同事务登记待投。同事件重复登记保持原状态；已消费的不会复活。
  Future<String> recordPending(PendingReportDelivery ref) async {
    final String key = keyFor(ref);
    await db.customStatement(
      'INSERT INTO report_cursor '
      '(session_id, last_processed_seq, updated_at) VALUES (?, 0, ?) '
      'ON CONFLICT(session_id) DO NOTHING',
      <Object?>[key, _clock().toIso8601String()],
    );
    return key;
  }

  /// 运行时在回合结果落库或明确静默后逐项记录阶段；重复结算保持幂等。
  Future<bool> settle(String refKey, ReportDeliveryState state) =>
      settleAll(<String, ReportDeliveryState>{refKey: state});

  /// 一批里的不同条目按各自真实结果同事务结算，避免只写一半后退出。
  Future<bool> settleAll(Map<String, ReportDeliveryState> states) async {
    final Map<String, ReportDeliveryState> updates =
        <String, ReportDeliveryState>{};
    for (final MapEntry<String, ReportDeliveryState> entry in states.entries) {
      final String? key = _keyOf(entry.key);
      if (key == null || entry.value == ReportDeliveryState.pending) {
        return false;
      }
      updates[key] = entry.value;
    }
    if (updates.isEmpty) return false;
    try {
      await db.transaction(() async {
        final String now = _clock().toIso8601String();
        for (final MapEntry<String, ReportDeliveryState> entry
            in updates.entries) {
          final int changed = await db.customUpdate(
            'UPDATE report_cursor SET last_processed_seq = ?, updated_at = ? '
            'WHERE session_id = ?',
            variables: <Variable<Object>>[
              Variable<int>(entry.value.code),
              Variable<String>(now),
              Variable<String>(entry.key),
            ],
            updates: {db.reportCursors},
          );
          if (changed == 0) throw const _MissingDeliveryRef();
        }
      });
      return true;
    } on _MissingDeliveryRef {
      return false;
    }
  }

  /// 本来源、本伙伴仍待投的通知，按原事件序号排序。
  Future<List<PendingReportDelivery>> pendingFor({
    required String personaKey,
    String? hostId,
    bool requireHost = true,
  }) async {
    final String owner = personaKey.trim();
    if (owner.isEmpty) return const <PendingReportDelivery>[];
    final String? host = hostId?.trim();
    final rows = await db
        .customSelect(
          'SELECT session_id FROM report_cursor '
          "WHERE session_id LIKE ? AND last_processed_seq = 0",
          variables: <Variable<Object>>[Variable<String>('$keyPrefix%')],
        )
        .get();
    final out = <PendingReportDelivery>[];
    for (final row in rows) {
      final String key = row.read<String>('session_id');
      final PendingReportDelivery? ref = PendingReportDelivery.tryFromToken(
        key.substring(keyPrefix.length),
      );
      if (ref == null || ref.personaKey != owner) continue;
      if (requireHost) {
        if (host == null || host.isEmpty || ref.hostId != host) continue;
      }
      out.add(ref);
    }
    out.sort((a, b) {
      final int seq = a.seq.compareTo(b.seq);
      if (seq != 0) return seq;
      return a.storageKey.compareTo(b.storageKey);
    });
    return out;
  }
}

final class _MissingDeliveryRef implements Exception {
  const _MissingDeliveryRef();
}
