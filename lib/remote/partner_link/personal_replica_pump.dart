import 'dart:async';

import '../../core/logging/app_logger.dart';
import '../../data/partner_data_layer.dart';
import '../../data/sync/personal_replica.dart';
import '../../data/sync/office_library.dart';
import '../../data/sync/personal_documents.dart';
import '../../router/session_window_session.dart';
import 'partner_device_exchange.dart';
import 'partner_link_base.dart';
import 'partner_link_transport.dart';
import 'partner_work_preview.dart';

/// 双端各自持续记录本地事务。由手机驱动双向追赶，不依赖公共服务器。
final class PersonalReplicaPump {
  PersonalReplicaPump(this.preview, this.layer, this.isCurrent);
  final PartnerWorkPreview preview;
  final PartnerDataLayer layer;
  final bool Function() isCurrent;
  late final _peer = PartnerDeviceExchange(preview);
  late final _replica = PersonalReplica(
    documents: PersonalDocuments(
      layer.partnerDatabase,
      layer.jail,
      layer.memoryStore.sharedUserRoot ?? '${layer.filesDir}/user',
    ),
    partner: layer.partnerDatabase,
    tasks: layer.taskDatabase,
    records: layer.recordsDatabase,
    device: preview.credential.localDeviceId,
    session: preview.credential.sessionId,
    onHistory: (id, tail) =>
        partnerSessionWindowCache.imported(layer.partnerDatabase, id, tail),
  );

  late final library = OfficeLibrary(
    layer.partnerDatabase,
    preview.credential.sessionId,
  );
  bool _updatingOffice = false;
  String? _officeVersion;
  DateTime? _verifiedAt;
  bool _closed = false;

  Future<void> _updateOffice(String version) async {
    if (_updatingOffice || _closed || !isCurrent()) return;
    if (_officeVersion == version &&
        _verifiedAt != null &&
        DateTime.now().difference(_verifiedAt!) < const Duration(minutes: 5)) {
      return;
    }
    _updatingOffice = true;
    try {
      await library.refresh((request) async {
        if (_closed || !isCurrent()) throw StateError('pairing ended');
        final response = await _peer.call(
          const PartnerLinkTcpTransportConnector(),
          PartnerDeviceExchange.officeMethod,
          request,
        );
        if (_closed || !isCurrent()) throw StateError('pairing ended');
        return response;
      }, _check);
      _officeVersion = version;
      _verifiedAt = DateTime.now();
    } on Object {
      // 只重试未完成的会话。已收齐的版本在离线期间仍可阅读。
    } finally {
      _updatingOffice = false;
    }
  }

  bool _running = false;
  Timer? _next;
  int _misses = 0;

  void stop() {
    _closed = true;
    _next?.cancel();
  }

  Future<void> _check() async {
    if (_closed || !isCurrent()) throw StateError('pairing ended');
    await _peer.verifyOfficeGrant();
    if (_closed || !isCurrent()) throw StateError('pairing ended');
  }

  void wake() {
    if (_running ||
        _closed ||
        !preview.credential.scopes.containsAll(PartnerLinkScopes.all)) {
      return;
    }
    _next?.cancel();
    _running = true;
    unawaited(_drain());
  }

  Future<void> _drain() async {
    var delay = const Duration(seconds: 15);
    try {
      String? version;
      final more = await _replica.exchange((request) async {
        final result = await _peer.call(
          const PartnerLinkTcpTransportConnector(),
          PartnerDeviceExchange.officeMethod,
          request,
        );
        version = result['officeVersion'] as String?;
        return result;
      }, check: _check);
      if (version != null) unawaited(_updateOffice(version!));
      _misses = 0;
      if (more) delay = const Duration(milliseconds: 32);
    } on Object {
      if (!_closed && isCurrent()) {
        _misses++;
        delay = Duration(
          seconds: [2, 5, 15, 30, 60][(_misses - 1).clamp(0, 4)],
        );
        if (_misses == 1 || _misses % 10 == 0) {
          AppLogger.instance.i(
            'partner.replica retry=$_misses',
            tag: LogTag.perf,
          );
        }
      }
    } finally {
      _running = false;
      if (!_closed && isCurrent()) _next = Timer(delay, wake);
    }
  }
}
