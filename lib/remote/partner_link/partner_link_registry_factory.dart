import '../../core/work/work_types.dart' show WorkScope;
import '../../data/db/databases.dart';
import '../../features/leads/data/partner_lead_registry.dart';
import '../../features/leads/domain/lead_models.dart';
import 'partner_link_registry_cache.dart';
import 'partner_link_sync_runtime.dart';

export 'partner_link_registry_cache.dart'
    show PartnerLinkRegistryFactoryAuthority;

final class PartnerLinkRegistryFactory {
  PartnerLinkRegistryFactory._();

  static void release(PartnerDatabase database) =>
      PartnerLinkRegistryCache.release(database);

  /// 同一数据库与同一授权端口只共用一份带出站登记的负责人库。
  static PartnerLeadRegistry of(
    PartnerDatabase database, {
    required Future<Iterable<WorkScope>?> Function(LeadScope) workScopeProvider,
    DateTime Function()? clock,
    String? registryKey,
  }) => PartnerLinkRegistryCache.of(
    database,
    authority: PartnerLinkSyncRuntime.registryAuthority,
    workScopeProvider: workScopeProvider,
    clock: clock,
    registryKey: registryKey,
  );
}
