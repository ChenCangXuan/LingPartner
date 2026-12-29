/// 专业经验的来源判定、独立证据晋升、范围可见性、临时覆盖、待核与撤回。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../data/db/databases.dart';
import '../data/lead_domain_schema.dart';
import '../data/lead_duty_practice_store.dart';
import '../domain/lead_duty_models.dart';
import '../domain/lead_models.dart';

typedef PracticeRetractionMarker = Future<List<String>> Function(
  Practice practice,
);

final class LeadPracticeService {
  LeadPracticeService(
    PartnerDatabase database,
    LeadScope scope, {
    DateTime Function()? clock,
    this.onRetracted,
  }) : _database = database,
       _clock = clock ?? DateTime.now,
       _store = LeadDutyPracticeStore(database, scope);

  final PartnerDatabase _database;
  final DateTime Function() _clock;
  final LeadDutyPracticeStore _store;
  final PracticeRetractionMarker? onRetracted;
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

  static String _visibility(String raw) {
    final String value = raw.trim().toLowerCase();
    return value == 'shared' || value == 'public' ? value : 'scope';
  }

  static bool _audienceMatches(String? allowed, String? requested) {
    final String raw = allowed?.trim() ?? '';
    if (raw.isEmpty) return true;
    final String audience = requested?.trim().toLowerCase() ?? '';
    if (audience.isEmpty) return false;
    final Set<String> tokens = raw
        .toLowerCase()
        .split(RegExp(r'[,;\s]+'))
        .where((String item) => item.isNotEmpty)
        .toSet();
    return tokens.contains('*') ||
        tokens.contains('all') ||
        tokens.contains('public') ||
        tokens.contains(audience);
  }

  static bool _visibleTo(
    Practice practice, {
    required String requestingScope,
    String? audience,
  }) {
    final String visibility = _visibility(practice.visibilityScope);
    if (visibility == 'scope' &&
        practice.scope.trim() != requestingScope.trim()) {
      return false;
    }
    return _audienceMatches(practice.allowedAudience, audience);
  }

  static String _requestingScope(String? scope) {
    final String cleaned = scope?.trim() ?? '';
    return cleaned.isEmpty ? 'default' : cleaned;
  }

  static String? _clean(String? raw) {
    final String value = raw?.trim() ?? '';
    return value.isEmpty ? null : value;
  }

  static bool _hasExplicitBasis(Practice practice) {
    if (practice.evidence.any(
      (PracticeEvidence entry) =>
          entry.isValid && entry.sourceRef.trim().isNotEmpty,
    )) {
      return true;
    }
    final String? reason = practice.reason?.trim();
    if (reason == null || reason.isEmpty) return false;
    const List<String> diagnostics = <String>[
      'context-changed:',
      'explicit-basis-missing',
      'verified-source-missing',
      'evidence-invalidated:',
      'review-expired',
      'retracted',
      'insufficient-independent-evidence',
    ];
    return !diagnostics.any(reason.startsWith);
  }

  static bool _hasVerifiedOriginal(Practice practice) => practice.evidence.any(
    (PracticeEvidence entry) =>
        entry.isValid && entry.sourceRef.trim().isNotEmpty,
  );

  static bool _meetsPromotion(Practice practice, DateTime at) {
    if (practice.needsReview) return false;
    final DateTime? review = practice.reviewAt;
    if (review != null && !review.isAfter(at)) return false;
    return switch (practice.origin) {
      PracticeOrigin.explicitRule => _hasExplicitBasis(practice),
      PracticeOrigin.verifiedConclusion => _hasVerifiedOriginal(practice),
      PracticeOrigin.observed => practice.independentEvidence >= 2,
    };
  }

  static String? _promotionBlock(Practice practice, DateTime at) {
    final DateTime? review = practice.reviewAt;
    if (review != null && !review.isAfter(at)) return 'review-expired';
    return switch (practice.origin) {
      PracticeOrigin.explicitRule =>
        _hasExplicitBasis(practice) ? null : 'explicit-basis-missing',
      PracticeOrigin.verifiedConclusion =>
        _hasVerifiedOriginal(practice) ? null : 'verified-source-missing',
      PracticeOrigin.observed => null,
    };
  }

  /// 观察一次做法；同一证据重复转述只记转发，不新增独立证据。
  Future<PracticeObservationResult> observePractice({
    required String leadId,
    required String subject,
    required String valueRef,
    required int value,
    required String evidenceRef,
    required String occurrenceRef,
    required String sourceRef,
    String? matterRef,
    String scope = 'default',
    String visibilityScope = 'scope',
    String? allowedAudience,
    PracticeOrigin origin = PracticeOrigin.observed,
    String? reason,
    DateTime? validFrom,
    DateTime? reviewAt,
    DateTime? now,
  }) async {
    final String lead = leadId.trim();
    final String cleanSubject = subject.trim();
    final String evidence = evidenceRef.trim();
    final String occurrence = occurrenceRef.trim();
    if (lead.isEmpty ||
        cleanSubject.isEmpty ||
        evidence.isEmpty ||
        occurrence.isEmpty) {
      return const PracticeObservationResult(
        practice: null,
        duplicateEvidence: false,
        forwarded: false,
      );
    }
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final String cleanScope = _clean(scope) ?? 'default';
    final String cleanVisibility = _visibility(visibilityScope);
    final String? cleanAudience = _clean(allowedAudience);
    final String? cleanReason = _clean(reason);
    final String cleanSource = sourceRef.trim();
    final String cleanMatter = _clean(matterRef) ?? occurrence;
    return _database.transaction(() async {
      final List<Practice> existing = await _store.practicesFor(
        leadId: lead,
        subject: cleanSubject,
      );
      for (final Practice entry in existing) {
        PracticeEvidence? prior;
        for (final PracticeEvidence candidate in entry.evidence) {
          if (candidate.evidenceRef == evidence) {
            prior = candidate;
            break;
          }
        }
        if (prior == null) continue;
        await _store.markEvidenceForwarded(
          entry.practiceId,
          evidence,
          prior.forwarded + 1,
        );
        return PracticeObservationResult(
          practice: await _store.readPractice(entry.practiceId),
          duplicateEvidence: true,
          forwarded: true,
        );
      }
      Practice? candidate;
      for (final Practice entry in existing) {
        if (entry.status == PracticeStatus.candidate) {
          candidate = entry;
          break;
        }
      }
      if (candidate == null) {
        final bool explicitReady =
            origin == PracticeOrigin.explicitRule &&
            (cleanSource.isNotEmpty || cleanReason != null);
        String? initialReason = cleanReason;
        bool needsReview = false;
        if (origin == PracticeOrigin.explicitRule && !explicitReady) {
          needsReview = true;
          initialReason = 'explicit-basis-missing';
        } else if (origin == PracticeOrigin.verifiedConclusion &&
            cleanSource.isEmpty) {
          needsReview = true;
          initialReason = 'verified-source-missing';
        }
        candidate = Practice(
          practiceId:
              'prc-${_digest('$lead|$cleanSubject|$cleanScope|${validFrom ?? stamp}')}',
          leadId: lead,
          subject: cleanSubject,
          valueRef: valueRef.trim(),
          value: value,
          scope: cleanScope,
          evidence: const <PracticeEvidence>[],
          validFrom: (validFrom ?? stamp).toUtc(),
          reviewAt: reviewAt?.toUtc(),
          status: explicitReady
              ? PracticeStatus.active
              : PracticeStatus.candidate,
          origin: origin,
          visibilityScope: cleanVisibility,
          allowedAudience: cleanAudience,
          needsReview: needsReview,
          reason: initialReason,
          createdAt: stamp,
          updatedAt: stamp,
        );
        await _store.insertPractice(candidate);
      }
      await _store.insertEvidence(
        candidate.practiceId,
        PracticeEvidence(
          evidenceRef: evidence,
          occurrenceRef: occurrence,
          sourceRef: cleanSource,
          forwarded: 0,
          matterRef: cleanMatter,
          createdAt: stamp,
        ),
      );
      return PracticeObservationResult(
        practice: await _store.readPractice(candidate.practiceId),
        duplicateEvidence: false,
        forwarded: false,
      );
    });
  }

  /// 晋升门禁：长期规则/核实原件按来源规则，普通做法需两个不同事项的独立证据。
  Future<PracticePromotionResult> checkPromotion({
    required String leadId,
    required String subject,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final List<Practice> practices = await _store.practicesFor(
      leadId: leadId.trim(),
      subject: subject.trim(),
    );
    Practice? candidate;
    Practice? active;
    for (final Practice entry in practices) {
      if (entry.status == PracticeStatus.candidate && candidate == null) {
        candidate = entry;
      } else if (entry.status == PracticeStatus.active && active == null) {
        active = entry;
      }
    }
    final Practice? target = candidate ?? active;
    if (target == null) {
      for (final Practice entry in practices) {
        if (entry.status == PracticeStatus.revoked) {
          return PracticePromotionResult(
            practice: entry,
            promoted: false,
            independentEvidence: entry.independentEvidence,
            duplicateEvidence: entry.evidence.fold<int>(
              0,
              (int sum, PracticeEvidence item) => sum + item.forwarded,
            ),
            reason: entry.reason,
          );
        }
      }
      return const PracticePromotionResult(
        practice: null,
        promoted: false,
        independentEvidence: 0,
        duplicateEvidence: 0,
      );
    }
    final int duplicates = target.evidence.fold<int>(
      0,
      (int sum, PracticeEvidence entry) => sum + entry.forwarded,
    );
    final DateTime stamp = (now ?? _clock()).toUtc();
    bool promoted = false;
    Practice updated = target;
    if (target.status == PracticeStatus.candidate) {
      if (_meetsPromotion(target, stamp)) {
        await _store.updatePracticeStatus(
          target.practiceId,
          PracticeStatus.active,
          stamp,
          needsReview: false,
          clearReason: true,
        );
        promoted = true;
      } else {
        final String? reason = _promotionBlock(target, stamp);
        if (reason != null &&
            (!target.needsReview || target.reason != reason)) {
          await _store.updatePracticeStatus(
            target.practiceId,
            PracticeStatus.candidate,
            stamp,
            needsReview: true,
            reason: reason,
          );
        }
      }
    }
    final Practice? refreshed = await _store.readPractice(target.practiceId);
    updated = refreshed ?? updated;
    return PracticePromotionResult(
      practice: updated,
      promoted: promoted,
      independentEvidence: updated.independentEvidence,
      duplicateEvidence: duplicates,
      reason: updated.needsReview ? updated.reason : null,
    );
  }

  /// 标记一条证据失效；剩余证据不再满足来源规则时已晋升经验退回候选并标待核。
  Future<Practice?> invalidateEvidence({
    required String practiceId,
    required String evidenceRef,
    String? reason,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final String id = practiceId.trim();
    final String ref = evidenceRef.trim();
    final Practice? current = await _store.readPractice(id);
    if (current == null) return null;
    if (!current.evidence.any((PracticeEvidence e) => e.evidenceRef == ref)) {
      return current;
    }
    final DateTime stamp = (now ?? _clock()).toUtc();
    final String detail = _clean(reason) ?? 'invalidated';
    await _store.invalidateEvidence(id, ref, reason: detail, now: stamp);
    Practice updated = (await _store.readPractice(id)) ?? current;
    if (updated.status == PracticeStatus.active ||
        updated.status == PracticeStatus.candidate) {
      if (!_meetsPromotion(updated, stamp)) {
        final String notice = 'evidence-invalidated:$detail';
        await _store.updatePracticeStatus(
          id,
          PracticeStatus.candidate,
          stamp,
          needsReview: true,
          reason: notice,
        );
        updated = (await _store.readPractice(id)) ?? updated;
      }
    }
    return updated;
  }

  /// 临时指示只作用本次；不写长期做法，也不写入伙伴人格偏好。
  Future<PracticeOverride> overrideForOccurrence({
    required String leadId,
    required String subject,
    required String occurrenceRef,
    required int value,
    required String valueRef,
    LeadPersonaPreferenceSink? personaPreferenceSink,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final PracticeOverride override = PracticeOverride(
      leadId: leadId.trim(),
      subject: subject.trim(),
      occurrenceRef: occurrenceRef.trim(),
      value: value,
      valueRef: valueRef.trim(),
    );
    await _store.writeOverride(override, (now ?? _clock()).toUtc());
    return override;
  }

  /// 年度或模板版本变化：仅替代同 scope 的旧版本，新标准立即启用。
  Future<Practice?> supersedeWithStandard({
    required String leadId,
    required String subject,
    required String valueRef,
    required int value,
    required DateTime validFrom,
    String scope = 'default',
    String visibilityScope = 'scope',
    String? allowedAudience,
    PracticeOrigin origin = PracticeOrigin.explicitRule,
    DateTime? now,
  }) async {
    final String lead = leadId.trim();
    final String cleanSubject = subject.trim();
    if (lead.isEmpty || cleanSubject.isEmpty) return null;
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final DateTime effective = validFrom.toUtc();
    final String cleanScope = _clean(scope) ?? 'default';
    return _database.transaction(() async {
      final List<Practice> existing = await _store.practicesFor(
        leadId: lead,
        subject: cleanSubject,
      );
      String? supersedes;
      for (final Practice entry in existing) {
        if (entry.scope.trim() != cleanScope) continue;
        if (entry.status == PracticeStatus.active ||
            entry.status == PracticeStatus.candidate) {
          supersedes ??= entry.practiceId;
          await _store.updatePracticeStatus(
            entry.practiceId,
            PracticeStatus.superseded,
            stamp,
          );
        }
      }
      final Practice next = Practice(
        practiceId:
            'prc-${_digest('$lead|$cleanSubject|$cleanScope|$effective|$value|$stamp')}',
        leadId: lead,
        subject: cleanSubject,
        valueRef: valueRef.trim(),
        value: value,
        scope: cleanScope,
        evidence: const <PracticeEvidence>[],
        validFrom: effective,
        status: PracticeStatus.active,
        supersedes: supersedes,
        origin: origin,
        visibilityScope: _visibility(visibilityScope),
        allowedAudience: _clean(allowedAudience),
        createdAt: stamp,
        updatedAt: stamp,
      );
      await _store.insertPractice(next);
      return _store.readPractice(next.practiceId);
    });
  }

  Future<Practice?> effectiveStandardAt({
    required String leadId,
    required String subject,
    required DateTime at,
    String? requestingScope,
    String? audience,
  }) async {
    await _ensureSchema();
    final DateTime instant = at.toUtc();
    final String requested = _requestingScope(requestingScope);
    final List<Practice> practices = await _store.readablePracticesFor(
      leadId: leadId.trim(),
      subject: subject.trim(),
    );
    final List<Practice> valid = practices.where((Practice entry) {
      if (entry.status != PracticeStatus.active) return false;
      if (entry.validFrom.isAfter(instant)) return false;
      return _visibleTo(entry, requestingScope: requested, audience: audience);
    }).toList();
    if (valid.isEmpty) return null;
    valid.sort((Practice left, Practice right) {
      final int byFrom = right.validFrom.compareTo(left.validFrom);
      return byFrom != 0 ? byFrom : right.createdAt.compareTo(left.createdAt);
    });
    Practice chosen = valid.first;
    final DateTime? review = chosen.reviewAt;
    if (review != null && !review.isAfter(instant)) {
      final String reason = chosen.needsReview
          ? (chosen.reason ?? 'review-expired')
          : 'review-expired';
      if (!chosen.needsReview || chosen.reason != reason) {
        await _store.updatePracticeStatus(
          chosen.practiceId,
          chosen.status,
          instant,
          needsReview: true,
          reason: reason,
        );
        chosen =
            (await _store.readPractice(chosen.practiceId)) ??
            chosen.copyWith(needsReview: true, reason: reason);
      }
    }
    return chosen;
  }

  /// 对外计算前查当前事实；过期、待核、撤回都退回本次基线并标 needsReview。
  Future<PracticeTotal> calculateTotal({
    required String leadId,
    required String subject,
    required int people,
    required String occurrenceRef,
    required DateTime at,
    required int fallbackUnitValue,
    String? requestingScope,
    String? audience,
    LeadPersonaPreferenceSink? personaPreferenceSink,
  }) async {
    await _ensureSchema();
    final String lead = leadId.trim();
    final String cleanSubject = subject.trim();
    final String occurrence = occurrenceRef.trim();
    final PracticeOverride? override = await _store.readOverride(
      leadId: lead,
      subject: cleanSubject,
      occurrenceRef: occurrence,
    );
    if (override != null) {
      return PracticeTotal(
        total: people * override.value,
        unitValue: override.value,
        source: 'override',
        occurrenceRef: occurrence,
        reason: 'temporary-override',
      );
    }
    final Practice? standard = await effectiveStandardAt(
      leadId: lead,
      subject: cleanSubject,
      at: at,
      requestingScope: requestingScope,
      audience: audience,
    );
    if (standard != null) {
      if (standard.needsReview) {
        final String reason = standard.reason ?? 'practice-needs-review';
        return PracticeTotal(
          total: people * fallbackUnitValue,
          unitValue: fallbackUnitValue,
          source: 'needs-review:$reason',
          occurrenceRef: occurrence,
          needsReview: true,
          reason: reason,
        );
      }
      return PracticeTotal(
        total: people * standard.value,
        unitValue: standard.value,
        source: 'practice:${standard.practiceId}',
        occurrenceRef: occurrence,
      );
    }
    final DateTime instant = at.toUtc();
    final String requested = _requestingScope(requestingScope);
    final List<Practice> readable = await _store.readablePracticesFor(
      leadId: lead,
      subject: cleanSubject,
    );
    final List<Practice> blocked = readable.where((Practice entry) {
      if (entry.validFrom.isAfter(instant)) return false;
      if (!_visibleTo(entry, requestingScope: requested, audience: audience)) {
        return false;
      }
      return entry.status == PracticeStatus.revoked ||
          (entry.status != PracticeStatus.superseded && entry.needsReview);
    }).toList();
    if (blocked.isNotEmpty) {
      blocked.sort(
        (Practice left, Practice right) =>
            right.updatedAt.compareTo(left.updatedAt),
      );
      final Practice latest = blocked.first;
      final String reason =
          latest.reason ??
          (latest.status == PracticeStatus.revoked
              ? 'practice-retracted'
              : 'practice-needs-review');
      return PracticeTotal(
        total: people * fallbackUnitValue,
        unitValue: fallbackUnitValue,
        source: 'needs-review:$reason',
        occurrenceRef: occurrence,
        needsReview: true,
        reason: reason,
      );
    }
    return PracticeTotal(
      total: people * fallbackUnitValue,
      unitValue: fallbackUnitValue,
      source: 'base',
      occurrenceRef: occurrence,
    );
  }

  /// 年度、设备、模板、人员或配置版本变化先标待核，不盲用旧标准外发。
  Future<List<Practice>> markContextChanged({
    required String leadId,
    required String subject,
    required String contextKind,
    String? scope,
    DateTime? now,
  }) async {
    final String kind = contextKind.trim();
    if (kind.isEmpty) return const <Practice>[];
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final String notice = 'context-changed:$kind';
    final String? cleanScope = _clean(scope);
    final List<Practice> practices = await _store.practicesFor(
      leadId: leadId.trim(),
      subject: subject.trim(),
    );
    final List<Practice> changed = <Practice>[];
    for (final Practice entry in practices) {
      if (entry.status != PracticeStatus.active &&
          entry.status != PracticeStatus.candidate) {
        continue;
      }
      if (cleanScope != null && entry.scope.trim() != cleanScope) continue;
      if (entry.needsReview && entry.reason == notice) {
        changed.add(entry);
        continue;
      }
      await _store.updatePracticeStatus(
        entry.practiceId,
        entry.status,
        stamp,
        needsReview: true,
        reason: notice,
      );
      final Practice? updated = await _store.readPractice(entry.practiceId);
      if (updated != null) changed.add(updated);
    }
    return changed;
  }

  /// 当前值、证据来源摘要与 supersedes 链，供本人追问“为什么这样做”。
  Future<PracticeExplanation?> explainPractice(String practiceId) async {
    await _ensureSchema();
    final Practice? current = await _store.readPractice(practiceId.trim());
    if (current == null) return null;
    Practice head = current;
    final DateTime clock = _clock().toUtc();
    if (head.status == PracticeStatus.active &&
        head.reviewAt != null &&
        !head.reviewAt!.isAfter(clock)) {
      head = head.copyWith(
        needsReview: true,
        reason: head.reason ?? 'review-expired',
      );
    }
    final List<Practice> chain = <Practice>[head];
    final Set<String> seen = <String>{head.practiceId};
    String? next = head.supersedes;
    while (next != null && next.isNotEmpty && seen.add(next)) {
      final Practice? parent = await _store.readPractice(next);
      if (parent == null) break;
      chain.add(parent);
      next = parent.supersedes;
    }
    return PracticeExplanation(practice: head, chain: chain);
  }

  /// 删除错误经验并留持久化墓碑；旧证据再来只记转发，不复活。
  Future<PracticeRetractionResult?> retractPractice({
    required String practiceId,
    String? reason,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final String id = practiceId.trim();
    final Practice? current = await _store.readPractice(id);
    if (current == null) return null;
    final DateTime stamp = (now ?? _clock()).toUtc();
    final String? detail = _clean(reason);
    final String notice = detail == null ? 'retracted' : 'retracted:$detail';
    Practice revoked = current;
    if (current.status != PracticeStatus.revoked) {
      await _store.updatePracticeStatus(
        id,
        PracticeStatus.revoked,
        stamp,
        needsReview: true,
        reason: notice,
      );
      revoked = (await _store.readPractice(id)) ?? current;
    }
    PracticeRetractionResult result = PracticeRetractionResult(
      practice: revoked,
      impacts: <PracticeImpact>[
        PracticeImpact(
          practiceId: revoked.practiceId,
          subject: revoked.subject,
          valueRef: revoked.valueRef,
          status: revoked.status,
          reason: revoked.reason,
        ),
      ],
    );
    final PracticeRetractionMarker? marker = onRetracted;
    if (marker != null) {
      final List<String> affected = await marker(revoked);
      result = result.withDeliverables(affected);
    }
    return result;
  }

  Future<List<Practice>> practicesFor({
    required String leadId,
    required String subject,
    String? requestingScope,
    String? audience,
  }) async {
    await _ensureSchema();
    final String lead = leadId.trim();
    final String cleanSubject = subject.trim();
    if (requestingScope == null && audience == null) {
      return _store.practicesFor(leadId: lead, subject: cleanSubject);
    }
    final String requested = _requestingScope(requestingScope);
    final List<Practice> readable = await _store.readablePracticesFor(
      leadId: lead,
      subject: cleanSubject,
    );
    return <Practice>[
      for (final Practice entry in readable)
        if (_visibleTo(entry, requestingScope: requested, audience: audience))
          entry,
    ];
  }
}
