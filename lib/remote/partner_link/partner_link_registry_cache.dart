/// 全应用共用的负责人库工厂。
///
/// 只有这里装配待送登记器，避免界面各自造一个没有出站记录的库实例。
library;

import '../../data/db/databases.dart';
import '../../data/sync/change_store.dart';
import '../../data/sync/lead_avatar_sync_recorder.dart';
import '../../core/work/work_types.dart' show WorkScope;
import '../../data/sync/sync_change_models.dart';
import '../../features/leads/data/partner_lead_registry.dart';
import '../../features/leads/domain/lead_models.dart';

final class PartnerLinkRegistryCache {
  PartnerLinkRegistryCache._();

  static final Expando<PartnerLeadRegistry> _registries =
      Expando<PartnerLeadRegistry>('partner-link-registry');
  static final Expando<Future<Iterable<WorkScope>?> Function(LeadScope)>
  _providers = Expando<Future<Iterable<WorkScope>?> Function(LeadScope)>(
    'partner-link-registry-provider',
  );
  static final Expando<String> _keys = Expando<String>(
    'partner-link-registry-key',
  );
  static final Expando<PartnerLeadRegistry> _production =
      Expando<PartnerLeadRegistry>('partner-link-production-registry');

  /// 同步运行时释放、换账号或撤权后，下一份运行时必须重新按当前范围装配。
  static void release(PartnerDatabase database) {
    _registries[database] = null;
    _providers[database] = null;
    _keys[database] = null;
    _production[database] = null;
  }

  /// 同一数据库与同一授权端口只共用一份带出站登记的负责人库。
  static PartnerLeadRegistry of(
    PartnerDatabase database, {
    required SyncAuthorityPort authority,
    required Future<Iterable<WorkScope>?> Function(LeadScope) workScopeProvider,
    DateTime Function()? clock,
    String? registryKey,
  }) {
    final PartnerLeadRegistry? existing = _registries[database];
    if (existing != null) {
      final PartnerLeadRegistry? production = _production[database];
      if (production != null) return production;
      final Object? cachedProvider = _providers[database];
      if (cachedProvider == workScopeProvider &&
          (registryKey == null || _keys[database] == registryKey)) {
        return existing;
      }
    }
    final SyncChangeStore store = SyncChangeStore(database, clock: clock);
    final PartnerLeadRegistry registry = PartnerLeadRegistry(
      database,
      clock: clock,
      workScopeProvider: workScopeProvider,
      outbox: LeadAvatarSyncRecorder(
        authority: authority,
        prepareSchema: store.ensureSchema,
        append:
            ({
              required SyncOutboxHeader header,
              required SyncPayloadEncoder encode,
            }) => store.appendOutbox(header: header, encode: encode),
        clock: clock,
      ),
    );
    _registries[database] = registry;
    _providers[database] = workScopeProvider;
    if (registryKey != null) _keys[database] = registryKey;
    if (registryKey == 'partner-link-sync-runtime') {
      _production[database] = registry;
    }
    return registry;
  }
}

final class PartnerLinkRegistryFactoryAuthority implements SyncAuthorityPort {
  PartnerLinkRegistryFactoryAuthority(this._read);

  final SyncAuthorityPort? Function() _read;

  @override
  Future<SyncAuthority?> read() async => await _read()?.read();
}
