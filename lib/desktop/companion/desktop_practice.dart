import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;

import '../../core/time/testable_clock.dart';
import '../../core/work/work_types.dart';
import '../../data/db/work_ownership_store.dart';
import '../../features/leads/application/lead_practice_service.dart';
import '../../features/leads/data/lead_domain_schema.dart';
import '../../features/leads/data/lead_duty_practice_store.dart';
import '../../features/leads/domain/lead_duty_models.dart';
import '../../features/leads/domain/lead_models.dart';
import '../background_entry.dart';
import '../desktop_work_rpc.dart';
import '../local_rpc.dart';
import 'desktop_assignment.dart';

typedef _Target = ({WorkState work, Lead lead, String workspace, String name});

/// 只管理本人经此入口明确确认的约定。范围、当前原话和出处不由窗口指定。
final class DesktopPractice {
  DesktopPractice({
    required this._assignment,
    required DesktopLeads leads,
    required this._work,
  }) : _leads = leads,
       _rules = LeadPracticeService(leads.database, leads.scope),
       _store = LeadDutyPracticeStore(leads.database, leads.scope);

  final DesktopAssignment _assignment;
  final DesktopLeads _leads;
  final DesktopWork _work;
  final LeadPracticeService _rules;
  final LeadDutyPracticeStore _store;

  static const _page = 20;
  static final _identifier = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  static String _id(Object? value) {
    if (value is! String || !_identifier.hasMatch(value)) {
      throw LocalRpcError.invalidParams;
    }
    return value;
  }

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    const write = {'workId', 'operationId', 'expectedVersion', 'practiceId'};
    final keys = switch (method) {
      'practice.read' => const {'workId', 'cursor', 'relatedOnly'},
      'practice.save' => const {...write, 'title', 'text', 'sourceText'},
      'practice.retract' => write,
      _ => throw LocalRpcError.forbidden,
    };
    if (params.entries.any((e) => !keys.contains(e.key) || e.value == null)) {
      throw LocalRpcError.invalidParams;
    }
    final id = _id(params['workId']);
    Future<_Target> target() =>
        _assignment.practiceTarget(caller, _leads, _work, id);
    return _leads.database.transaction(() async {
      final current = await target();
      final RpcValues result;
      if (method == 'practice.read') {
        final cursor = params['cursor'] ?? 0;
        if (cursor is! int || cursor < 0) throw LocalRpcError.invalidParams;
        final related = params['relatedOnly'] ?? false;
        if (related is! bool || (related && cursor != 0)) {
          throw LocalRpcError.invalidParams;
        }
        result = await _read(current, cursor, related);
      } else {
        result = await _change(current, method, params);
      }
      // 观察目录可在伙伴库事务外撤权，提交前再次核对。
      if ((await target()).workspace != current.workspace) {
        throw LocalRpcError.conflict;
      }
      return result;
    });
  }

  List<Variable<Object>> _scope(_Target target) => [
    Variable<String>(_leads.scope.account),
    Variable<String>(_leads.scope.persona),
    Variable<String>(target.lead.id),
    Variable<String>(target.workspace),
  ];

  Future<RpcValues> _read(_Target target, int cursor, bool relatedOnly) async {
    final work = target.work;
    // Match before pagination so older, relevant instructions remain visible.
    final related = relatedOnly
        ? await _assignment.relatedPracticeIds(
            work,
            target.lead,
            target.workspace,
          )
        : const <String>{};
    final filter = !relatedOnly
        ? ''
        : related.isEmpty
        ? 'AND 0 '
        : 'AND p.practice_id IN (${List.filled(related.length, '?').join(',')}) ';
    final rows = await _leads.database
        .customSelect(
          'SELECT p.practice_id, p.subject, p.value_ref, p.created_at, p.needs_review, '
          'e.source_ref, e.occurrence_ref, e.matter_ref, e.invalidated_at '
          'FROM ${LeadDomainSchema.practices} p '
          'JOIN ${LeadDomainSchema.practiceEvidence} e USING(account_key,persona_key,practice_id) '
          'WHERE p.account_key=? AND p.persona_key=? AND p.lead_id=? AND p.scope_ref=? '
          "AND p.origin='explicitRule' AND p.status='active' AND p.visibility_scope='scope' "
          'AND p.allowed_audience=p.lead_id AND e.source_ref IN (?,?) '
          '${filter}ORDER BY p.created_at DESC, p.practice_id LIMIT ? OFFSET ?',
          variables: [
            ..._scope(target),
            Variable<String>(DesktopPracticeAccess.manual),
            Variable<String>(DesktopPracticeAccess.adopted),
            for (final id in related) Variable<String>(id),
            Variable<int>(_page + 1),
            Variable<int>(cursor),
          ],
        )
        .get();
    final titles = <String, String?>{};
    for (final row in rows.take(_page)) {
      if (row.read<String>('source_ref') != DesktopPracticeAccess.adopted) {
        continue;
      }
      final id = row.read<String>('matter_ref');
      final occurrence = row.read<String>('occurrence_ref');
      if (id == work.key.workId || titles.containsKey(occurrence)) continue;
      titles[occurrence] = await _assignment.practiceSourceTitle(
        id,
        target.lead.id,
        target.workspace,
        int.parse(occurrence.split('/').last),
      );
    }
    final sources = relatedOnly
        ? const <RpcValues>[]
        : DesktopPracticeAccess.sources(work.current)
              .skip(cursor)
              .take(_page + 1)
              .toList();
    return {
      'workId': work.key.workId,
      'version': work.version,
      'revision': work.current.rev,
      'leadId': target.lead.id,
      'leadName': target.lead.name,
      'workspaceId': target.workspace,
      'workspaceName': target.name,
      'items': [
        for (final row in rows.take(_page))
          <String, Object?>{
            'practiceId': row.read<String>('practice_id'),
            if (related.contains(row.read<String>('practice_id')))
              'related': true,
            'title': row.read<String>('subject'),
            'text': row.read<String>('value_ref'),
            'source':
                row.read<String>('source_ref') == DesktopPracticeAccess.adopted
                ? 'requirement'
                : 'manual',
            'workId': row.read<String>('matter_ref'),
            'workTitle': ?titles[row.read<String>('occurrence_ref')],
            'revision': int.parse(
              row.read<String>('occurrence_ref').split('/').last,
            ),
            'at': row.read<int>('created_at') ~/ 1000,
            'needsReview':
                row.read<int>('needs_review') != 0 ||
                row.data['invalidated_at'] != null,
          },
      ],
      'sources': sources.take(_page).toList(),
      if (rows.length > _page || sources.length > _page)
        'cursor': cursor + _page,
    };
  }

  Future<RpcValues> _change(
    _Target target,
    String method,
    RpcValues params,
  ) async {
    final operation = _id(params['operationId']);
    final work = target.work;
    final scope = work.key.scope;
    final version = params['expectedVersion'];
    if (version is! int || version < 0) throw LocalRpcError.invalidParams;
    if (version != work.version) throw LocalRpcError.conflict;
    final remove = method == 'practice.retract';
    final id = remove || params.containsKey('practiceId')
        ? _id(params['practiceId'])
        : null;
    final fingerprint = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              method,
              work.key.workId,
              version,
              target.lead.id,
              target.workspace,
              id,
              params['title'],
              params['text'],
              params['sourceText'],
            ]),
          ),
        )
        .toString();
    RpcValues receipt(String practice) => {
      'operationId': operation,
      'receiptId': operation,
      'version': version,
      'practiceId': practice,
    };
    final db = _leads.database;
    final prior = await PartnerWorkOwnershipStore.readReceipt(
      db,
      scope,
      operation,
    );
    if (prior != null) {
      if (prior.fingerprint != fingerprint) throw LocalRpcError.conflict;
      return receipt(prior.mutation.changedIds.single);
    }
    if (id != null) {
      final entry = await _store.readPractice(id);
      if (entry == null ||
          entry.scope != target.workspace ||
          entry.leadId != target.lead.id ||
          entry.visibilityScope != 'scope' ||
          entry.allowedAudience != target.lead.id ||
          entry.origin != PracticeOrigin.explicitRule ||
          !entry.evidence.any(
            (e) =>
                e.sourceRef == DesktopPracticeAccess.manual ||
                e.sourceRef == DesktopPracticeAccess.adopted,
          )) {
        throw LocalRpcError.denied;
      }
      if (entry.status != PracticeStatus.active ||
          (!remove && params['title'] != entry.subject)) {
        throw LocalRpcError.conflict;
      }
    }
    final now = TestableClock.now().toUtc();
    final String changed;
    if (remove) {
      changed = id!;
      if (await _rules.retractPractice(practiceId: changed, now: now) == null) {
        throw LocalRpcError.conflict;
      }
    } else {
      changed = await _save(target, params, id, operation, now);
    }
    await PartnerWorkOwnershipStore.writeReceipt(
      database: db,
      scope: scope,
      actionId: operation,
      fingerprint: fingerprint,
      result: Mutation(MutationStatus.applied, version, changedIds: [changed]),
      now: now,
    );
    return receipt(changed);
  }

  Future<String> _save(
    _Target target,
    RpcValues params,
    String? id,
    String operation,
    DateTime now,
  ) async {
    final title = params['title'];
    final adopt = params.containsKey('sourceText');
    final text = params[adopt ? 'sourceText' : 'text'];
    if (adopt == params.containsKey('text') ||
        title is! String ||
        !DesktopPracticeAccess.validTitle(title) ||
        text is! String ||
        text.isEmpty ||
        text.length > 160 ||
        text != text.trim() ||
        !DesktopPracticeAccess.suitable(text)) {
      throw LocalRpcError.invalidParams;
    }
    final work = target.work;
    if (adopt &&
        !DesktopPracticeAccess.sources(work.current)
            .any((s) => s['text'] == text)) {
      throw LocalRpcError.conflict;
    }

    // 改写须点名当前版本。禁止以新建覆盖同主题的其他来源、候选或不同受众。
    final existing = await _leads.database
        .customSelect(
          'SELECT practice_id FROM ${LeadDomainSchema.practices} '
          'WHERE account_key=? AND persona_key=? AND lead_id=? AND scope_ref=? '
          "AND lower(subject)=lower(?) AND status IN ('active','candidate') LIMIT 2",
          variables: [..._scope(target), Variable<String>(title)],
        )
        .get();
    if (existing.length > 1 ||
        existing.firstOrNull?.read<String>('practice_id') != id) {
      throw LocalRpcError.conflict;
    }
    // supersedeWithStandard 负责替代链。证据和回执随同一次外层事务提交。
    final saved = await _rules.supersedeWithStandard(
      leadId: target.lead.id,
      subject: title,
      valueRef: text,
      value: 0,
      scope: target.workspace,
      allowedAudience: target.lead.id,
      validFrom: now,
      now: now,
    );
    if (saved == null) throw LocalRpcError.failed;
    await _store.insertEvidence(
      saved.practiceId,
      PracticeEvidence(
        evidenceRef: adopt
            ? DesktopPracticeAccess.sourceKey(work.key.workId, text)
            : 'desktop/practice/$operation',
        occurrenceRef: '${work.key.workId}/${work.current.rev}',
        matterRef: work.key.workId,
        sourceRef: adopt
            ? DesktopPracticeAccess.adopted
            : DesktopPracticeAccess.manual,
        forwarded: 0,
        createdAt: now,
      ),
    );
    return saved.practiceId;
  }
}
