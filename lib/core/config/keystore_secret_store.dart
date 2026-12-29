/// 壳侧密钥的 Keystore 实现（契约 `01` §1.6.2）。
///
/// ## 为什么必须有一个真实现
///
/// `router_secret_store.dart` 里只有 `InMemorySecretStore`，且它自己写明
/// 「不得被 `lib/app/**` 当生产实现使用」。而 `RouterProbePanel` 里的
/// `_UnconfiguredModelClient` 又直接抛 `notConfigured`——两件事合起来意味着：
/// **用户在任何界面都配不了密钥，模型一次都不会被调用**。
///
/// 这个文件把那条路打通：明文经 MethodChannel 进 Android Keystore（密钥
/// 不可导出），密文落 SharedPreferences。
///
/// ## 失败一律折算成「没有密钥」
///
/// 契约要求 `read` 用 `null` 表示「没配过」。Keystore 在系统升级或恢复出厂后
/// 可能失效（`KeyPermanentlyInvalidated`），那时正确行为是**让用户重填一次**，
/// 不是让 App 起不来。所以所有异常路径都返回 null 并记稳定码日志。
library;

import 'package:flutter/services.dart';

import '../logging/app_logger.dart';
import 'router_secret_store.dart';

/// 通道名（与 Kotlin `SecureKeyChannel.CHANNEL` 一致）。
const String kSecureKeyChannelName = 'dshpartner/secure_key';

/// 生产实现：Android Keystore 加密落盘。
class KeystoreSecretStore implements RouterSecretStore {
  KeystoreSecretStore({MethodChannel? channel, this.strict = false})
    : _channel = channel ?? const MethodChannel(kSecureKeyChannelName);

  final MethodChannel _channel;
  // Device enrollment must distinguish unavailable storage from an empty slot.
  final bool strict;

  static bool _durable(String key) =>
      key == 'personal.settings.v1' ||
      key.startsWith('owner.config.') ||
      key.startsWith('router.settings.atomic.v1.');

  @override
  Future<void> write(String key, String plaintext) async {
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'secret key 不能为空');
    }
    try {
      final Map<String, Object?>? raw = await _channel
          .invokeMapMethod<String, Object?>('write', <String, Object?>{
            'key': key,
            'value': plaintext,
          });
      if (raw == null ||
          raw['ok'] != true ||
          (_durable(key) && raw['durable'] != true)) {
        if (strict || _durable(key)) {
          throw StateError('Secure storage operation failed');
        }
        // **不抛**：写失败时用户看到的应该是「没保存上，再试一次」，
        // 而不是一个没人接的异常。调用方读回 null 就知道没成。
        AppLogger.instance.w(
          '密钥写入失败 code=${raw?['code'] ?? 'no-reply'}',
          tag: LogTag.model,
        );
      }
    } on PlatformException catch (error) {
      if (strict || _durable(key)) rethrow;
      AppLogger.instance.w('密钥写入异常 code=${error.code}', tag: LogTag.model);
    } on MissingPluginException {
      if (strict || _durable(key)) rethrow;
      AppLogger.instance.w('密钥通道未注册', tag: LogTag.model);
    }
  }

  @override
  Future<String?> read(String key) async {
    if (key.isEmpty) return null;
    try {
      final Map<String, Object?>? raw = await _channel
          .invokeMapMethod<String, Object?>('read', <String, Object?>{
            'key': key,
          });
      if (raw == null || raw['ok'] != true) {
        if (strict || _durable(key)) {
          throw StateError('Secure storage operation failed');
        }
        AppLogger.instance.w(
          '密钥读取失败 code=${raw?['code'] ?? 'no-reply'}',
          tag: LogTag.model,
        );
        return null;
      }
      final Object? value = raw['value'];
      // 契约：null = 没配过；空串 = 配了空值。两者必须可区分，
      // 所以这里**不把 null 折成空串**。
      return value is String ? value : null;
    } on PlatformException catch (error) {
      if (strict || _durable(key)) rethrow;
      AppLogger.instance.w('密钥读取异常 code=${error.code}', tag: LogTag.model);
      return null;
    } on MissingPluginException {
      if (strict || _durable(key)) rethrow;
      AppLogger.instance.w('密钥通道未注册', tag: LogTag.model);
      return null;
    }
  }

  @override
  Future<void> delete(String key) async {
    if (key.isEmpty) return;
    try {
      if (_durable(key)) {
        final result = await _channel.invokeMapMethod<String, Object?>(
          'delete',
          {'key': key},
        );
        if (result?['ok'] != true || result?['durable'] != true) {
          throw StateError('Secure storage operation failed');
        }
      } else {
        await _channel.invokeMethod<void>('delete', {'key': key});
      }
    } on PlatformException catch (error) {
      if (strict || _durable(key)) rethrow;
      AppLogger.instance.w('密钥删除异常 code=${error.code}', tag: LogTag.model);
    } on MissingPluginException {
      if (strict || _durable(key)) rethrow;
      AppLogger.instance.w('密钥通道未注册', tag: LogTag.model);
    }
  }
}
