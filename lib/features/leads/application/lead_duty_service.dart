/// 长期义务的周期检查、到期跟进、重启重放与手动回执核销。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../data/db/databases.dart';
import '../data/lead_domain_schema.dart';
import '../data/lead_duty_practice_store.dart';
import '../domain/lead_duty_models.dart';
import '../domain/lead_models.dart';

final class LeadDutyService {
  LeadDutyService(
    PartnerDatabase database,
    LeadScope scope, {
    DateTime Function()? clock,
  }) : _database = database,
       _clock = clock ?? DateTime.now,
       _store = LeadDutyPracticeStore(database, scope);

  final PartnerDatabase _database;
  final DateTime Function() _clock;
  final LeadDutyPracticeStore _store;
  Future<void>? _schemaReady;

  Future<void> _ensureSchema() async {
    final Future<void>? existing = _schemaReady;
    if (existing != null) {
      await existing;
      return;
    }
    final Future<void> pending = LeadDomainSchema.ensure(_database);
    _schemaReady = pending;
    try {
      await pending;
    } on Object {
      _schemaReady = null;
      rethrow;
    }
  }

  static String _digest(String seed) =>
      sha256.convert(utf8.encode(seed)).toString().substring(0, 32);

  /// 登记一项长期约定，如每月底查回执；到点前不产生检查实例。
  Future<Duty?> watchReceipt({
    required String dutyId,
    required String leadId,
    required String ruleRef,
    required DateTime dueAt,
    String timeZone = '+08:00',
    String series = 'monthly',
    String? workRef,
    String condition = 'receipt-required',
    DateTime? now,
  }) async {
    final String cleanDuty = dutyId.trim();
    if (cleanDuty.isEmpty || leadId.trim().isEmpty || ruleRef.trim().isEmpty) {
      return null;
    }
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final DateTime dueUtc = dueAt.toUtc();
    final String occurrence = _periodKey(dueUtc, timeZone, series);
    final Duty duty = Duty(
      dutyId: cleanDuty,
      leadId: leadId.trim(),
      ruleRef: ruleRef.trim(),
      timeZone: timeZone,
      series: series,
      occurrence: occurrence,
      nextCheck: dueUtc,
      lastObserved: '',
      condition: condition,
      workRef: workRef,
      state: DutyState.active,
      createdAt: stamp,
      updatedAt: stamp,
    );
    await _store.insertDuty(duty);
    return _store.readDuty(cleanDuty);
  }

  /// 没有文件变化不等于已履行；只记观察事实，不核销当期。
  Future<Duty?> noteNoFileChange({
    required String dutyId,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final Duty? current = await _store.readDuty(dutyId);
    if (current == null) return null;
    await _store.updateDuty(
      dutyId,
      nextCheck: current.nextCheck,
      state: current.state,
      lastObserved: 'no-file-change',
      now: (now ?? _clock()).toUtc(),
    );
    return _store.readDuty(dutyId);
  }

  /// 到期检查：每个约定每一期只检查一次；重放同一期返回原结果、不重复跟进。
  Future<DutyEvaluationResult> evaluateDue({
    required String dutyId,
    required String occurrence,
    required String sourceVersion,
    required DateTime now,
    bool createFollowUp = true,
  }) async {
    await _ensureSchema();
    final DateTime stamp = now.toUtc();
    final Duty? duty = await _store.readDuty(dutyId);
    if (duty == null) {
      return const DutyEvaluationResult(
        outcome: DutyEvaluation.noChange,
        duplicate: false,
        inspected: false,
        createdFollowUp: false,
      );
    }
    final DutyOccurrence? existing = await _store.readOccurrence(
      dutyId,
      occurrence,
    );
    if (existing != null) {
      if (existing.state == DutyOccurrenceState.satisfied) {
        DateTime? next = duty.nextCheck;
        if (next != null && !stamp.isBefore(next)) {
          next = _nextDue(next, duty.timeZone, duty.series);
          await _store.updateDuty(
            dutyId,
            nextCheck: next,
            state: duty.state,
            lastObserved: 'receipt-verified',
            now: stamp,
          );
        }
        return DutyEvaluationResult(
          outcome: DutyEvaluation.noChange,
          duplicate: true,
          inspected: existing.inspected,
          createdFollowUp: false,
          nextCheck: next,
          occurrence: existing,
        );
      }
      return DutyEvaluationResult(
        outcome: DutyEvaluation.followUp,
        duplicate: true,
        inspected: existing.inspected,
        createdFollowUp: false,
        nextCheck: existing.nextCheck ?? duty.nextCheck,
        occurrence: existing,
      );
    }
    final DateTime? due = duty.nextCheck;
    if (due == null || stamp.isBefore(due)) {
      return DutyEvaluationResult(
        outcome: DutyEvaluation.noChange,
        duplicate: false,
        inspected: false,
        createdFollowUp: false,
        nextCheck: due,
      );
    }
    final DateTime next = _nextDue(due, duty.timeZone, duty.series);
    final bool hasReceipt = await _store.hasVerifiedReceipt(dutyId, occurrence);
    if (hasReceipt) {
      final DutyOccurrence satisfied = DutyOccurrence(
        dutyId: dutyId,
        occurrence: occurrence,
        state: DutyOccurrenceState.satisfied,
        inspected: true,
        sourceVersion: sourceVersion,
        followUpCount: 0,
        nextCheck: next,
        updatedAt: stamp,
      );
      await _store.writeOccurrence(satisfied);
      await _store.updateDuty(
        dutyId,
        nextCheck: next,
        state: duty.state,
        lastObserved: 'receipt-verified',
        now: stamp,
      );
      return DutyEvaluationResult(
        outcome: DutyEvaluation.noChange,
        duplicate: false,
        inspected: true,
        createdFollowUp: false,
        nextCheck: next,
        occurrence: satisfied,
      );
    }
    if (!createFollowUp) {
      return DutyEvaluationResult(
        outcome: DutyEvaluation.noChange,
        duplicate: false,
        inspected: false,
        createdFollowUp: false,
        nextCheck: due,
      );
    }
    final DutyOccurrence chasing = DutyOccurrence(
      dutyId: dutyId,
      occurrence: occurrence,
      state: DutyOccurrenceState.chasing,
      inspected: true,
      sourceVersion: sourceVersion,
      followUpCount: 1,
      nextCheck: next,
      updatedAt: stamp,
    );
    await _store.writeOccurrence(chasing);
    await _store.updateDuty(
      dutyId,
      nextCheck: next,
      state: duty.state,
      lastObserved: 'follow-up',
      now: stamp,
    );
    return DutyEvaluationResult(
      outcome: DutyEvaluation.followUp,
      duplicate: false,
      inspected: true,
      createdFollowUp: true,
      nextCheck: next,
      occurrence: chasing,
    );
  }

  /// 已核实的手动会话回执必须绑定该约定当期期次才核销。
  Future<DutyReceiptResult> registerVerifiedManualReceipt({
    required String dutyId,
    required String occurrence,
    String? sourceOccurrence,
    required String sourceSessionRef,
    String? receiptId,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final String cleanSession = sourceSessionRef.trim();
    if (cleanSession.isEmpty) {
      return const DutyReceiptResult(
        verified: false,
        reason: 'session-missing',
        receipt: null,
      );
    }
    final Duty? duty = await _store.readDuty(dutyId);
    if (duty == null) {
      return const DutyReceiptResult(
        verified: false,
        reason: 'duty-missing',
        receipt: null,
      );
    }
    final String boundOccurrence = sourceOccurrence?.trim() ?? '';
    if (boundOccurrence != occurrence.trim()) {
      return const DutyReceiptResult(
        verified: false,
        reason: 'occurrence-mismatch',
        receipt: null,
      );
    }
    final DateTime stamp = (now ?? _clock()).toUtc();
    final String id = receiptId?.trim().isNotEmpty == true
        ? receiptId!.trim()
        : 'rcpt-${_digest('$dutyId|$occurrence|$cleanSession')}';
    await _database.transaction(() async {
      await _store.insertReceipt(
        receiptId: id,
        dutyId: dutyId,
        occurrence: occurrence.trim(),
        sourceSessionRef: cleanSession,
        verified: true,
        now: stamp,
      );
      final DutyOccurrence? existing = await _store.readOccurrence(
        dutyId,
        occurrence.trim(),
      );
      await _store.writeOccurrence(
        DutyOccurrence(
          dutyId: dutyId,
          occurrence: occurrence.trim(),
          state: DutyOccurrenceState.satisfied,
          inspected: existing?.inspected ?? false,
          sourceVersion: existing?.sourceVersion ?? cleanSession,
          followUpCount: existing?.followUpCount ?? 0,
          nextCheck: existing?.nextCheck ?? duty.nextCheck,
          updatedAt: stamp,
        ),
      );
    });
    final List<DutyReceipt> receipts = await _store.receiptsForDuty(dutyId);
    DutyReceipt? saved;
    for (final DutyReceipt entry in receipts) {
      if (entry.receiptId == id) {
        saved = entry;
        break;
      }
    }
    return DutyReceiptResult(
      verified: true,
      reason: 'verified',
      receipt: saved,
    );
  }

  Future<DutySummary> summaryForDuty(String dutyId) async {
    await _ensureSchema();
    final Duty? duty = await _store.readDuty(dutyId);
    if (duty == null) {
      return const DutySummary(
        inspections: 0,
        unresolvedOccurrences: 0,
        chaseCount: 0,
        openReceipts: 0,
        nextCheckPresent: false,
      );
    }
    final List<DutyOccurrence> occurrences = await _store.occurrencesForDuty(
      dutyId,
    );
    int inspections = 0;
    int unresolved = 0;
    int chases = 0;
    int open = 0;
    for (final DutyOccurrence occurrence in occurrences) {
      if (occurrence.inspected) inspections++;
      chases += occurrence.followUpCount;
      final bool verified = await _store.hasVerifiedReceipt(
        dutyId,
        occurrence.occurrence,
      );
      if (occurrence.state != DutyOccurrenceState.satisfied && !verified) {
        unresolved++;
      }
      if (occurrence.state != DutyOccurrenceState.satisfied && !verified) {
        open++;
      }
    }
    return DutySummary(
      inspections: inspections,
      unresolvedOccurrences: unresolved,
      chaseCount: chases,
      openReceipts: open,
      nextCheckPresent: duty.nextCheck != null,
    );
  }

  String _periodKey(DateTime utc, String timeZone, String series) {
    final DateTime local = utc.add(_offsetOf(timeZone));
    if (series == 'monthly') {
      return '${local.year.toString().padLeft(4, '0')}-'
          '${local.month.toString().padLeft(2, '0')}';
    }
    return '${local.year.toString().padLeft(4, '0')}-'
        '${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
  }

  DateTime _nextDue(DateTime due, String timeZone, String series) {
    final Duration offset = _offsetOf(timeZone);
    final DateTime local = due.add(offset);
    if (series == 'monthly') {
      final DateTime nextLocal = DateTime.utc(
        local.year,
        local.month + 1,
        local.day,
        local.hour,
        local.minute,
        local.second,
        local.millisecond,
        local.microsecond,
      );
      return nextLocal.subtract(offset).toUtc();
    }
    return due.add(const Duration(days: 1));
  }

  Duration _offsetOf(String timeZone) {
    final RegExpMatch? match = RegExp(r'^([+-])(\d{2}):(\d{2})$')
        .firstMatch(timeZone.trim());
    if (match == null) return Duration.zero;
    final Duration value = Duration(
      hours: int.parse(match.group(2)!),
      minutes: int.parse(match.group(3)!),
    );
    return match.group(1) == '-' ? -value : value;
  }
}
