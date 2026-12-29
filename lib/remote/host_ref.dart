/// 远程宿主的引用（契约 07 §7.1 的「宿主」身份）。
///
/// 上游把它放在 dsh-go 的 App 层（`app/lib/state/hosts_state.dart`），
/// 不在任何可 vendored 的包里，所以本工程自建等价物（契约 07「本章需要」）。
/// 语义保持逐字一致：`local` 是本机引擎，`relay` 是远程 Host，
/// `ssh` 留给第二期，本里程碑不使用。
library;

import 'dart:convert';

/// 宿主的接入方式闭集。
enum HostKind {
  /// 本机引擎（`dsh web` 直连 HTTP），M0 之后产品路径不再使用。
  local,

  /// 远程 Host（经 ds-harness-remote 中继/直连）。
  relay,

  /// SSH 隧道宿主，第二期。
  ssh,
}

/// 一个宿主引用。
///
/// 只承载「指向哪个宿主」这件事：不含 token、不含地址、不含端口。
/// 地址与凭据分别归 [RemoteHostSettings] 与 SecretStore，
/// 这样持久化 `HostRef` 时不会顺手把凭据写进明文偏好。
class HostRef {
  const HostRef._(this.kind, this.id, [this.name]);

  /// 本机引擎。
  static const HostRef local = HostRef._(HostKind.local, 'local');

  /// 远程 Host。
  const HostRef.relay(String id, {String? name})
    : this._(HostKind.relay, id, name);

  /// SSH 宿主（第二期）。
  const HostRef.ssh(String id, {String? name}) : this._(HostKind.ssh, id, name);

  final HostKind kind;

  /// 宿主 id（远程 Host 用服务端下发的 deviceId）。
  final String id;

  /// 展示名（可空；远程 Host 用 Host 自报的名字）。
  final String? name;

  bool get isLocal => kind == HostKind.local;

  bool get isRemote => kind != HostKind.local;

  /// 序列化形状与上游一致，便于将来搬迁。
  String encode() => jsonEncode(<String, Object?>{
    'kind': kind.name,
    'id': id,
    if (name != null) 'name': name,
  });

  /// 反序列化。坏输入回 [local]（与上游一致：宁可退到本机，不猜一个远程宿主）。
  static HostRef decode(String? raw) {
    if (raw == null || raw.isEmpty) return local;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return local;
      final String? kindName = decoded['kind'] as String?;
      final String? id = decoded['id'] as String?;
      if (kindName == null || id == null) return local;
      final HostKind kind = HostKind.values.firstWhere(
        (HostKind k) => k.name == kindName,
        orElse: () => HostKind.local,
      );
      final String? name = decoded['name'] as String?;
      return HostRef._(kind, id, name);
    } catch (_) {
      return local;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is HostRef && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => 'HostRef(${kind.name}:$id)';
}
