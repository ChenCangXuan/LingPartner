/// 唯一直接发送入口：把追加、重做、重试与远控直投收进同一条可重放、可查状态的写链。
library;

import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../worker/assignment_request_claim.dart';
import 'delivery_selector.dart' show DeliveryPlacement;

enum SubmitResultStatus { rejected, queued, accepted, started, unknown }

/// 明确拒绝或证实未投递（sender 只在确认请求未送达原端时抛出）。
final class BoundActionRejectedException implements Exception {
  const BoundActionRejectedException(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

final class SubmitResult {
  const SubmitResult({
    required this.status,
    required this.actionId,
    this.reason,
    this.duplicate = false,
    this.conflict = false,
    this.retryable = false,
    this.message,
    this.requestId,
  });

  final SubmitResultStatus status;
  final String actionId;
  final String? reason;
  final bool duplicate;
  final bool conflict;
  final bool retryable;
  final String? message;
  final String? requestId;

  bool get needsRecheck => status == SubmitResultStatus.unknown;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': status.name,
    'actionId': actionId,
    if (reason != null) 'reason': reason,
    if (duplicate) 'duplicate': true,
    if (conflict) 'conflict': true,
    if (retryable) 'retryable': true,
    if (message != null) 'message': message,
    if (requestId != null) 'requestId': requestId,
  };
}

final class BoundAction {
  const BoundAction({
    required this.actionId,
    required this.sessionId,
    required this.text,
    required this.mode,
    this.source,
    this.assignmentId,
    this.hostId,
    this.draftRevision,
    this.expectedTurnId,
    this.expectedRevision,
    this.attachments = const <String>[],
    this.origin,
  });

  final String actionId;
  final String sessionId;
  final String text;
  final String mode;
  final String? source;
  final String? assignmentId;
  final String? hostId;
  final String? draftRevision;
  final String? expectedTurnId;
  final String? expectedRevision;
  final List<String> attachments;
  final String? origin;

  String get fingerprint {
    final List<Object?> parts = <Object?>[
      source,
      hostId,
      assignmentId,
      sessionId,
      text,
      mode,
      draftRevision,
      expectedTurnId,
      expectedRevision,
      attachments,
    ];
    return jsonEncode(parts);
  }
}

typedef BoundActionSender = Future<DeliveryPlacement> Function(
  BoundAction action,
);

/// 一条尚未收场的统一动作（供页面重开时恢复「正在核对」状态）。
class BoundActionOpenRecord {
  const BoundActionOpenRecord({
    required this.actionId,
    required this.sessionId,
    required this.status,
    required this.source,
    required this.text,
    this.hostId,
    this.draftRevision,
  });

  final String actionId;
  final String sessionId;
  final String status;
  final String source;
  final String text;
  final String? hostId;
  final String? draftRevision;
}

/// 直接发送动作的唯一写入器。
///
/// 同一 `actionId` 的重放不产生第二次投递；同号异内容明确拒绝。
/// 发送前的占位与发送后的回执分两次事务提交，网络请求不占数据库事务。
class BoundActionDispatcher {
  BoundActionDispatcher(this.db);

  final PartnerDatabase db;

  static const String _operationPrefix = 'bound-action:v1:';

  Future<SubmitResult> submit(
    BoundAction action, {
    required BoundActionSender sender,
    String Function()? sourceOf,
  }) async {
    final String actionId = action.actionId.trim();
    if (actionId.isEmpty ||
        action.sessionId.trim().isEmpty ||
        action.text.trim().isEmpty) {
      return SubmitResult(
        status: SubmitResultStatus.rejected,
        actionId: actionId,
        reason: 'bad_argument',
        message: '发送身份、目标会话或正文不能为空',
      );
    }
    if (action.mode != 'queue' && action.mode != 'steer') {
      return SubmitResult(
        status: SubmitResultStatus.rejected,
        actionId: actionId,
        reason: 'bad_argument',
        message: '不支持的投递方式：${action.mode}',
      );
    }
    try {
      final SubmitResult? gate = await db.transaction<SubmitResult?>(() async {
        final existing = await db
            .customSelect(
              'SELECT status, fingerprint FROM bound_action_deliveries WHERE action_id = ?',
              variables: <Variable<Object>>[Variable<String>(actionId)],
            )
            .getSingleOrNull();
        if (existing != null) {
          final String existingStatus = existing.read<String>('status');
          if (existingStatus == 'pending') {
            final String? recordedSource = existing.read<String?>('source');
            final String? resolvedSource = sourceOf?.call();
            if (resolvedSource != null &&
                recordedSource != null &&
                resolvedSource.isNotEmpty &&
                recordedSource != resolvedSource) {
              return SubmitResult(
                status: SubmitResultStatus.rejected,
                actionId: actionId,
                reason: 'conflicting-action',
                duplicate: true,
                conflict: true,
                message: '同一动作不能携带不同来源重发',
              );
            }
            if (recordedSource == null && resolvedSource != null) {
              await db.customStatement(
                'UPDATE bound_action_deliveries SET source = ? WHERE action_id = ?',
                <Object?>[resolvedSource, actionId],
              );
            }
            return null;
          }
          if (existing.read<String>('fingerprint') == action.fingerprint) {
            if (existingStatus == 'rejected') {
              // 明确拒绝或证实未送达：同一动作号允许在原稿未变时重试。
              await db.customStatement(
                'UPDATE bound_action_deliveries SET status = ?, placement = ?, request_id = ? '
                'WHERE action_id = ?',
                <Object?>['pending', null, actionId, actionId],
              );
              await db.customStatement(
                'UPDATE write_ledger_partner SET status = ? WHERE operation_id IN (?, ?)',
                <Object?>[
                  'pending',
                  '$_operationPrefix$actionId',
                  'assignment-followup:v1:$actionId',
                ],
              );
              return null;
            }
            final SubmitResultStatus replayStatus = switch (existingStatus) {
              'queued' => SubmitResultStatus.queued,
              'started' => SubmitResultStatus.started,
              'accepted' => SubmitResultStatus.accepted,
              _ => SubmitResultStatus.unknown,
            };
            return SubmitResult(
              status: replayStatus,
              actionId: actionId,
              requestId: actionId,
              duplicate: true,
              reason: replayStatus == SubmitResultStatus.unknown
                  ? 'unknown'
                  : null,
              message: replayStatus == SubmitResultStatus.unknown
                  ? '原动作尚未确认送达，请核对后再继续'
                  : null,
            );
          }
          return SubmitResult(
            status: SubmitResultStatus.rejected,
            actionId: actionId,
            reason: 'conflicting-action',
            duplicate: true,
            conflict: true,
            message: '同一动作不能携带不同内容重发',
          );
        }
        final prior = await db
            .customSelect(
              'SELECT status FROM write_ledger_partner WHERE operation_id = ?',
              variables: <Variable<Object>>[
                Variable<String>('$_operationPrefix$actionId'),
              ],
            )
            .get();
        if (prior.isNotEmpty) {
          return _resultOf(prior.single.read<String>('status'), actionId);
        }
        bool reuseLegacyLedger = false;
        final legacyPrior = await db
            .customSelect(
              'SELECT status FROM write_ledger_partner WHERE operation_id = ?',
              variables: <Variable<Object>>[
                Variable<String>('assignment-followup:v1:$actionId'),
              ],
            )
            .get();
        if (legacyPrior.isNotEmpty) {
          final String legacyStatus = legacyPrior.single.read<String>('status');
          // 工作线在发前已用同一个 actionId 占位；统一发送器沿用该占位，
          // 不把它误判成重放，也不另起第二套写链账本。
          if (legacyStatus != 'pending') {
            return _resultOf(legacyStatus, actionId);
          }
          reuseLegacyLedger = true;
        }
        final String recordedSource =
            sourceOf?.call() ?? action.source ?? 'partner';
        if (!reuseLegacyLedger) {
          await db.customStatement(
            'INSERT INTO write_ledger_partner (operation_id, status, record_ids_json, at) '
            'VALUES (?, ?, ?, ?)',
            <Object?>[
              '$_operationPrefix$actionId',
              'pending',
              jsonEncode(<Object?>[
                recordedSource,
                action.hostId ?? '',
                action.assignmentId ?? '',
                action.sessionId,
                action.origin ?? '',
                recordedSource,
              ]),
              DateTime.now().toUtc().toIso8601String(),
            ],
          );
        }
        await db.customStatement(
          'INSERT INTO bound_action_deliveries (action_id, fingerprint, session_id, request_id, status, placement, source, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            actionId,
            action.fingerprint,
            action.sessionId,
            actionId,
            'pending',
            null,
            recordedSource,
            DateTime.now().toUtc().toIso8601String(),
          ],
        );
        await db.customStatement(
          'INSERT INTO bound_action_payloads (action_id, session_id, text, mode, source, assignment_id, host_id, '
          'draft_revision, expected_turn_id, expected_revision, attachments, origin) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            actionId,
            action.sessionId,
            action.text,
            action.mode,
            recordedSource,
            action.assignmentId,
            action.hostId,
            action.draftRevision,
            action.expectedTurnId,
            action.expectedRevision,
            jsonEncode(action.attachments),
            action.origin,
          ],
        );
        return null;
      });
      if (gate != null) return gate;
    } catch (error) {
      AppLogger.instance.w(
        '统一动作登记失败 actionId=$actionId kind=${error.runtimeType}',
        tag: 'Worker',
      );
      return SubmitResult(
        status: SubmitResultStatus.unknown,
        actionId: actionId,
        reason: 'reserve-failed',
        duplicate: true,
        message: '尚未确认提交结果，请保留原文并核对原动作',
      );
    }

    return _dispatch(actionId, action.fingerprint, sender);
  }

  Future<SubmitResult> _dispatch(
    String actionId,
    String fingerprint,
    BoundActionSender sender,
  ) async {
    final rows = await db
        .customSelect(
          'SELECT action_id, fingerprint, request_id, status, placement '
          'FROM bound_action_deliveries WHERE action_id = ?',
          variables: <Variable<Object>>[Variable<String>(actionId)],
        )
        .get();
    if (rows.length != 1) {
      return SubmitResult(
        status: SubmitResultStatus.unknown,
        actionId: actionId,
        reason: 'delivery-row-missing',
      );
    }
    final row = rows.single;
    final String statusWire = row.read<String>('status');
    if (statusWire != 'pending') {
      final SubmitResultStatus status = SubmitResultStatus.values.firstWhere(
        (SubmitResultStatus value) => value.name == statusWire,
        orElse: () => SubmitResultStatus.unknown,
      );
      return SubmitResult(
        status: status == SubmitResultStatus.rejected
            ? SubmitResultStatus.unknown
            : status,
        actionId: actionId,
        requestId: row.read<String?>('request_id'),
        duplicate: true,
        conflict: row.read<String>('fingerprint') != fingerprint,
        reason: row.read<String>('fingerprint') != fingerprint
            ? 'conflicting-action'
            : status == SubmitResultStatus.queued
            ? 'queued'
            : status == SubmitResultStatus.started
            ? 'started'
            : 'unknown',
      );
    }
    DeliveryPlacement placement = DeliveryPlacement.unknown;
    final BoundAction originalAction;
    try {
      final actions = await db
          .customSelect(
            'SELECT p.action_id, p.session_id, p.text, p.mode, '
            'COALESCE(d.source, p.source) AS source, '
            'p.assignment_id, p.host_id, p.draft_revision, p.expected_turn_id, '
            'p.expected_revision, p.attachments, p.origin '
            'FROM bound_action_payloads p '
            'LEFT JOIN bound_action_deliveries d ON d.action_id = p.action_id '
            'WHERE p.action_id = ?',
            variables: <Variable<Object>>[Variable<String>(actionId)],
          )
          .get();
      if (actions.length != 1) throw const UnconfirmedSubmission();
      final stored = actions.single;
      originalAction = BoundAction(
        actionId: stored.read<String>('action_id'),
        sessionId: stored.read<String>('session_id'),
        text: stored.read<String>('text'),
        mode: stored.read<String>('mode'),
        source: stored.read<String?>('source'),
        assignmentId: stored.read<String?>('assignment_id'),
        hostId: stored.read<String?>('host_id'),
        draftRevision: stored.read<String?>('draft_revision'),
        expectedTurnId: stored.read<String?>('expected_turn_id'),
        expectedRevision: stored.read<String?>('expected_revision'),
        attachments: const <String>[],
        origin: stored.read<String?>('origin'),
      );
      final List<Object?> attachments =
          jsonDecode(stored.read<String>('attachments')) as List<Object?>;
      final BoundAction restored = BoundAction(
        actionId: originalAction.actionId,
        sessionId: originalAction.sessionId,
        text: originalAction.text,
        mode: originalAction.mode,
        source: originalAction.source,
        assignmentId: originalAction.assignmentId,
        hostId: originalAction.hostId,
        draftRevision: originalAction.draftRevision,
        expectedTurnId: originalAction.expectedTurnId,
        expectedRevision: originalAction.expectedRevision,
        attachments: <String>[
          for (final Object? item in attachments) item.toString(),
        ],
        origin: originalAction.origin,
      );
      final DeliveryPlacement result = await sender(restored);
      placement = result;
    } catch (error) {
      if (error is UnconfirmedSubmission) {
        return SubmitResult(
          status: SubmitResultStatus.unknown,
          actionId: actionId,
          reason: 'payload-missing',
          message: '尚未确认送达，原动作已锁定，请核对后再继续',
        );
      }
      if (error is BoundActionRejectedException || error is StateError) {
        await _finishUnknown(
          actionId,
          error.runtimeType.toString(),
          releaseClaim: true,
        );
        return SubmitResult(
          status: SubmitResultStatus.rejected,
          actionId: actionId,
          reason: error.runtimeType.toString(),
          retryable: true,
          message: '明确拒绝或证实未送达，请保留原文纠正后再发',
        );
      }
      await _finishUnknown(actionId, error.runtimeType.toString());
      return SubmitResult(
        status: SubmitResultStatus.unknown,
        actionId: actionId,
        reason: error.runtimeType.toString(),
        retryable: false,
        message: '尚未确认送达，原动作已锁定，请核对后再继续',
      );
    }
    final SubmitResultStatus status = switch (placement) {
      DeliveryPlacement.nextStep ||
      DeliveryPlacement.claimed => SubmitResultStatus.started,
      DeliveryPlacement.nextTurn => SubmitResultStatus.queued,
      DeliveryPlacement.absent ||
      DeliveryPlacement.unknown => SubmitResultStatus.unknown,
    };
    try {
      await db.transaction(() async {
        final changed = await db.customUpdate(
          'UPDATE bound_action_deliveries SET status = ?, placement = ? '
          'WHERE action_id = ? AND fingerprint = ? AND status = ?',
          variables: <Variable<Object>>[
            Variable<String>(status.name),
            Variable<String>(placement.wire),
            Variable<Object>(actionId),
            Variable<String>(fingerprint),
            Variable<Object>('pending'),
          ],
        );
        if (changed != 1) throw const UnconfirmedSubmission();
        if (status != SubmitResultStatus.unknown) {
          await _resolveLedger(actionId, status: 'committed');
        }
      });
    } catch (_) {
      return _finishUnknown(actionId, 'receipt-write-failed:${status.name}');
    }
    return SubmitResult(
      status: status,
      actionId: actionId,
      requestId: actionId,
      reason: status == SubmitResultStatus.unknown ? placement.wire : null,
      retryable: false,
      message: status == SubmitResultStatus.unknown
          ? '尚未确认送达，原动作已锁定，请核对后再继续'
          : null,
    );
  }

  Future<SubmitResult> _finishUnknown(
    String actionId,
    String reason, {
    bool releaseClaim = false,
  }) async {
    try {
      await db.transaction(() async {
        await db.customUpdate(
          'UPDATE bound_action_deliveries SET status = ?, placement = ? '
          'WHERE action_id = ? AND status = ?',
          variables: <Variable<Object>>[
            Variable<String>(releaseClaim ? 'rejected' : 'unknown'),
            Variable<Object>(reason),
            Variable<String>(actionId),
            Variable<String>('pending'),
          ],
        );
        if (releaseClaim) {
          await _resolveLedger(actionId, status: 'failed');
        }
      });
    } catch (_) {}
    return SubmitResult(
      status: SubmitResultStatus.unknown,
      actionId: actionId,
      reason: reason,
      message: '尚未确认送达，原动作已锁定，请核对后再继续',
    );
  }

  SubmitResult _resultOf(String status, String actionId) {
    if (status == 'committed' || status == 'failed') {
      return SubmitResult(
        status: SubmitResultStatus.rejected,
        actionId: actionId,
        reason: 'duplicate-action',
        duplicate: true,
        conflict: true,
        message: '同一动作不能重复投递',
      );
    }
    if (status == 'pending') {
      return SubmitResult(
        status: SubmitResultStatus.unknown,
        actionId: actionId,
        reason: 'reservation-pending',
        duplicate: true,
        message: '原动作尚未确认送达，请核对后再继续',
      );
    }
    final SubmitResultStatus? prior = switch (status) {
      'queued' => SubmitResultStatus.queued,
      'started' => SubmitResultStatus.started,
      'accepted' => SubmitResultStatus.accepted,
      'unknown' => SubmitResultStatus.unknown,
      _ => null,
    };
    if (prior != null) {
      return SubmitResult(
        status: prior,
        actionId: actionId,
        requestId: actionId,
        reason: prior == SubmitResultStatus.unknown ? 'unknown' : null,
        duplicate: true,
        message: prior == SubmitResultStatus.unknown
            ? '原动作尚未确认送达，请核对后再继续'
            : null,
      );
    }
    return SubmitResult(
      status: SubmitResultStatus.unknown,
      actionId: actionId,
      reason: 'duplicate-action',
      duplicate: true,
      message: '原动作未留可查状态，请核对后再继续',
    );
  }

  Future<SubmitResult> lookup(String actionId) async {
    final String clean = actionId.trim();
    final rows = await db
        .customSelect(
          'SELECT action_id, fingerprint, session_id, request_id, status, placement, source '
          'FROM bound_action_deliveries WHERE action_id = ?',
          variables: <Variable<Object>>[Variable<String>(clean)],
        )
        .get();
    if (rows.isEmpty) {
      return SubmitResult(
        status: SubmitResultStatus.rejected,
        actionId: clean,
        reason: 'proven-absent',
      );
    }
    final row = rows.single;
    final SubmitResultStatus status = SubmitResultStatus.values.firstWhere(
      (SubmitResultStatus value) => value.name == row.read<String>('status'),
      orElse: () => SubmitResultStatus.unknown,
    );
    return SubmitResult(
      status: status,
      actionId: row.read<String>('action_id'),
      requestId: row.read<String?>('request_id'),
      reason: row.read<String?>('placement'),
    );
  }

  /// 收到新的送达证据后，把未决动作收场（只允许从 pending/unknown 前移）。
  Future<SubmitResult> settle(
    String actionId, {
    required SubmitResultStatus status,
    String? placement,
  }) async {
    final String clean = actionId.trim();
    if (clean.isEmpty ||
        (status != SubmitResultStatus.started &&
            status != SubmitResultStatus.queued &&
            status != SubmitResultStatus.accepted)) {
      return lookup(clean);
    }
    try {
      await db.transaction(() async {
        final changed = await db.customUpdate(
          'UPDATE bound_action_deliveries SET status = ?, placement = ? '
          'WHERE action_id = ? AND status IN (?, ?)',
          variables: <Variable<Object>>[
            Variable<String>(status.name),
            Variable<Object>(placement ?? status.name),
            Variable<String>(clean),
            Variable<String>('pending'),
            Variable<String>('unknown'),
          ],
        );
        if (changed == 1) {
          await _resolveLedger(clean, status: 'committed');
        }
      });
    } catch (_) {
      // 收场失败保持未决，等待下一次核对。
    }
    return lookup(clean);
  }

  /// 列出某来源（及可选主机身份）下尚未确认收场的动作。
  Future<List<BoundActionOpenRecord>> openActions({
    required String source,
    String? hostId,
  }) async {
    final bool hasHost = hostId != null && hostId.isNotEmpty;
    final rows = await db
        .customSelect(
          'SELECT d.action_id, d.session_id, d.status, d.source, p.host_id, '
          'p.draft_revision, p.text '
          'FROM bound_action_deliveries d '
          'JOIN bound_action_payloads p ON p.action_id = d.action_id '
          'WHERE d.source = ? AND d.status IN (?, ?)'
          '${hasHost ? ' AND p.host_id = ?' : ''}',
          variables: <Variable<Object>>[
            Variable<String>(source),
            Variable<String>('pending'),
            Variable<String>('unknown'),
            if (hasHost) Variable<String>(hostId),
          ],
        )
        .get();
    return <BoundActionOpenRecord>[
      for (final row in rows)
        BoundActionOpenRecord(
          actionId: row.read<String>('action_id'),
          sessionId: row.read<String>('session_id'),
          status: row.read<String>('status'),
          source: row.read<String>('source'),
          text: row.read<String>('text'),
          hostId: row.read<String?>('host_id'),
          draftRevision: row.read<String?>('draft_revision'),
        ),
    ];
  }

  Future<void> _resolveLedger(String actionId, {required String status}) async {
    final String next = status;
    await db.customUpdate(
      'UPDATE write_ledger_partner SET status = ? '
      'WHERE operation_id = ? AND status = ?',
      variables: <Variable<Object>>[
        Variable<String>(next),
        Variable<String>('$_operationPrefix$actionId'),
        Variable<String>('pending'),
      ],
    );
    await db.customUpdate(
      'UPDATE write_ledger_partner SET status = ? '
      'WHERE operation_id = ? AND status = ?',
      variables: <Variable<Object>>[
        Variable<String>(next),
        Variable<String>('assignment-followup:v1:$actionId'),
        Variable<String>('pending'),
      ],
    );
  }
}
