import '../features/leads/data/partner_lead_registry.dart';
import '../features/leads/domain/lead_models.dart';
import 'local_rpc_types.dart';

typedef DesktopRpcRequest = Future<RpcValues> Function(
  String method,
  RpcValues params,
);

final class DesktopLeadRegistry implements LeadRegistry {
  DesktopLeadRegistry(this._request);

  final DesktopRpcRequest _request;
  static const int _pageSize = 200;
  static const int _maxPages = 64;

  @override
  Future<List<Lead>> listLeads(LeadScope scope, {String query = ''}) async {
    final List<Lead> all = <Lead>[];
    int offset = 0;
    for (int page = 0; page < _maxPages; page++) {
      final RpcValues result = await _request('lead.list', <String, Object?>{
        'cursor': offset,
        'limit': _pageSize,
      });
      final Object? rawItems = result['items'];
      if (rawItems is! List) throw LocalRpcError.invalidResult;
      for (final Object? item in rawItems) {
        all.add(_lead(item));
      }
      final Object? next = result['cursor'];
      if (next == null) break;
      if (next is! int || next <= offset) {
        throw LocalRpcError.invalidResult;
      }
      if (page == _maxPages - 1) throw LocalRpcError.invalidResult;
      offset = next;
    }
    final String needle = query.trim().toLowerCase();
    if (needle.isEmpty) return List<Lead>.unmodifiable(all);
    return List<Lead>.unmodifiable(
      all.where((Lead lead) {
        final Iterable<String> fields = <String>[
          lead.name,
          lead.mandate,
          lead.exclusions,
          ...lead.workspaceRefs,
          ...lead.skillRefs,
          if (lead.defaultEngine != null) lead.defaultEngine!,
        ];
        return fields.any(
          (String value) => value.toLowerCase().contains(needle),
        );
      }),
    );
  }

  @override
  Future<Lead?> readLead(LeadScope scope, String leadId) async {
    if (leadId.trim().isEmpty) return null;
    final RpcValues? result = await _readPayload(leadId);
    return result == null ? null : _lead(result);
  }

  @override
  Future<LeadCommandResult> appointLead(
    LeadScope scope, {
    required String actionId,
    required String name,
    required String mandate,
    String exclusions = '',
    List<String> workspaceRefs = const <String>[],
    List<String> skillRefs = const <String>[],
    String? defaultEngine,
    int expectedRev = 0,
    LeadAvatarChoice? avatar,
  }) {
    return _change(<String, Object?>{
      'operationId': actionId,
      'expectedVersion': expectedRev,
      'action': 'create',
      'name': name,
      'mandate': mandate,
      'exclusions': exclusions,
      'workspaces': workspaceRefs,
      'skills': skillRefs,
      'defaultEngine': ?defaultEngine,
      if (avatar != null) 'avatarKey': avatar.paletteKey,
      if (avatar != null) 'avatarSource': avatar.source.wireValue,
    });
  }

  @override
  Future<LeadCommandResult> reviseLead(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedMandateRev,
    required String name,
    required String mandate,
    String exclusions = '',
    List<String> workspaceRefs = const <String>[],
    List<String> skillRefs = const <String>[],
    String? defaultEngine,
  }) {
    return _change(<String, Object?>{
      'operationId': actionId,
      'expectedVersion': expectedMandateRev,
      'action': 'update',
      'leadId': leadId,
      'name': name,
      'mandate': mandate,
      'exclusions': exclusions,
      'workspaces': workspaceRefs,
      'skills': skillRefs,
      'defaultEngine': defaultEngine,
    });
  }

  @override
  Future<LeadCommandResult> setLeadAvatar(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedAvatarRev,
    required String paletteKey,
    LeadAvatarSource source = LeadAvatarSource.picked,
  }) {
    return _change(<String, Object?>{
      'operationId': actionId,
      'expectedVersion': expectedAvatarRev,
      'action': 'update',
      'leadId': leadId,
      'avatarKey': paletteKey,
      'avatarSource': source.wireValue,
      'avatarRev': expectedAvatarRev,
    });
  }

  @override
  Future<LeadCommandResult> setLeadStatus(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedMandateRev,
    required LeadStatusAction action,
    Iterable<LeadHandoverItem> handoverItems = const <LeadHandoverItem>[],
  }) {
    final String wireAction = switch (action) {
      LeadStatusAction.pause => 'pause',
      LeadStatusAction.resume => 'resume',
      LeadStatusAction.retire || LeadStatusAction.transferPending => 'retire',
    };
    return _change(<String, Object?>{
      'operationId': actionId,
      'expectedVersion': expectedMandateRev,
      'action': wireAction,
      'leadId': leadId,
      if (action == LeadStatusAction.retire && handoverItems.isNotEmpty)
        'handoverItems': <RpcValues>[
          for (final LeadHandoverItem item in handoverItems) item.toJson(),
        ],
    });
  }

  @override
  Future<List<LeadHandoverItem>> inspectHandover(
    LeadScope scope,
    String leadId,
  ) async {
    if (leadId.trim().isEmpty) return const <LeadHandoverItem>[];
    final RpcValues? result = await _readPayload(leadId);
    if (result == null) return const <LeadHandoverItem>[];
    final Object? raw = result['handoverItems'];
    if (raw is! List) throw LocalRpcError.invalidResult;
    final List<LeadHandoverItem> items = <LeadHandoverItem>[];
    for (final Object? entry in raw) {
      final LeadHandoverItem? item = LeadHandoverItem.fromJson(entry);
      if (item == null) throw LocalRpcError.invalidResult;
      items.add(item);
    }
    return List<LeadHandoverItem>.unmodifiable(items);
  }

  Future<RpcValues?> _readPayload(String leadId) async {
    final RpcValues result = await _request('lead.read', <String, Object?>{
      'leadId': leadId,
    });
    final Object? found = result['found'];
    if (found is! bool) throw LocalRpcError.invalidResult;
    return found ? result : null;
  }

  Future<LeadCommandResult> _change(RpcValues params) async {
    try {
      final RpcValues result = await _request('lead.change', params);
      return _commandResult(result);
    } on LocalRpcError catch (error) {
      if (error == LocalRpcError.conflict) {
        return const LeadCommandResult.conflict();
      }
      if (error == LocalRpcError.invalidParams) {
        return const LeadCommandResult.denied('invalid');
      }
      rethrow;
    }
  }

  static LeadCommandResult _commandResult(RpcValues result) {
    final Object? outcome = result['outcome'];
    final Lead? lead = result.containsKey('lead')
        ? _lead(result['lead'])
        : null;
    final Object? reason = result['reason'];
    if (reason != null && reason is! String) {
      throw LocalRpcError.invalidResult;
    }
    return switch (outcome) {
      'applied' =>
        lead == null
            ? throw LocalRpcError.invalidResult
            : LeadCommandResult.applied(lead),
      'duplicate' =>
        lead == null
            ? throw LocalRpcError.invalidResult
            : LeadCommandResult.duplicate(lead),
      'stale' => LeadCommandResult.stale(lead),
      'conflict' => const LeadCommandResult.conflict(),
      'denied' => LeadCommandResult.denied(
        reason as String? ?? 'denied',
        current: lead,
      ),
      _ => throw LocalRpcError.invalidResult,
    };
  }

  static Lead _lead(Object? raw) {
    if (raw is! Map) throw LocalRpcError.invalidResult;
    final RpcValues values = <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in raw.entries)
        '${entry.key}': entry.value,
    };
    final Lead? lead = Lead.fromJson(values);
    if (lead == null) throw LocalRpcError.invalidResult;
    return lead;
  }
}
