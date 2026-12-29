import 'dart:convert';
import 'dart:io';

import '../core/config/app_icon_settings.dart';
import 'local_rpc.dart';
import 'storage_root.dart';

/// One committed application-icon choice in the active desktop data root.
final class DesktopAppIconValue {
  const DesktopAppIconValue({
    required this.variant,
    required this.version,
    this.operationId,
    this.expectedVersion,
  });

  const DesktopAppIconValue.initial()
    : variant = AppIconVariant.fallback,
      version = 0,
      operationId = null,
      expectedVersion = null;

  final AppIconVariant variant;
  final int version;
  final String? operationId;
  final int? expectedVersion;

  RpcValues toWire() => <String, Object?>{
    'variant': variant.wire,
    'version': version,
  };
}

/// Reads and writes only the fixed icon record inside the background-owned
/// `user` directory. The window never receives a path or file handle.
final class DesktopAppIconStore {
  DesktopAppIconStore._(this._storage)
    : user = _storage.userId,
      channel = _storage.channel;

  static const int format = 2;
  static const String fileName = 'app-icon.json';
  static const String temporaryName = 'app-icon.next';
  static const int _maxBytes = 1024;
  static final Expando<_DesktopAppIconWriteQueue> _queues =
      Expando<_DesktopAppIconWriteQueue>();

  final DesktopStorage _storage;
  final String user;
  final DesktopChannel channel;
  _DesktopAppIconWriteQueue get _queue =>
      _queues[_storage] ??= _DesktopAppIconWriteQueue();

  static Future<DesktopAppIconStore> open(DesktopStorage storage) async {
    final store = DesktopAppIconStore._(storage);
    store.repairInterruptedWrite();
    await store.read();
    final temporary = storage.managedFile('user', const <String>[
      temporaryName,
    ]);
    if (temporary.existsSync()) temporary.deleteSync();
    storage.managedFile('user', const <String>[temporaryName]);
    return store;
  }

  Future<DesktopAppIconValue> read() async {
    final file = _storage.managedFile('user', const <String>[fileName]);
    if (!file.existsSync()) {
      final previous = _storage.managedFile('user', const <String>[
        '$fileName.previous',
      ]);
      if (!previous.existsSync()) return const DesktopAppIconValue.initial();
      _read(previous);
      previous.renameSync(file.path);
      _storage.managedFile('user', const <String>[fileName]);
      _storage.managedFile('user', const <String>['$fileName.previous']);
    }
    try {
      return _read(file);
    } on StorageFailure catch (error) {
      if (error.code != 'invalid-app-icon') rethrow;
      final previous = _storage.managedFile('user', const <String>[
        '$fileName.previous',
      ]);
      if (!previous.existsSync()) rethrow;
      _read(previous);
      file.deleteSync();
      previous.renameSync(file.path);
      _storage.managedFile('user', const <String>[fileName]);
      _storage.managedFile('user', const <String>['$fileName.previous']);
      return _read(file);
    }
  }

  Future<DesktopAppIconValue> set({
    required String operationId,
    required int expectedVersion,
    required AppIconVariant variant,
  }) async {
    if (!_operationId.hasMatch(operationId) || expectedVersion < 0) {
      throw const StorageFailure('invalid-operation');
    }
    return _queue.run(_storage, () async {
      final current = await read();
      final previous = _storage.managedFile('user', const <String>[
        '$fileName.previous',
      ]);
      if (current.operationId == operationId) {
        if (current.variant != variant ||
            current.expectedVersion != expectedVersion) {
          throw const StorageFailure('conflict');
        }
        return current;
      }
      if (current.version != expectedVersion) {
        throw const StorageFailure('conflict');
      }
      if (current.variant == variant) return current;
      if (previous.existsSync()) previous.deleteSync();

      final next = DesktopAppIconValue(
        variant: variant,
        version: current.version + 1,
        operationId: operationId,
        expectedVersion: expectedVersion,
      );
      final text = jsonEncode(<String, Object?>{
        'format': format,
        'variant': next.variant.wire,
        'version': next.version,
        'operationId': operationId,
        'expectedVersion': expectedVersion,
      });
      final temporary = _storage.managedFile('user', const <String>[
        temporaryName,
      ]);
      if (temporary.existsSync()) {
        temporary.deleteSync();
      }
      temporary.writeAsStringSync(text, flush: true);
      final verifiedTemporary = _storage.managedFile('user', const <String>[
        temporaryName,
      ]);
      final target = _storage.managedFile('user', const <String>[fileName]);
      if (target.existsSync()) {
        target.renameSync(previous.path);
        _storage.managedFile('user', const <String>['$fileName.previous']);
      }
      verifiedTemporary.renameSync(target.path);
      _storage.managedFile('user', const <String>[fileName]);
      if (previous.existsSync()) previous.deleteSync();
      _storage.managedFile('user', const <String>['$fileName.previous']);
      final committed = await read();
      if (committed.version != next.version ||
          committed.variant != next.variant ||
          committed.operationId != operationId ||
          committed.expectedVersion != expectedVersion) {
        throw const StorageFailure('invalid-app-icon');
      }
      return committed;
    });
  }

  /// Repairs an interrupted old/new swap before any new write is admitted.
  /// Called only while the background holds the storage writer lease.
  void repairInterruptedWrite() {
    final file = _storage.managedFile('user', const <String>[fileName]);
    final previous = _storage.managedFile('user', const <String>[
      '$fileName.previous',
    ]);
    final temporary = _storage.managedFile('user', const <String>[
      temporaryName,
    ]);
    if (!file.existsSync()) {
      if (previous.existsSync()) {
        _read(previous);
        previous.renameSync(file.path);
        _storage.managedFile('user', const <String>[fileName]);
      } else if (temporary.existsSync()) {
        _read(temporary);
        temporary.renameSync(file.path);
        _storage.managedFile('user', const <String>[fileName]);
      } else {
        return;
      }
    }
    try {
      _read(file);
    } on StorageFailure catch (error) {
      if (error.code != 'invalid-app-icon') rethrow;
      return;
    }
    if (previous.existsSync()) previous.deleteSync();
    _storage.managedFile('user', const <String>['$fileName.previous']);
    if (temporary.existsSync()) temporary.deleteSync();
    _storage.managedFile('user', const <String>[temporaryName]);
  }

  static DesktopAppIconValue _read(File file) {
    try {
      if (file.lengthSync() > _maxBytes) {
        throw const StorageFailure('invalid-app-icon');
      }
      final bytes = file.readAsBytesSync();
      if (bytes.length > _maxBytes) {
        throw const StorageFailure('invalid-app-icon');
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic> ||
          decoded.length < 3 ||
          decoded.length > 5 ||
          decoded['format'] != format ||
          decoded['version'] is! int ||
          (decoded['version'] as int) < 0) {
        throw const StorageFailure('invalid-app-icon');
      }
      final variant = _variant(decoded['variant']);
      final operationId = decoded['operationId'];
      final expectedVersion = decoded['expectedVersion'];
      if ((operationId == null) != (expectedVersion == null) ||
          (operationId != null &&
              (operationId is! String ||
                  !_operationId.hasMatch(operationId) ||
                  expectedVersion is! int ||
                  expectedVersion < 0 ||
                  decoded['version'] != expectedVersion + 1))) {
        throw const StorageFailure('invalid-app-icon');
      }
      return DesktopAppIconValue(
        variant: variant,
        version: decoded['version'] as int,
        operationId: operationId as String?,
        expectedVersion: expectedVersion as int?,
      );
    } on FormatException {
      throw const StorageFailure('invalid-app-icon');
    } on FileSystemException {
      throw const StorageFailure('unavailable');
    }
  }
}

final class _DesktopAppIconWriteQueue {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(DesktopStorage storage, Future<T> Function() action) {
    final previous = _tail;
    final result = storage.write(() async {
      await previous;
      return action();
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}

final _operationId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

AppIconVariant _variant(Object? value) {
  if (value is String) {
    for (final variant in AppIconVariant.values) {
      if (variant.wire == value) return variant;
    }
  }
  throw const StorageFailure('invalid-app-icon');
}

/// Narrow RPC surface bound to one verified background storage owner.
final class DesktopAppIconRpc {
  DesktopAppIconRpc(DesktopAppIconStore store)
    : _store = store,
      user = store.user,
      channel = store.channel;

  DesktopAppIconRpc.unavailable(DesktopStorage storage)
    : _store = null,
      user = storage.userId,
      channel = storage.channel;

  final DesktopAppIconStore? _store;
  final String user;
  final DesktopChannel channel;

  bool get available => _store != null;

  /// A malformed icon preference disables only this optional surface.
  /// Storage, permission and locator failures must still stop startup.
  static Future<DesktopAppIconRpc> open(DesktopStorage storage) async {
    try {
      return DesktopAppIconRpc(await DesktopAppIconStore.open(storage));
    } on StorageFailure catch (error) {
      if (error.code != 'invalid-app-icon') rethrow;
      return DesktopAppIconRpc.unavailable(storage);
    }
  }

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (caller.user != user || caller.channel != channel) {
      throw LocalRpcError.denied;
    }
    switch (method) {
      case 'appearance.icon.read':
        final store = _store;
        if (store == null) throw LocalRpcError.unavailable;
        return (await store.read()).toWire();
      case 'appearance.icon.set':
        final store = _store;
        if (store == null) throw LocalRpcError.unavailable;
        final operationId = params['operationId'] as String;
        final AppIconVariant variant;
        try {
          variant = _variant(params['variant']);
          final saved = await store.set(
            operationId: operationId,
            expectedVersion: params['expectedVersion'] as int,
            variant: variant,
          );
          return <String, Object?>{
            'operationId': operationId,
            'receiptId': operationId,
            'version': saved.version,
            'variant': saved.variant.wire,
          };
        } on StorageFailure catch (error) {
          if (error.code == 'conflict') throw LocalRpcError.conflict;
          if (error.code == 'invalid-app-icon') {
            throw LocalRpcError.invalidParams;
          }
          throw LocalRpcError.unavailable;
        }
      default:
        throw LocalRpcError.forbidden;
    }
  }
}

/// Window-side adapter. It carries no account, channel or filesystem input.
final class DesktopAppIconConnection {
  const DesktopAppIconConnection(this._request);

  final Future<RpcValues> Function(String, RpcValues) _request;

  Future<DesktopAppIconValue> read() async {
    final result = await _request(
      'appearance.icon.read',
      const <String, Object?>{},
    );
    return _value(result, operationId: null);
  }

  Future<DesktopAppIconValue> set({
    required String operationId,
    required int expectedVersion,
    required AppIconVariant variant,
  }) async {
    final result = await _request('appearance.icon.set', <String, Object?>{
      'operationId': operationId,
      'expectedVersion': expectedVersion,
      'variant': variant.wire,
    });
    return _value(result, operationId: operationId, requireReceipt: true);
  }

  static DesktopAppIconValue _value(
    RpcValues result, {
    required String? operationId,
    bool requireReceipt = false,
  }) {
    final version = result['version'];
    if (version is! int ||
        version < 0 ||
        (requireReceipt &&
            (result['operationId'] != operationId ||
                result['receiptId'] != operationId))) {
      throw LocalRpcError.invalidResult;
    }
    return DesktopAppIconValue(
      variant: _variant(result['variant']),
      version: version,
      operationId: operationId,
    );
  }
}
