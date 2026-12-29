/// 把壳侧密钥存取适配成 `dsh_remote` 的 [SecretStore]（契约 01 §1.7.2、§1.6.2）。
///
/// 为什么要这一层：壳侧的 [RouterSecretStore] 具名参数是 `plaintext`，
/// 上游的 [SecretStore] 是 `value`，两者方法名相同但签名不同，
/// 不能直接 `implements`，只能转发。转发本身不做任何加解密——
/// 密文形态由壳侧实现（Android Keystore 通道）负责。
library;

import 'package:dsh_remote/dsh_remote.dart';

import '../core/config/router_secret_store.dart';

class RouterSecretStoreAdapter implements SecretStore {
  const RouterSecretStoreAdapter(this.inner);

  final RouterSecretStore inner;

  @override
  Future<String?> read(String key) => inner.read(key);

  @override
  Future<void> write(String key, String value) => inner.write(key, value);

  @override
  Future<void> delete(String key) => inner.delete(key);
}
