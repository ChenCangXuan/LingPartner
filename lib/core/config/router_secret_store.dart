/// 壳（Router）侧密钥存取接口（契约 `01` §1.6.2）。
///
/// 契约对壳侧密钥的要求只有三条可机检的：
/// 1. 明文只进加密通道，**落盘为密文**；
/// 2. 界面不回显全文；
/// 3. 不进任何日志、导出 bundle、审计文件。
///
/// 本文件只定接口，**生产实现未做**——契约 §1.6.2 的落点写明「实现归会话/伙伴包」。
/// 因此 [InMemorySecretStore] 只允许用于测试与「原生通道未就绪」的占位，
/// 不得被 `lib/app/**` 当生产实现使用：它在进程内明文持有密钥，进程重启即丢。
library;

abstract class RouterSecretStore {
  /// 写入。实现必须保证落盘形态是密文。
  Future<void> write(String key, String plaintext);

  /// 读取。不存在返回 null（不是空串：空串会让「没配」和「配了空值」分不开）。
  Future<String?> read(String key);

  Future<void> delete(String key);
}

/// 内存实现：**仅测试与占位**。不是生产实现。
///
/// 为什么保留它：单测需要一条不依赖 Android Keystore 的路径；
/// 而 `lib/app/**` 在原生 Keystore 通道就绪之前也得能编译起来。
/// 这两个用途都不需要持久化，所以「重启即丢」是特性不是缺陷。
class InMemorySecretStore implements RouterSecretStore {
  final Map<String, String> _values = <String, String>{};

  Map<String, String> get debugSnapshot => Map<String, String>.unmodifiable(_values);

  @override
  Future<void> write(String key, String plaintext) async {
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'secret key 不能为空');
    }
    _values[key] = plaintext;
  }

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> delete(String key) async {
    _values.remove(key);
  }
}
