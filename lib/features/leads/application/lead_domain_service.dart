/// 长期负责人领域统一入口：对话问询、主办交接、长期义务与专业经验。
library;

import '../../../core/work/work_types.dart' show WorkScope;
import '../../../data/db/databases.dart';
import '../data/lead_domain_schema.dart';
import '../data/lead_handover.dart';
import '../domain/lead_duty_models.dart';
import '../domain/lead_models.dart';
import 'lead_consultation_service.dart';
import 'lead_dialogue_service.dart';
import 'lead_duty_service.dart';
import 'lead_ownership_service.dart';
import 'lead_plan_service.dart';
import 'lead_practice_service.dart';

final class LeadDomainService {
  LeadDomainService(
    PartnerDatabase database,
    LeadScope scope, {
    DateTime Function()? clock,
    WorkScope? workScope,
    LeadOwnershipWorkReader? workReader,
    LeadOwnershipBinder? binder,
    LeadPlanWorkCommitter? committer,
  }) : _database = database,
       _scope = scope,
       dialogue = LeadDialogueService(database, scope, clock: clock),
       consultation = LeadConsultationService(database, scope, clock: clock),
       duty = LeadDutyService(database, scope, clock: clock),
       ownership = LeadOwnershipService(
         database,
         scope,
         clock: clock,
         workReader: workReader,
         binder: binder,
         workScope: workScope,
       ) {
    practice = LeadPracticeService(
      database,
      scope,
      clock: clock,
      onRetracted: (Practice entry) => plans.markPracticeRetracted(
        subject: entry.subject,
        valueRef: entry.valueRef,
        now: clock?.call(),
      ),
    );
    plans = LeadPlanService(
      database,
      scope,
      clock: clock,
      workScope: workScope,
      committer: committer,
      practice: practice,
      ownerLeadOf: (String workId) async =>
          (await ownership.ownerState(workId))?.ownerLeadId,
    );
  }

  final PartnerDatabase _database;
  final LeadScope _scope;
  final LeadDialogueService dialogue;
  final LeadConsultationService consultation;
  final LeadDutyService duty;
  late final LeadPracticeService practice;
  final LeadOwnershipService ownership;
  late final LeadPlanService plans;

  static Future<LeadDomainService> open(
    PartnerDatabase database,
    LeadScope scope, {
    DateTime Function()? clock,
    WorkScope? workScope,
    LeadOwnershipWorkReader? workReader,
    LeadOwnershipBinder? binder,
    LeadPlanWorkCommitter? committer,
  }) async {
    final LeadDomainService service = LeadDomainService(
      database,
      scope,
      clock: clock,
      workScope: workScope,
      workReader: workReader,
      binder: binder,
      committer: committer,
    );
    await service.ensureSchema();
    return service;
  }

  Future<void> ensureSchema() => LeadDomainSchema.ensure(_database);

  /// 名册退休前核对入口：覆盖未结工作、未结问询、持续值守与待移交记录。
  Future<List<LeadHandoverItem>> inspectHandover(
    LeadScope requested,
    String leadId,
  ) async {
    if (requested.account != _scope.account ||
        requested.persona != _scope.persona) {
      throw const LeadHandoverUnverified('scope');
    }
    return ownership.inspectHandover(
      workScopes: <WorkScope>[
        (account: _scope.account, persona: _scope.persona),
      ],
      leadId: leadId,
    );
  }
}
