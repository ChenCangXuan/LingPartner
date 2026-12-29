import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

import '../local_rpc_types.dart';
import '../storage_root.dart';

enum DesktopTodoMode { manual, quick, all }

enum DesktopTodoOrigin { quick, conversation }

/// One versioned preference per private desktop vault, shared by its personas.
/// Granting a mode never authorizes an already pending draft.
final class DesktopTodoPreferences {
  const DesktopTodoPreferences._(
    this.mode,
    this.seconds,
    this.version,
    this.operation,
  );
  static const initial = DesktopTodoPreferences._(
    DesktopTodoMode.manual,
    5,
    0,
    '',
  );
  final DesktopTodoMode mode;
  final int seconds, version;
  final String operation;

  bool accepts(DesktopTodoOrigin origin) =>
      mode == DesktopTodoMode.all ||
      mode == DesktopTodoMode.quick && origin == DesktopTodoOrigin.quick;

  RpcValues get view => {
    'mode': mode.name,
    'seconds': seconds,
    'version': version,
  };

  static DesktopTodoPreferences _parse(RpcValues data) {
    final seconds = data['seconds'];
    final version = data['version'];
    final op = data['operationId'];
    final mode = DesktopTodoMode.values
        .where((m) => m.name == data['mode'])
        .firstOrNull;
    if (data.length != 4 ||
        seconds is! int ||
        seconds <= 0 ||
        seconds > 0x7fffffffffffffff ~/ Duration.microsecondsPerSecond ||
        version is! int ||
        version <= 0 ||
        op is! String ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(op) ||
        mode == null) {
      throw LocalRpcError.invalidParams;
    }
    return DesktopTodoPreferences._(mode, seconds, version, op);
  }
}

/// This file contains no messages or reminder defaults. RPC writes are already
/// fenced by DesktopStorage.write. Serialize checks and changes across personas.
final class DesktopTodoPreferencesStore {
  DesktopTodoPreferencesStore(this._storage);
  final DesktopStorage _storage;
  Future<void> _tail = Future.value();

  Future<T> serial<T>(Future<T> Function() run) {
    final pending = _tail.then((_) => run());
    _tail = pending.then<void>((_) {}, onError: (Object _) {});
    return pending;
  }

  File get _file => _storage.managedFile('user', const ['todo-creation.json']);

  Future<DesktopTodoPreferences> read() async {
    final file = _file;
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return DesktopTodoPreferences.initial;
    }
    if (type != FileSystemEntityType.file || await file.length() > 1024) {
      throw LocalRpcError.unavailable;
    }
    final data = jsonDecode(await file.readAsString());
    if (data is! RpcValues) throw LocalRpcError.failed;
    return DesktopTodoPreferences._parse(data);
  }

  Future<RpcValues> change(RpcValues request) => serial(() async {
    final expected = request['expectedVersion'];
    if (request.length != 4 || expected is! int || expected < 0) {
      throw LocalRpcError.invalidParams;
    }
    final next = DesktopTodoPreferences._parse({
      'mode': request['mode'],
      'seconds': request['seconds'],
      'version': expected + 1,
      'operationId': request['operationId'],
    });
    final previous = await read();
    if (previous.operation == next.operation) {
      if (next.version != previous.version ||
          next.seconds != previous.seconds ||
          next.mode != previous.mode) {
        throw LocalRpcError.conflict;
      }
    } else {
      if (expected != previous.version) throw LocalRpcError.conflict;
      final file = _file;
      final temp = File('${file.path}.${const Uuid().v4()}.tmp');
      await temp.create(exclusive: true);
      try {
        await temp.writeAsString(
          jsonEncode({...next.view, 'operationId': next.operation}),
          flush: true,
        );
        await temp.rename(file.path);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    }
    return {
      ...next.view,
      'operationId': next.operation,
      'receiptId': next.operation,
    };
  });
}
