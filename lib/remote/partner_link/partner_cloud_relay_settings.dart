/// 云端密文中继的本机配置读写（工单 22 第 3 条）。
///
/// 中继地址与设备令牌只保存在系统安全存储。未配置时返回 null；只写了一半
/// 或格式不对时抛出 [PartnerLinkStorageFailure]，不静默把自己当成未配置。
library;

import 'partner_cloud_relay.dart';
import 'partner_link_identity.dart';

/// 规范化云端中继地址：只接受 HTTPS 或本机回环 HTTP，不带凭据、路径、参数或片段。
String? normalizePartnerCloudRelayUrl(String raw) {
  final String value = raw.trim();
  if (value.isEmpty || value.length > 2048) return null;
  final Uri? uri = Uri.tryParse(value);
  if (uri == null ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    return null;
  }
  final String scheme = uri.scheme.toLowerCase();
  final bool loopback =
      uri.host == '127.0.0.1' || uri.host == 'localhost' || uri.host == '::1';
  if (scheme != 'https' && !(scheme == 'http' && loopback)) return null;
  if (uri.port != 0 && (uri.port < 1 || uri.port > 65535)) return null;
  return uri.replace(scheme: scheme, path: '').toString();
}

/// 规范化设备令牌：32–256 个无空白可打印字符，避免进入请求头时被改写。
String? normalizePartnerCloudRelayToken(String raw) {
  if (raw.length < 32 || raw.length > 256) return null;
  if (!RegExp(r'^[A-Za-z0-9._~+/=-]+$').hasMatch(raw)) return null;
  return raw;
}

/// 系统安全存储里的云端中继配置。
final class PartnerCloudRelaySettings {
  const PartnerCloudRelaySettings({required this.store});

  final PartnerLinkSecretStore store;

  static const String baseUrlKey = 'partner_link.cloud_relay.url';
  static const String tokenKey = 'partner_link.cloud_relay.token';

  /// 读取并核对配置；两项都未设置才返回 null。
  Future<PartnerCloudRelayConfig?> load({
    required String deviceId,
    required int generation,
  }) async {
    if (deviceId.trim().isEmpty || deviceId.length > 128 || generation < 1) {
      throw ArgumentError('invalid partner identity');
    }
    final String? rawUrl = await store.read(baseUrlKey);
    final String? rawToken = await store.read(tokenKey);
    if (rawUrl == null && rawToken == null) return null;
    if (rawUrl == null) {
      throw const PartnerLinkStorageFailure(baseUrlKey, corrupt: true);
    }
    if (rawToken == null) {
      throw const PartnerLinkStorageFailure(tokenKey, corrupt: true);
    }
    final String? url = normalizePartnerCloudRelayUrl(rawUrl);
    if (url == null) {
      throw const PartnerLinkStorageFailure(baseUrlKey, corrupt: true);
    }
    final String? token = normalizePartnerCloudRelayToken(rawToken);
    if (token == null) {
      throw const PartnerLinkStorageFailure(tokenKey, corrupt: true);
    }
    return PartnerCloudRelayConfig(
      baseUrl: url,
      deviceId: deviceId,
      generation: generation,
      token: token,
    );
  }

  /// 保存前先核对两项，避免把半截配置写进安全存储。
  Future<void> save({required String baseUrl, required String token}) async {
    final String? url = normalizePartnerCloudRelayUrl(baseUrl);
    if (url == null) {
      throw const FormatException('invalid partner cloud relay url');
    }
    final String? cleanToken = normalizePartnerCloudRelayToken(token);
    if (cleanToken == null) {
      throw const FormatException('invalid partner cloud relay token');
    }
    await store.write(baseUrlKey, url);
    await store.write(tokenKey, cleanToken);
  }

  Future<void> clear() async {
    await store.delete(baseUrlKey);
    await store.delete(tokenKey);
  }
}
