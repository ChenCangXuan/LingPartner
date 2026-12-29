part of 'partner_link_service.dart';

/// 当前配对的身份范围。设备范围只使用经过核对的电脑身份。
class PartnerLinkAccountContext {
  const PartnerLinkAccountContext({
    required this.account,
    required this.origin,
  });

  final String account;
  final String origin;

  bool get nearby => origin == nearbyDeviceOrigin;

  factory PartnerLinkAccountContext.device(String fingerprint) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '设备身份无效。',
      );
    }
    return PartnerLinkAccountContext(
      account: fingerprint,
      origin: nearbyDeviceOrigin,
    );
  }
}

/// 每次调用都重新读取当前在场账号，不得返回缓存的旧登录态。
typedef PartnerLinkAccountProvider =
    Future<PartnerLinkAccountContext?> Function();
