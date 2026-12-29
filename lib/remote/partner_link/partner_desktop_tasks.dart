import 'dart:convert';

import '../../desktop/personal/remote_personal_store.dart';
import 'partner_device_exchange.dart';
import 'partner_link_base.dart';
import 'partner_link_transport.dart';
import 'partner_work_preview.dart';

/// 两端用同一份电脑任务。手机不改本机库，也不把本机清单上传给电脑。
final class PartnerDesktopTasks {
  PartnerDesktopTasks(
    PartnerWorkPreview preview, {
    this._connector = const PartnerLinkTcpTransportConnector(),
  }) : _exchange = PartnerDeviceExchange(preview),
       canEdit = preview.credential.scopes.contains(
         PartnerLinkScope.personalChange,
       );

  final PartnerDeviceExchange _exchange;
  final PartnerLinkTransportConnector _connector;
  final bool canEdit;
  late final store = newStore();

  // 每次打开新建页都有自己的重试记录。同一份草稿重试复用操作号，
  // 放弃后另建同内容的待办不会复用旧回执。
  RemotePersonalStore newStore() {
    final uncertain = <String, String>{};
    return RemotePersonalStore.byRequest(
      (method, params) => _request(uncertain, method, params),
    );
  }

  Future<Map<String, Object?>> _request(
    Map<String, String> uncertain,
    String method,
    Map<String, Object?> params,
  ) async {
    if (method == 'checklist.read') {
      return _exchange.call(_connector, 'desktop.tasks.read', params);
    }
    if (!canEdit ||
        method != 'checklist.change' ||
        !const {
          'create',
          'update',
          'check',
          'uncheck',
        }.contains(params['action'])) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '尚未允许手机编辑电脑上的待办。',
      );
    }
    final original = params['operationId'] as String;
    final fingerprint = jsonEncode({...params}..remove('operationId'));
    final operation = uncertain.putIfAbsent(fingerprint, () => original);
    final response = await _exchange.call(_connector, 'desktop.tasks.change', {
      ...params,
      'operationId': operation,
    });
    if (response['operationId'] != operation ||
        response['receiptId'] != operation) {
      partnerLinkInvalid();
    }
    uncertain.remove(fingerprint);
    return {...response, 'operationId': original, 'receiptId': original};
  }
}
