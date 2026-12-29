/// 问询状态机、同一业务动作合并、迟到回信寻址与按权限过滤可见内容。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../data/db/databases.dart';
import '../data/lead_consultation_store.dart';
import '../data/lead_dialogue_store.dart';
import '../data/lead_domain_schema.dart';
import '../data/lead_ownership_store.dart';
import '../domain/lead_dialogue_models.dart';
import '../domain/lead_models.dart';

final class LeadConsultationService {
  LeadConsultationService(
    PartnerDatabase database,
    LeadScope scope, {
    DateTime Function()? clock,
  }) : _database = database,
       _scope = scope,
       _clock = clock ?? DateTime.now,
       _store = LeadConsultationStore(database, scope),
       _grants = LeadDialogueStore(database, scope),
       _owners = LeadOwnershipStore(database, scope);

  final PartnerDatabase _database;
  final LeadScope _scope;
  final DateTime Function() _clock;
  final LeadConsultationStore _store;
  final LeadDialogueStore _grants;
  final LeadOwnershipStore _owners;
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

  Future<void> setLeadAccess(String leadId, ConsultationAccess access) async {
    await _ensureSchema();
    await _grants.writeGrant(leadId, access, _clock());
  }

  Future<ConsultationAccess> accessFor(String leadId) async {
    await _ensureSchema();
    final ConsultationAccess? grant = await _grants.readGrant(leadId);
    return grant ?? ConsultationAccess.restricted;
  }

  /// 发起问询。同一业务动作号只执行一次，同一工作同版本同问题同对象的
  /// 未结请求直接复用。
  Future<ConsultationAskResult> askLead({
    required String workId,
    required int rev,
    String? partId,
    required int executionGeneration,
    required String initiator,
    required String recipient,
    ConsultationKind kind = ConsultationKind.question,
    List<ConsultationOriginal> originals = const <ConsultationOriginal>[],
    List<ConsultationMaterial> materials = const <ConsultationMaterial>[],
    ConsultationVisibility visibility = ConsultationVisibility.private,
    DateTime? dueAt,
    required String actionId,
    String? questionKey,
    String? parentId,
    String? rootId,
    bool markDelivered = true,
    DateTime? now,
  }) async {
    final String action = actionId.trim();
    final String from = initiator.trim();
    final String to = recipient.trim();
    final String work = workId.trim();
    if (action.isEmpty ||
        from.isEmpty ||
        to.isEmpty ||
        work.isEmpty ||
        rev < 0) {
      return const ConsultationAskResult(
        consultation: null,
        duplicate: false,
        actionReused: false,
      );
    }
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final String key = (questionKey?.trim().isNotEmpty ?? false)
        ? questionKey!.trim()
        : _digest(
            originals.map((ConsultationOriginal entry) => entry.ref).join('|'),
          );
    return _database.transaction(() async {
      final String? previousRequestId = await _store.actionRequestId(action);
      if (previousRequestId != null) {
        final Consultation? prior = await _store.readConsultation(
          previousRequestId,
        );
        if (prior != null) {
          return ConsultationAskResult(
            consultation: prior,
            duplicate: true,
            actionReused: true,
          );
        }
      }
      final Consultation? existing = await _store.findOpenMatching(
        workId: work,
        rev: rev,
        recipient: to,
        questionKey: key,
      );
      if (existing != null) {
        await _store.recordAction(action, existing.requestId, stamp);
        return ConsultationAskResult(
          consultation: existing,
          duplicate: true,
          actionReused: false,
        );
      }
      final String requestId =
          'req-${_digest(jsonEncode(<Object?>[_scope.account, _scope.persona, work, rev, from, to, key, action]))}';
      final Consultation pending = Consultation(
        requestId: requestId,
        workId: work,
        rev: rev,
        partId: partId,
        executionGeneration: executionGeneration,
        initiator: from,
        recipient: to,
        parentId: parentId,
        rootId: rootId ?? parentId ?? requestId,
        kind: kind,
        originals: originals,
        materials: materials,
        visibility: visibility,
        state: ConsultationState.pendingSend,
        dueAt: dueAt,
        actionId: action,
        questionKey: key,
        createdAt: stamp,
        updatedAt: stamp,
      );
      await _store.insertConsultation(pending);
      await _store.recordAction(action, requestId, stamp);
      Consultation current = pending;
      if (markDelivered) {
        await _store.updateConsultationState(
          requestId,
          ConsultationState.delivered,
          stamp,
        );
        current = pending.copyWith(
          state: ConsultationState.delivered,
          updatedAt: stamp,
        );
      }
      return ConsultationAskResult(
        consultation: current,
        duplicate: false,
        actionReused: false,
      );
    });
  }

  /// 收件端接手请求：待送先记为已送达，再进入已接手。
  Future<ConsultationState?> acknowledge(
    String requestId, {
    DateTime? now,
  }) async {
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final Consultation? current = await _store.readConsultation(requestId);
    if (current == null) return null;
    if (current.state == ConsultationState.accepted) return current.state;
    var next = current.state;
    if (next == ConsultationState.pendingSend) {
      next = _advance(next, ConsultationState.delivered);
      if (next == ConsultationState.pendingSend) return null;
      await _store.updateConsultationState(
        requestId,
        ConsultationState.delivered,
        stamp,
      );
    }
    if (next != ConsultationState.delivered) return null;
    next = _advance(next, ConsultationState.accepted);
    if (next != ConsultationState.delivered) {
      await _store.updateConsultationState(
        requestId,
        ConsultationState.accepted,
        stamp,
      );
      return ConsultationState.accepted;
    }
    return null;
  }

  Future<ConsultationState?> requestNeedsMore(
    String requestId, {
    DateTime? now,
  }) async {
    await _ensureSchema();
    final Consultation? current = await _store.readConsultation(requestId);
    if (current == null) return null;
    if (current.state == ConsultationState.needsMore) return current.state;
    if (current.state != ConsultationState.accepted &&
        current.state != ConsultationState.replied) {
      return null;
    }
    await _store.updateConsultationState(
      requestId,
      ConsultationState.needsMore,
      (now ?? _clock()).toUtc(),
    );
    return ConsultationState.needsMore;
  }

  /// 答复按 (requestId, messageId) 幂等；迟到答复投给当前接手者。
  Future<ConsultationReplyResult> replyLead({
    required String requestId,
    required String messageId,
    required String byRef,
    required String bodyRef,
    bool restricted = false,
    List<ConsultationMaterial> attachments = const <ConsultationMaterial>[],
    bool terminal = true,
    String? toRef,
    DateTime? now,
  }) async {
    final String cleanMessageId = messageId.trim();
    final String cleanBodyRef = bodyRef.trim();
    if (cleanMessageId.isEmpty || cleanBodyRef.isEmpty) {
      return const ConsultationReplyResult(
        reply: null,
        state: ConsultationState.pendingSend,
        duplicate: false,
        conflict: true,
        conflictReason: 'message-id',
      );
    }
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    return _database.transaction(() async {
      final Consultation? current = await _store.readConsultation(requestId);
      if (current == null) {
        return const ConsultationReplyResult(
          reply: null,
          state: ConsultationState.pendingSend,
          duplicate: false,
          conflict: true,
          conflictReason: 'not-found',
        );
      }
      final ConsultationReply? prior = await _store.readReply(
        requestId,
        cleanMessageId,
      );
      if (prior != null) {
        final bool same =
            prior.bodyRef == cleanBodyRef &&
            prior.restricted == restricted &&
            prior.terminal == terminal;
        return ConsultationReplyResult(
          reply: prior,
          state: current.state,
          duplicate: same,
          conflict: !same,
          conflictReason: same ? null : 'message-conflict',
        );
      }
      if (current.state == ConsultationState.pendingSend ||
          current.state == ConsultationState.verified ||
          current.state == ConsultationState.cancelled) {
        return ConsultationReplyResult(
          reply: null,
          state: current.state,
          duplicate: false,
          conflict: true,
          conflictReason: 'state',
        );
      }
      ConsultationState next = current.state;
      if (next == ConsultationState.delivered) {
        next = ConsultationState.accepted;
        await _store.updateConsultationState(
          requestId,
          ConsultationState.accepted,
          stamp,
        );
      }
      if (next == ConsultationState.accepted ||
          next == ConsultationState.needsMore) {
        next = ConsultationState.replied;
        await _store.updateConsultationState(
          requestId,
          ConsultationState.replied,
          stamp,
        );
      }
      final LeadOwnerState? owner = await _owners.readOwnerState(
        current.workId,
      );
      final String target = toRef?.trim().isNotEmpty == true
          ? toRef!.trim()
          : owner?.ownerLeadId ?? current.initiator;
      final ConsultationReply reply = ConsultationReply(
        requestId: requestId,
        messageId: cleanMessageId,
        messageRef:
            'msg-${_digest('$requestId|$cleanMessageId|$cleanBodyRef')}',
        byRef: byRef.trim(),
        toRef: target,
        bodyRef: cleanBodyRef,
        restricted: restricted,
        attachments: attachments,
        terminal: terminal,
        createdAt: stamp,
      );
      await _store.insertReply(reply);
      return ConsultationReplyResult(
        reply: reply,
        state: next,
        duplicate: false,
        conflict: false,
        conflictReason: null,
      );
    });
  }

  Future<ConsultationState?> verify(String requestId, {DateTime? now}) async {
    await _ensureSchema();
    final Consultation? current = await _store.readConsultation(requestId);
    if (current == null) return null;
    if (current.state == ConsultationState.verified) return current.state;
    if (current.state != ConsultationState.replied) return null;
    await _store.updateConsultationState(
      requestId,
      ConsultationState.verified,
      (now ?? _clock()).toUtc(),
    );
    return ConsultationState.verified;
  }

  Future<ConsultationState?> cancel(String requestId, {DateTime? now}) async {
    await _ensureSchema();
    final Consultation? current = await _store.readConsultation(requestId);
    if (current == null) return null;
    if (current.state == ConsultationState.cancelled) return current.state;
    if (current.state.isTerminal) return null;
    await _store.updateConsultationState(
      requestId,
      ConsultationState.cancelled,
      (now ?? _clock()).toUtc(),
    );
    return ConsultationState.cancelled;
  }

  /// 按查看者当前权限投影问询；受限正文、标题、名单与附件只有获准者可见。
  Future<ConsultationView?> viewFor({
    required String requestId,
    required ConsultationAccess access,
  }) async {
    await _ensureSchema();
    final Consultation? request = await _store.readConsultation(requestId);
    if (request == null) return null;
    final List<ConsultationReply> replies = await _store.repliesFor(requestId);
    final bool privateRequest =
        request.visibility == ConsultationVisibility.private;
    final List<String> originalRefs = <String>[];
    final List<String> originalTitles = <String>[];
    bool hidden = false;
    for (final ConsultationOriginal original in request.originals) {
      final bool restricted = original.restricted || privateRequest;
      if (!restricted || access.canReadPrivateBody) {
        originalRefs.add(original.ref);
        final String? title = original.title;
        if (title != null) originalTitles.add(title);
      } else {
        hidden = true;
      }
    }
    final List<String> replyRefs = <String>[];
    for (final ConsultationReply reply in replies) {
      final bool restricted = reply.restricted || privateRequest;
      if (!restricted || access.canReadPrivateBody) {
        replyRefs.add(reply.messageRef);
      } else {
        hidden = true;
      }
    }
    final List<String> materialRefs = <String>[];
    final List<String> materialTitles = <String>[];
    final List<String> attachmentPreviews = <String>[];
    bool rosterShared = false;
    for (final ConsultationMaterial material in request.materials) {
      final bool restricted = material.restricted || privateRequest;
      final bool allowed =
          !restricted ||
          (material.kind == 'roster'
              ? access.canReadRestrictedRoster
              : material.kind == 'attachment'
              ? access.canReadRestrictedAttachments
              : access.canReadPrivateBody);
      if (!allowed) {
        hidden = true;
        continue;
      }
      materialRefs.add(material.ref);
      final String? title = material.title;
      if (title != null) materialTitles.add(title);
      if (material.kind == 'roster') rosterShared = true;
      if (material.kind == 'attachment') attachmentPreviews.add(material.ref);
    }
    for (final ConsultationReply reply in replies) {
      for (final ConsultationMaterial attachment in reply.attachments) {
        final bool restricted =
            attachment.restricted || privateRequest || reply.restricted;
        final bool allowed =
            !restricted ||
            (attachment.kind == 'roster'
                ? access.canReadRestrictedRoster
                : access.canReadRestrictedAttachments);
        if (!allowed) {
          hidden = true;
          continue;
        }
        if (attachment.kind == 'attachment') {
          attachmentPreviews.add(attachment.ref);
        }
        if (attachment.kind == 'roster') rosterShared = true;
      }
    }
    return ConsultationView(
      requestId: request.requestId,
      state: request.state,
      visibleOriginalRefs: originalRefs,
      visibleOriginalTitles: originalTitles,
      visibleReplyRefs: replyRefs,
      visibleMaterialRefs: materialRefs,
      visibleMaterialTitles: materialTitles,
      visibleAttachmentPreviews: attachmentPreviews,
      rosterShared: rosterShared,
      awaitingAccessVisible:
          hidden && (request.state.isOpen || replies.isNotEmpty),
    );
  }

  Future<List<Consultation>> consultationsForWork(String workId) async {
    await _ensureSchema();
    return _store.consultationsForWork(workId);
  }

  Future<List<Consultation>> openConsultationsForLead(String leadId) async {
    await _ensureSchema();
    return _store.openConsultationsForLead(leadId);
  }

  Future<List<ConsultationReply>> repliesFor(String requestId) async {
    await _ensureSchema();
    return _store.repliesFor(requestId);
  }

  Future<int> countTerminalReplies(String requestId) async {
    await _ensureSchema();
    return _store.countTerminalReplies(requestId);
  }

  Future<int> countExecutedActions() async {
    await _ensureSchema();
    return _store.countActions();
  }

  ConsultationState _advance(ConsultationState from, ConsultationState to) {
    final Set<ConsultationState> allowed = switch (from) {
      ConsultationState.pendingSend => const <ConsultationState>{
        ConsultationState.delivered,
        ConsultationState.cancelled,
      },
      ConsultationState.delivered => const <ConsultationState>{
        ConsultationState.accepted,
        ConsultationState.cancelled,
      },
      ConsultationState.accepted => const <ConsultationState>{
        ConsultationState.needsMore,
        ConsultationState.replied,
        ConsultationState.cancelled,
      },
      ConsultationState.needsMore => const <ConsultationState>{
        ConsultationState.accepted,
        ConsultationState.replied,
        ConsultationState.cancelled,
      },
      ConsultationState.replied => const <ConsultationState>{
        ConsultationState.verified,
        ConsultationState.cancelled,
      },
      ConsultationState.verified ||
      ConsultationState.cancelled => const <ConsultationState>{},
    };
    return allowed.contains(to) ? to : from;
  }
}
