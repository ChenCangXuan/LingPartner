import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'partner_desktop_chat_protocol.dart';
import 'partner_device_exchange.dart';
import 'partner_link_base.dart';
import 'partner_link_transport.dart';
import 'partner_todo_settings.dart';
import 'partner_work_preview.dart';

part 'partner_desktop_todo_chat.dart';

bool _canRead(PartnerWorkPreview preview) =>
    preview.credential.channel == preview.service.appChannel &&
    preview.credential.scopes.containsAll(const {
      PartnerLinkScope.work,
      PartnerLinkScope.dialogue,
    });

/// 入口只依据本次配对显示可用操作。每次调用仍由加密通道核对当前授权。
class PartnerDesktopChat extends PartnerDesktopChatProtocol {
  PartnerDesktopChat(
    PartnerWorkPreview preview, {
    PartnerLinkTransportConnector connector =
        const PartnerLinkTcpTransportConnector(),
  }) : pairingKey = sha256
           .convert(utf8.encode(jsonEncode(preview.credential.toJson())))
           .toString(),
       models =
           _canRead(preview) &&
               preview.credential.sessionId.isNotEmpty &&
               preview.credential.scopes.containsAll(
                 PartnerLinkScopes.modelScopes,
               )
           ? ((params) =>
                 PartnerDeviceExchange(preview)
                     .call(connector, 'desktop.models', params))
           : null,
       todoSettings =
           _canRead(preview) &&
               preview.credential.sessionId.isNotEmpty &&
               preview.credential.scopes.containsAll(
                 PartnerLinkScopes.todoScopes,
               )
           ? PartnerTodoSettings(preview, connector: connector)
           : null,
       super(
         linkWorkFiles: true,
         sessionId: preview.credential.sessionId,
         scopes: preview.credential.scopes,
         canRead: _canRead(preview),
         sendGranted: preview.credential.scopes.contains(
           PartnerLinkScope.dialogueSend,
         ),
         call: (method, params) =>
             PartnerDeviceExchange(preview).call(connector, method, params),
       );

  final Future<Map<String, Object?>> Function(Map<String, Object?>)? models;
  final PartnerTodoSettings? todoSettings;

  /// 与 isSameCredential 使用同一份规范表示。只用于本机隔离，不替代每次通道鉴权。
  final String pairingKey;
}
