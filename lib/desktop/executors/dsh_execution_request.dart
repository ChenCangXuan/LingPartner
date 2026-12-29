import 'package:dsh_client/dsh_client.dart';

import 'dsh_execution_models.dart';

/// Foreground-safe execution input.
///
/// Only allow-listed action fields are read. Unknown fields, including a URL,
/// token, credential or filesystem path, are ignored rather than forwarded.
final class DshForegroundRequest {
  const DshForegroundRequest._({
    required this.action,
    this.sessionId,
    this.cursor,
    this.throughSeq,
    this.beforeSeq,
    this.expectedTurn,
    this.text,
    this.requestId,
    this.itemId,
    this.approvalDecision,
    this.capability = DshExecutionCapability.readOnly,
    this.answers = const [],
    this.confirmed = false,
  });

  factory DshForegroundRequest.parse(Object? value) {
    final row = value is Map
        ? value.map((key, item) => MapEntry(key.toString(), item))
        : const <String, Object?>{};
    final action = row['action'];
    if (action is! String ||
        !const {
          'list',
          'history',
          'follow',
          'queue',
          'steer',
          'update-queue',
          'cancel-session',
          'stop-turn',
          'approval',
          'question',
        }.contains(action)) {
      throw const DshExecutionException(
        'invalid-request',
        'The foreground action is not supported.',
      );
    }

    String? string(String key) {
      final value = row[key];
      if (value == null) return null;
      if (value is! String) {
        throw DshExecutionException(
          'invalid-request',
          'The field $key has an invalid type.',
        );
      }
      return value;
    }

    int? integer(String key) {
      final value = row[key];
      if (value == null) return null;
      if (value is! int) {
        throw DshExecutionException(
          'invalid-request',
          'The field $key has an invalid type.',
        );
      }
      return value;
    }

    final decision = switch (string('approvalDecision')) {
      null => null,
      'allow-once' => ApprovalDecision.allowOnce,
      'allow-session' => ApprovalDecision.allowSession,
      'reject' => ApprovalDecision.reject,
      _ => throw const DshExecutionException(
        'invalid-request',
        'The approval decision is invalid.',
      ),
    };
    final capability = switch (string('capability')) {
      null => DshExecutionCapability.readOnly,
      'read-only' => DshExecutionCapability.readOnly,
      'answer' => DshExecutionCapability.answer,
      'control' => DshExecutionCapability.control,
      _ => throw const DshExecutionException(
        'invalid-request',
        'The follow capability is invalid.',
      ),
    };
    final rawAnswers = row['answers'];
    if (rawAnswers != null && rawAnswers is! List) {
      throw const DshExecutionException(
        'invalid-request',
        'The answers field is invalid.',
      );
    }
    final answers = <QuestionAnswer>[];
    for (final raw in rawAnswers is List ? rawAnswers : const []) {
      final answer = raw is Map
          ? raw.map((key, item) => MapEntry(key.toString(), item))
          : const <String, Object?>{};
      final id = answer['id'];
      final selected = answer['selected'];
      final custom = answer['custom'];
      if (id is! String ||
          (selected != null && selected is! List) ||
          (custom != null && custom is! String)) {
        throw const DshExecutionException(
          'invalid-request',
          'An answer is invalid.',
        );
      }
      answers.add(
        QuestionAnswer(
          id,
          selected: selected is List
              ? selected.whereType<String>().toList(growable: false)
              : const [],
          custom: custom as String?,
        ),
      );
    }
    return DshForegroundRequest._(
      action: action,
      sessionId: string('sessionId'),
      cursor: string('cursor'),
      throughSeq: integer('throughSeq'),
      beforeSeq: integer('beforeSeq'),
      expectedTurn: integer('expectedTurn'),
      text: string('text'),
      requestId: string('requestId'),
      itemId: string('itemId'),
      approvalDecision: decision,
      capability: capability,
      answers: List<QuestionAnswer>.unmodifiable(answers),
      confirmed: row['confirmed'] == true,
    );
  }

  final String action;
  final String? sessionId;
  final String? cursor;
  final int? throughSeq;
  final int? beforeSeq;
  final int? expectedTurn;
  final String? text;
  final String? requestId;
  final String? itemId;
  final ApprovalDecision? approvalDecision;
  final DshExecutionCapability capability;
  final List<QuestionAnswer> answers;
  final bool confirmed;
}
