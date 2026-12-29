/// 远程宿主参数（契约 01 §1.2.1、07 §7.2.1）。
///
/// 纪律：**参数从配置来，代码里不写死主机 id、不写死服务器地址**。
/// 读不到就返回 null，由调用方报 [HostLinkErrorKind.notConfigured]，
/// 不编一套「默认主机」——那会让「没配」和「配了」在界面上分不开。
library;

import 'package:dsh_remote/dsh_remote.dart';

import 'host_ref.dart';

class RemoteHostSettings {
  const RemoteHostSettings({
    required this.serverUrl,
    required this.secrets,
    this.hostId,
    this.deviceName = 'DSHPartner',
  });

  /// 远程 Server 的 origin。同一个 origin 才复用同一套设备身份与凭据
  /// （上游按 `sha256(origin)` 派生密钥作用域，见 07 §7.2.1）。
  final Uri serverUrl;

  /// 凭据与身份落点。生产实现是壳侧 Keystore 通道的适配器。
  final SecretStore secrets;

  /// 宿主设备 id。null 表示「连接列表里第一个在线宿主」，不猜具体机器。
  final String? hostId;

  final String deviceName;

  /// 配置键（非敏感，走 SharedPreferences 明文）。
  static const String kServerUrlKey = 'remote.server.url';
  static const String kHostIdKey = 'remote.host.id';
  static const String kDeviceNameKey = 'remote.device.name';

  bool get hasHostId => hostId != null && hostId!.isNotEmpty;

  HostRef? get hostRef => hasHostId ? HostRef.relay(hostId!, name: deviceName) : null;

  /// 从原始字符串构造。地址不合法或为空返回 null（不抛）。
  static RemoteHostSettings? fromValues({
    required String? serverUrl,
    required SecretStore secrets,
    String? hostId,
    String? deviceName,
  }) {
    final String raw = (serverUrl ?? '').trim();
    if (raw.isEmpty) return null;
    final value = Uri.tryParse(raw);
    if (value == null || !value.hasAuthority || !value.hasScheme || value.host.isEmpty) return null;
    final Uri parsed;
    try {
      parsed = normalizeServerUrl(raw);
    } on Object { return null; }
    final String? id = (hostId ?? '').trim().isEmpty ? null : hostId!.trim();
    final String name = (deviceName ?? '').trim().isEmpty ? 'DSHPartner' : deviceName!.trim();
    return RemoteHostSettings(serverUrl: parsed, secrets: secrets, hostId: id, deviceName: name);
  }

  /// 换一个宿主 id，其余不变（界面选宿主时用）。
  RemoteHostSettings withHostId(String? id) => RemoteHostSettings(
    serverUrl: serverUrl,
    secrets: secrets,
    hostId: id,
    deviceName: deviceName,
  );

  @override
  String toString() => 'RemoteHostSettings($serverUrl host=${hostId ?? '-'})';
}
