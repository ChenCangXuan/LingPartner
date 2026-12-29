/// 配对凭据的平台安全存储适配。
///
/// 手机走 Android Keystore（经壳侧密钥通道），密钥不可导出、密文落盘。
/// 通道不可用或读写失败一律抛 [PartnerLinkStorageFailure]，调用方据此当作
/// 「没有可信身份」并如实告知，绝不退回明文文件或内存。
library;

import 'dart:io';

import '../../../core/config/keystore_secret_store.dart';
import '../../../core/config/router_secret_store.dart';
import 'partner_link_account.dart'
    show
        WindowsPartnerLinkSecretStore;
import 'partner_link_identity.dart';

/// 壳侧密钥通道适配。
class PlatformPartnerLinkSecretStore implements PartnerLinkSecretStore {
  const PlatformPartnerLinkSecretStore(this._inner);

  /// 生产传入 [KeystoreSecretStore]。缺省用严格档：读不到就是失败，不是「没配过」。
  static PartnerLinkSecretStore device() {
    if (Platform.isWindows) {
      return WindowsPartnerLinkSecretStore.device();
    }
    return PlatformPartnerLinkSecretStore(KeystoreSecretStore(strict: true));
  }

  /// 按当前平台选择本产品的系统安全存储。
  static PartnerLinkSecretStore deviceByPlatform() {
    return PlatformPartnerLinkSecretStore.device();
  }

  final RouterSecretStore _inner;

  @override
  Future<String?> read(String key) async {
    try {
      return await _inner.read(key);
    } on Object {
      throw PartnerLinkStorageFailure(key);
    }
  }

  @override
  Future<void> write(String key, String value) async {
    try {
      await _inner.write(key, value);
      if (await _inner.read(key) != value) {
        // 写完读不回等于没写成，不能让调用方以为已保存。
        throw PartnerLinkStorageFailure(key);
      }
    } on PartnerLinkStorageFailure {
      rethrow;
    } on Object {
      throw PartnerLinkStorageFailure(key);
    }
  }

  @override
  Future<void> delete(String key) async {
    try {
      await _inner.delete(key);
      if (await _inner.read(key) != null) {
        throw PartnerLinkStorageFailure(key);
      }
    } on PartnerLinkStorageFailure {
      rethrow;
    } on Object {
      throw PartnerLinkStorageFailure(key);
    }
  }
}
