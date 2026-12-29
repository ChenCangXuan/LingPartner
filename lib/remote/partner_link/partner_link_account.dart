/// 配对账号来源与 Windows 系统密钥通道。
///
/// 账号只能从本产品已经核实的登录态读取，不能用设备名、伙伴名或配对码里的
/// 字段补造。Windows 侧密钥走 DPAPI 派生的用户密钥，密文只落当前用户私有
/// 目录；通道不可用或密文不合格时失败关闭。
library;

import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hashes;
import 'package:dsh_remote/dsh_remote.dart' show RemoteUser;

import '../../core/config/router_secret_store.dart';
import 'partner_link_base.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';

/// 从当前产品登录态读账号。未登录、来源不合规或读取失败都返回 null。
typedef RemoteUserReader = Future<RemoteUser?> Function();

/// 由本产品真实账号装配配对所需的账号来源。
///
/// 只取当前登录账号、当前登录设备与当前服务来源，不读配对邀请，也不把设备
/// 显示名当账号。服务来源由配对协议归一化，HTTP 本机地址不会被偷偷改成
/// HTTPS 后冒充同一账号。
PartnerLinkAccountProvider remotePartnerLinkAccountProvider(
  RemoteUserReader read,
) => () async {
  final RemoteUser? user = await read();
  if (user == null) return null;
  final String? account = partnerLinkAccount(user.account);
  final String? device = partnerLinkAccount(user.deviceId);
  final String? origin = normalizePartnerLinkOrigin(user.serverUrl.toString());
  if (account == null || device == null || origin == null) return null;
  return PartnerLinkAccountContext(account: account, origin: origin);
};

/// Windows 系统安全密钥通道的最小接口。
abstract interface class WindowsSecureKeyChannel {
  Future<Uint8List> protect(Uint8List plaintext);

  Future<Uint8List> unprotect(Uint8List ciphertext);
}

/// 非 Windows 或测试替身注入的失败通道。绝不退回明文。
final class UnavailableWindowsSecureKeyChannel
    implements WindowsSecureKeyChannel {
  const UnavailableWindowsSecureKeyChannel();

  @override
  Future<Uint8List> protect(Uint8List plaintext) =>
      throw const PartnerLinkStorageFailure('windows.dpapi');

  @override
  Future<Uint8List> unprotect(Uint8List ciphertext) =>
      throw const PartnerLinkStorageFailure('windows.dpapi');
}

/// Windows DPAPI 适配。
///
/// 用户密钥由 `CryptProtectData` 派生，密文只能在同一个 Windows 用户下解开；
/// 密钥从不经过 Dart 内存，也不写入日志或导出文件。
final class _DataBlob extends ffi.Struct {
  @ffi.Uint32()
  external int cbData;
  external ffi.Pointer<ffi.Void> pbData;
}

typedef _NativeProtect = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Uint32,
  ffi.Pointer<ffi.Void>,
);

typedef _NativeUnprotect = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Uint32,
  ffi.Pointer<ffi.Void>,
);

typedef _NativeFree = ffi.Void Function(ffi.Pointer<ffi.Void>);

typedef _DartProtect = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  int,
  ffi.Pointer<ffi.Void>,
);

typedef _DartUnprotect = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Void>,
  int,
  ffi.Pointer<ffi.Void>,
);

typedef _DartFree = void Function(ffi.Pointer<ffi.Void>);

final class WindowsDpapiSecureKeyChannel implements WindowsSecureKeyChannel {
  WindowsDpapiSecureKeyChannel() {
    if (!Platform.isWindows) {
      throw const PartnerLinkStorageFailure('windows-required');
    }
  }

  static final ffi.DynamicLibrary _crypt32 = ffi.DynamicLibrary.open(
    'crypt32.dll',
  );
  static final ffi.DynamicLibrary _kernel32 = ffi.DynamicLibrary.open(
    'kernel32.dll',
  );

  static final _DartProtect _protect = _crypt32
      .lookupFunction<_NativeProtect, _DartProtect>('CryptProtectData');

  static final _DartUnprotect _unprotect = _crypt32
      .lookupFunction<_NativeUnprotect, _DartUnprotect>('CryptUnprotectData');

  static final _DartFree _free = _kernel32
      .lookupFunction<_NativeFree, _DartFree>('LocalFree');

  static final ffi.Pointer<ffi.Void> _null = ffi.Pointer<ffi.Void>.fromAddress(
    0,
  );

  static ffi.Pointer<ffi.Void> _emptyBlob() {
    final ffi.Pointer<_DataBlob> blob = malloc.allocate<_DataBlob>(
      ffi.sizeOf<_DataBlob>(),
    );
    blob.ref
      ..cbData = 0
      ..pbData = _null;
    return blob.cast();
  }

  static ffi.Pointer<ffi.Void> _dataBlob(Uint8List bytes) {
    final ffi.Pointer<ffi.Uint8> buffer = malloc.allocate<ffi.Uint8>(
      bytes.length,
    );
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    final ffi.Pointer<_DataBlob> blob = malloc.allocate<_DataBlob>(
      ffi.sizeOf<_DataBlob>(),
    );
    blob.ref
      ..cbData = bytes.length
      ..pbData = buffer.cast();
    return blob.cast();
  }

  @override
  Future<Uint8List> protect(Uint8List plaintext) async {
    final out = _emptyBlob();
    final ffi.Pointer<ffi.Void> input = _dataBlob(plaintext);
    final entropy = _emptyBlob();
    try {
      final int ok = _protect(input, _null, entropy, _null, _null, 0, out);
      if (ok == 0) throw const PartnerLinkStorageFailure('windows.dpapi');
      final _DataBlob result = out.cast<_DataBlob>().ref;
      final Uint8List ciphertext = Uint8List.fromList(
        result.pbData.cast<ffi.Uint8>().asTypedList(result.cbData),
      );
      _free(result.pbData.cast<ffi.Void>());
      result.pbData = _null;
      result.cbData = 0;
      return ciphertext;
    } finally {
      _freeBlob(input);
      malloc.free(entropy);
      malloc.free(out);
    }
  }

  @override
  Future<Uint8List> unprotect(Uint8List ciphertext) async {
    final out = _emptyBlob();
    final ffi.Pointer<ffi.Void> input = _dataBlob(ciphertext);
    final entropy = _emptyBlob();
    try {
      final int ok = _unprotect(input, _null, entropy, _null, _null, 0, out);
      if (ok == 0) throw const PartnerLinkStorageFailure('windows.dpapi');
      final _DataBlob result = out.cast<_DataBlob>().ref;
      final Uint8List plaintext = Uint8List.fromList(
        result.pbData.cast<ffi.Uint8>().asTypedList(result.cbData),
      );
      _free(result.pbData.cast<ffi.Void>());
      result.pbData = _null;
      result.cbData = 0;
      return plaintext;
    } finally {
      _freeBlob(input);
      malloc.free(entropy);
      malloc.free(out);
    }
  }

  static void _freeBlob(ffi.Pointer<ffi.Void> blob) {
    malloc.free(blob.cast<_DataBlob>().ref.pbData);
    malloc.free(blob);
  }
}

/// Windows 配对凭据落点。密文只写 Windows 用户私有目录。
final class WindowsPartnerLinkSecretStore implements PartnerLinkSecretStore {
  WindowsPartnerLinkSecretStore(this._directory, this._channel);

  factory WindowsPartnerLinkSecretStore.device({Directory? directory}) =>
      WindowsPartnerLinkSecretStore(
        directory ?? deviceDirectory(),
        WindowsDpapiSecureKeyChannel(),
      );

  static Directory deviceDirectory() {
    if (!Platform.isWindows) {
      throw const PartnerLinkStorageFailure('windows-required');
    }
    final String local = Platform.environment['LOCALAPPDATA']?.trim() ?? '';
    if (local.isEmpty || !p.isAbsolute(local)) {
      throw const PartnerLinkStorageFailure('windows.localappdata');
    }
    return directoryFor(
      local,
      personal: false,
    );
  }

  // Some keys predate channel prefixes, including the device identity.
  // A community install must never look up the private installation's keys.
  static Directory directoryFor(String local, {required bool personal}) {
    return Directory(
      p.join(local, personal ? 'LingPartner' : 'LingPartnerCommunity', 'link'),
    );
  }

  final Directory _directory;
  final WindowsSecureKeyChannel _channel;

  static const int _maxBytes = 256 * 1024;

  String _path(String key) {
    if (key.isEmpty || key.length > 320) {
      throw const PartnerLinkStorageFailure('partner_link.key');
    }
    return '${_directory.path}${Platform.pathSeparator}${hashes.sha256.convert(utf8.encode(key))}.bin';
  }

  @override
  Future<String?> read(String key) async {
    final File file = File(_path(key));
    if (!file.existsSync()) return null;
    final List<int> bytes = await file.readAsBytes();
    if (bytes.isEmpty || bytes.length > _maxBytes) {
      throw PartnerLinkStorageFailure(key, corrupt: true);
    }
    final Uint8List plaintext;
    try {
      plaintext = await _channel.unprotect(Uint8List.fromList(bytes));
    } on Object {
      throw PartnerLinkStorageFailure(key);
    }
    if (plaintext.isEmpty || plaintext.length > _maxBytes) {
      throw PartnerLinkStorageFailure(key, corrupt: true);
    }
    return utf8.decode(plaintext, allowMalformed: false);
  }

  @override
  Future<void> write(String key, String value) async {
    final Uint8List plaintext = Uint8List.fromList(utf8.encode(value));
    if (plaintext.isEmpty || plaintext.length > _maxBytes) {
      throw PartnerLinkStorageFailure(key, corrupt: true);
    }
    final Uint8List ciphertext;
    try {
      ciphertext = await _channel.protect(plaintext);
    } on Object {
      throw PartnerLinkStorageFailure(key);
    }
    if (ciphertext.isEmpty || ciphertext.length > _maxBytes) {
      throw PartnerLinkStorageFailure(key, corrupt: true);
    }
    await _directory.create(recursive: true);
    final File file = File(_path(key));
    final File temp = File('${file.path}.tmp');
    await temp.writeAsBytes(ciphertext, flush: true);
    await temp.rename(file.path);
    try {
      final String? actual = await read(key);
      if (actual != value) throw PartnerLinkStorageFailure(key, corrupt: true);
    } on Object {
      if (file.existsSync()) await file.delete();
      rethrow;
    }
  }

  @override
  Future<void> delete(String key) async {
    final File file = File(_path(key));
    if (!file.existsSync()) return;
    await file.delete();
    if (file.existsSync()) throw PartnerLinkStorageFailure(key);
  }
}

/// 把任意 [RouterSecretStore] 适配为配对存储，供 Mac/Linux 宿主显式注入。
/// 不提供自动明文回落；调用方必须自己保证底层是系统安全通道。
final class RouterPartnerLinkSecretStore implements PartnerLinkSecretStore {
  const RouterPartnerLinkSecretStore(this._inner);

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
      if (await _inner.read(key) != null) throw PartnerLinkStorageFailure(key);
    } on PartnerLinkStorageFailure {
      rethrow;
    } on Object {
      throw PartnerLinkStorageFailure(key);
    }
  }
}
