import 'dart:convert';

import 'package:dsh_remote/dsh_remote.dart';

import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/partner_link/partner_link_identity.dart';
import '../desktop_account.dart';
import '../local_rpc_types.dart';

/// Grant only a handset's own service identity over an already paired link.
/// No account password, host credential or installation private key is sent.
class DesktopPhoneEnrollment {
  DesktopPhoneEnrollment(this.account, this.pairing);
  final DesktopAccount account;
  final PartnerLinkCredential pairing;
  static final _issuing = <String>{};

  Future<RpcValues> call(
    RpcValues request,
    Future<void> Function() check,
  ) async {
    if (!pairing.scopes.containsAll(PartnerLinkScopes.all) ||
        pairing.channel != account.channel ||
        pairing.origin != nearbyDeviceOrigin) {
      throw LocalRpcError.denied;
    }
    await check();
    final host = await account.partnerHostClient();
    if (host == null) {
      return {'status': 'local'};
    }
    try {
      final user = await host.currentUser();
      if (user == null) {
        return {'status': 'signIn'};
      }
      final computer = await host.partnerDescriptor();
      if (request['action'] == 'describe' && request.length == 1) {
        await check();
        return {
          'status': 'available',
          'origin': user.serverUrl.origin,
          'owner': user.account,
          'hostId': computer.deviceId,
          'hostKey': computer.identityKey,
        };
      }
      if (request.length != 6 ||
          request['version'] is! String ||
          !RegExp(r'^\d{1,6}\.\d{1,6}\.\d{1,6}$')
              .hasMatch(request['version'] as String) ||
          request['action'] != 'register' ||
          request['origin'] != user.serverUrl.origin ||
          request['hostId'] != user.deviceId ||
          request['deviceId'] is! String ||
          request['publicKey'] is! String) {
        throw LocalRpcError.invalidParams;
      }
      final phone = DeviceDescriptor(
        deviceId: request['deviceId'] as String,
        name: 'LingPartner Android',
        role: 'client',
        platform: 'lingpartner-android-${account.channel}',
        identityKey: request['publicKey'] as String,
        clientVersion: request['version'] as String,
      );
      phone.validate();
      if (!_issuing.add(account.channel)) {
        throw LocalRpcError.unavailable;
      }
      try {
        final binding = jsonEncode([
          pairing.sessionId,
          user.deviceId,
          phone.deviceId,
          phone.identityKey,
        ]);
        final last = await account.read('phoneServiceBinding');
        if (last != null && last != binding) {
          throw LocalRpcError.denied;
        }
        await check();
        await account.write('phoneServiceBinding', binding);
        await check();
        final grant = await host.registerPartnerPhone(phone);
        await check();
        if ((await account.currentPartnerHostUser())?.deviceId !=
            user.deviceId) {
          throw LocalRpcError.denied;
        }
        return {
          'status': 'registered',
          'deviceId': phone.deviceId,
          'hostId': user.deviceId,
          'grant': {
            'accessToken': grant.accessToken,
            'accessTokenExpiresAt':
                grant.accessTokenExpiresAt.millisecondsSinceEpoch,
            'refreshToken': grant.refreshToken,
            'refreshTokenExpiresAt':
                grant.refreshTokenExpiresAt.millisecondsSinceEpoch,
          },
        };
      } finally {
        _issuing.remove(account.channel);
      }
    } on RemoteApiException catch (e) {
      return {'status': e.status == 404 ? 'unsupported' : 'failed'};
    } finally {
      await host.close();
    }
  }
}
