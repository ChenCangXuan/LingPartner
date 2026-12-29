import 'dart:async';

import 'partner_device_exchange.dart';
import 'partner_link_base.dart';
import 'partner_link_transport.dart';
import 'partner_work_editor_store.dart';
import 'partner_work_preview.dart';

typedef _Data = Map<String, Object?>;

/// 预热和前台只共享仍在进行的、完全相同的只读请求。按钮操作及写入不入池。
final class PartnerOfficeReads {
  static final _requests = <(Object, String, String, String), Future<_Data>>{};
  static final _boards = <(Object, String), Future<WorkPreview>>{};

  static Future<T> _one<K, T>(
    Map<K, Future<T>> pool,
    K key,
    Future<T> Function() load,
  ) {
    final running = pool[key];
    if (running != null) return running;
    late final Future<T> future;
    future = Future<T>.sync(load).whenComplete(() {
      if (identical(pool[key], future)) pool.remove(key);
    });
    return pool[key] = future;
  }

  static Future<WorkPreview> board(
    PartnerWorkPreview preview,
    PartnerLinkTransportConnector connector,
  ) => _one(
    _boards,
    (preview.service, preview.credential.sessionId),
    () => preview.credential.scopes.containsAll(PartnerLinkScopes.all)
        ? PartnerWorkEdits.readBoard(preview, connector)
        : preview.fetch(connector),
  );

  static Future<Map<String, Object?>> request(
    PartnerWorkPreview preview,
    PartnerLinkTransportConnector connector,
    Map<String, Object?> params,
  ) {
    Future<_Data> send() =>
        PartnerDeviceExchange(preview)
            .call(connector, PartnerDeviceExchange.officeMethod, params);
    final action = params['action'];
    if (!(action == 'list' && params.length == 1 ||
        action == 'read' && params.length == 2 && params['id'] is String)) {
      return send();
    }
    return _one(_requests, (
      preview.service,
      preview.credential.sessionId,
      action as String,
      params['id'] as String? ?? '',
    ), send);
  }

  static void reset() {
    _requests.clear();
    _boards.clear();
  }
}
