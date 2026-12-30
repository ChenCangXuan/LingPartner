import '../../features/leads/application/lead_profile_generator.dart';
import '../../features/leads/data/partner_lead_registry.dart';
import '../../features/leads/domain/lead_models.dart';
import '../../features/leads/domain/lead_profile.dart';
import '../../router/model_client.dart';
import '../background_entry.dart' show DesktopLeads;
import '../local_rpc_types.dart';

/// Called after Office has authenticated the caller and resolved params['root'].
/// Recheck must validate the same directory, caller and write permission.
final class WorkspaceLeadService {
  WorkspaceLeadService({required DesktopLeads leads, required this.client})
    : registry = PartnerLeadRegistry(leads.database),
      scope = leads.scope;
  WorkspaceLeadService.withRegistry({
    required this.registry,
    required this.scope,
    required this.client,
  });
  final LeadRegistry registry;
  final LeadScope scope;
  final Future<RouterModelClient?> Function()? client;

  RpcValues _summary(Lead lead) => {
    'id': lead.id,
    'name': lead.name,
    'mandate': LeadProfile.read(lead.mandate).mandate,
    'avatarKey': lead.avatarKey,
    'rev': lead.mandateRev,
    'defaultEngine': ?lead.defaultEngine,
    'reportEnabled': LeadProfile.read(lead.mandate).reportEnabled,
  };

  Future<RpcValues> handle(
    RpcValues params, {
    required String workspaceLabel,
    required Future<void> Function() recheck,
    List<String> tools = const [],
  }) async {
    String field(String key, int max) {
      final v = params[key];
      if (v is! String || v.trim().isEmpty || v.length > max || v != v.trim()) {
        throw LocalRpcError.invalidParams;
      }
      return v;
    }

    final root = field('root', 240);
    final available = tools
        .map(leadToolId)
        .where((v) => v.isNotEmpty)
        .toSet()
        .toList();
    await recheck();
    switch (params['action']) {
      case 'leadCandidates':
        final leads = await registry.listLeads(scope);
        await recheck();
        return {
          'tools': available,
          'label': workspaceLabel,
          'people': [
            for (final lead in leads)
              if (lead.status == LeadStatus.active)
                {
                  ..._summary(lead),
                  'assigned': lead.workspaceRefs.contains(root),
                },
          ],
        };
      case 'leadGenerate':
        final description = field('description', 1600);
        try {
          final model = await client?.call();
          if (model == null) return {'error': '请先在电脑上配置模型，或手动填写资料。'};
          final draft = await generateLeadProfile(
            client: model,
            description: description,
            workspace: workspaceLabel,
            tools: available,
            guard: recheck,
          );
          await recheck();
          return draft;
        } on LocalRpcError {
          rethrow;
        } on Object {
          return {'error': '生成失败，请核对电脑连接和模型设置，或手动填写。'};
        }
      case 'leadAppoint':
        final actionId = 'workspace-${field('actionId', 100)}';
        final LeadCommandResult result;
        if (params.containsKey('id')) {
          final lead = await registry.readLead(scope, field('id', 240));
          if (lead == null || lead.status != LeadStatus.active) {
            return {'error': '负责人已不在任，请刷新名册。'};
          }
          if (lead.workspaceRefs.contains(root)) {
            await recheck();
            return _summary(lead);
          }
          if (lead.mandateRev != params['rev']) {
            return {'error': '分工有变化，请刷新后再指定。'};
          }
          if (lead.workspaceRefs.length >= 32) {
            return {'error': '此人已关联 32 个工作区，请先整理分工。'};
          }
          await recheck();
          result = await registry.reviseLead(
            scope,
            leadId: lead.id,
            actionId: actionId,
            expectedMandateRev: lead.mandateRev,
            name: lead.name,
            mandate: lead.mandate,
            exclusions: lead.exclusions,
            workspaceRefs: [...lead.workspaceRefs, root],
            skillRefs: lead.skillRefs,
            defaultEngine: lead.defaultEngine,
          );
        } else {
          final tool = params['tool'];
          if (tool != null && !available.contains(tool)) {
            return {'error': '所选工具已不可用，请重新选择。'};
          }
          final exclusions = params['exclusions'] ?? '';
          if (exclusions is! String) throw LocalRpcError.invalidParams;
          await recheck();
          result = await registry.appointLead(
            scope,
            actionId: actionId,
            name: field('name', 80),
            mandate: field('mandate', 1200),
            exclusions: exclusions,
            workspaceRefs: [root],
            defaultEngine: tool as String?,
            avatar: LeadAvatarChoice(
              paletteKey: field('avatarKey', 80),
              source: params['picked'] == true
                  ? LeadAvatarSource.picked
                  : LeadAvatarSource.suggested,
            ),
          );
        }
        if (!result.isSuccess) return {'error': '任命未生效，请刷新名册并核对资料。'};
        final saved = await registry.readLead(scope, result.lead!.id);
        await recheck();
        if (saved == null ||
            saved.status != LeadStatus.active ||
            !saved.workspaceRefs.contains(root)) {
          return {'error': '当前分工已变化，请刷新名册。'};
        }
        return _summary(saved);
      default:
        throw LocalRpcError.invalidParams;
    }
  }
}
