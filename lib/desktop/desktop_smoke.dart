import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../core/partner/persona_keys.dart';
import 'companion/desktop_turn.dart';
import 'desktop_lead_smoke.dart';
import 'local_rpc.dart';
import 'storage_root.dart';
import 'windows_launch.dart';
import 'windows_storage_host.dart';

/// The debug-only fixture keeps its locator records in memory and never
/// delegates to the registry. The identity is the same Windows user the
/// transport already proves, so the real lead handler admits the caller. The
/// writer lease stays private to this run so a running application is neither
/// blocked by the fixture nor able to block it.
final class _SmokeHost implements StorageHost {
  _SmokeHost(this._nonce);
  final String _nonce;
  final _native = WindowsStorageHost();
  final _records = <String, String>{};
  @override
  final String userId = WindowsStorageHost().userId;
  @override
  String? read(String scope) => _records[scope];
  @override
  void publish(String scope, String record) {
    _records[scope] = record;
  }

  @override
  void Function() acquire(String scope) => _native.acquire('$scope-$_nonce');
  @override
  String volume(String path) => _native.volume(path);
  @override
  String directoryId(Directory directory) => _native.directoryId(directory);
  @override
  int available(String path) => _native.available(path);
  @override
  bool redirected(String path) => _native.redirected(path);
  @override
  void createPrivate(Directory directory) => _native.createPrivate(directory);
  @override
  void checkPrivate(Directory directory) => _native.checkPrivate(directory);
  @override
  void checkChild(FileSystemEntity item) => _native.checkChild(item);
}

void _expect(bool ok) {
  if (!ok) throw StateError('desktop-smoke');
}

const _sample = <String, Object?>{
  'noteId': 'fixture-note',
  'title': '新笔记',
  'text': '窗口关闭后仍可读回。',
  'expectedVersion': 0,
  'operationId': 'fixture-save',
};

Future<void> _verifyAndEdit(WindowsLaunch window, {required bool edit}) async {
  final history = await window.request('chat.read', const {'chatId': 'main'});
  _expect((history['items'] as List).isEmpty && history['pending'] == false);
  final tasks = await window.request('checklist.read', const {});
  _expect(tasks['items'] is List);
  final folders = await window.request('office.request', const {
    'action': 'list',
  });
  _expect(folders['roots'] is List);
  final look = await window.request('office.request', const {
    'action': 'look',
    'id': PartnerPersonaKeys.dafeiyu,
  });
  _expect(look['scope'] is String && look['revision'] == (edit ? 0 : 1));
  if (edit) {
    final updated = await window.request('office.request', const {
      'action': 'look',
      'id': PartnerPersonaKeys.dafeiyu,
      'revision': 0,
      'option': PartnerPersonaKeys.defaultPackId,
    });
    _expect(
      updated['revision'] == 1 &&
          updated['option'] == PartnerPersonaKeys.defaultPackId,
    );
  } else {
    _expect(look['option'] == 'gemini');
  }
  // Flutter tests use an engine host with its own asset root. The native
  // runner must carry both business prompts next to the installed binary.
  if (p.basename(Platform.resolvedExecutable).toLowerCase() ==
      'lingpartner.exe') {
    for (final file in [
      'desktop_companion',
      'desktop_author',
      'desktop_lead_conversation',
    ]) {
      final content = await loadDesktopAsset(
        'assets/prompts_src/business/$file.yaml',
      );
      _expect(content.contains('module: business/$file'));
    }
  }
  // Read before replay. An uncommitted first request must not pass merely
  // because the retry created the missing record.
  final row = await window.request('note.read', const {
    'noteId': 'fixture-note',
  });
  _expect(
    row['text'] == (edit ? _sample['text'] : '再次保存') &&
        row['version'] == (edit ? 1 : 2),
  );
  final replay = await window.request('note.save', _sample);
  _expect(
    replay['receiptId'] == _sample['operationId'] && replay['version'] == 1,
  );
  final list = await window.request('note.read', const {'limit': 5});
  _expect((list['items'] as List).length == 1);
  if (edit) {
    final saved = await window.request('note.save', {
      ..._sample,
      'expectedVersion': 1,
      'operationId': 'fixture-edit',
      'text': '再次保存',
    });
    _expect(saved['version'] == 2);
    for (final body in [
      {..._sample, 'text': '同一操作不能更改内容'},
      {..._sample, 'expectedVersion': 1, 'operationId': 'fixture-stale'},
    ]) {
      try {
        await window.request('note.save', body);
        throw StateError('stale write');
      } on LocalRpcError catch (e) {
        _expect(e == LocalRpcError.conflict);
      }
    }
  }
  await window.stop();
}

String _scope(String nonce) => 'LingPartner/debug-smoke/$nonce';

/// The native runner authenticates the debug controller and derives its PID.
/// No sandbox, account, pipe address or database path is supplied by the child.
Future<void> runSmokeWindow(String nonce, int parent) async {
  if (!kDebugMode ||
      !Platform.isWindows ||
      parent <= 0 ||
      parent == pid ||
      !RegExp(r'^[0-9a-f]{32}$').hasMatch(nonce)) {
    throw StateError('invalid-fixture');
  }
  final window = await WindowsLaunch.connect(
    testScope: _scope(nonce),
    expectedParent: parent,
  );
  try {
    if (await window.open()) {
      // Another window of another process reads what the first one wrote.
      await verifySmokeLeadsFromOtherWindow(window);
      await _verifyAndEdit(window, edit: true);
      return;
    }
    final preview = await window.preview('@smoke');
    _expect(preview.available >= preview.peak);
    _expect(await window.open(create: true));
    await createSmokeLead(window);
    await createSuggestedSmokeLead(window);
    try {
      await window.request('note.save', _sample);
      throw StateError('expected lost reply');
    } on LocalRpcError catch (e) {
      _expect(e == LocalRpcError.disconnected);
    }
  } finally {
    window.disconnect();
  }
}

/// Only the exact process that this controller started can claim its turn.
final class _ClientTurns {
  Completer<int> _expected = Completer<int>();
  bool _accepted = false;
  int _connections = 0;
  bool _dropped = false;

  SmokePeers get peers => (
    accept: (client) async {
      if (_accepted ||
          client == pid ||
          client !=
              await _expected.future.timeout(const Duration(seconds: 5))) {
        return false;
      }
      _accepted = true;
      _connections++;
      return true;
    },
    dropReply: (receipt) {
      if (_connections != 1 || _dropped) return false;
      _expect(
        receipt['version'] == 1 &&
            receipt['operationId'] == _sample['operationId'],
      );
      _dropped = true;
      return true;
    },
  );

  Future<void> run(String nonce) async {
    for (var turn = 1; turn <= 2; turn++) {
      _expected = Completer<int>();
      _accepted = false;
      final child = await Process.start(Platform.resolvedExecutable, [
        '--ling-smoke-window',
        nonce,
      ], runInShell: false);
      _expected.complete(child.pid);
      var exited = false;
      final out = StringBuffer();
      final err = StringBuffer();
      child.stdout.transform(utf8.decoder).listen(out.write);
      child.stderr.transform(utf8.decoder).listen(err.write);
      try {
        await child.stdin.close();
        final code = await child.exitCode.timeout(const Duration(seconds: 22));
        exited = true;
        await Future<void>.delayed(const Duration(milliseconds: 200));
        if (code != 0 || !_accepted || _connections != turn || !_dropped) {
          throw StateError(
            'smoke-window turn=$turn code=$code accepted=$_accepted '
            'connections=$_connections dropped=$_dropped '
            'out=${out.toString().trim()} err=${err.toString().trim()}',
          );
        }
      } finally {
        if (!exited) {
          child.kill();
          await child.exitCode.timeout(const Duration(seconds: 3));
        }
      }
    }
  }
}

Future<void> _inProcess(String scope, Directory root, bool create) async {
  var window = await WindowsLaunch.connect(testScope: scope);
  try {
    _expect(await window.open() != create);
    if (create) {
      final preview = await window.preview(root.path);
      _expect(
        p.isWithin(root.path, preview.destination) && root.listSync().isEmpty,
      );
      _expect(await window.open(create: true));
      final result = await window.request('note.save', _sample);
      _expect(
        result['version'] == 1 &&
            result['operationId'] == _sample['operationId'],
      );
      await createSmokeLead(window);
      await createSuggestedSmokeLead(window);
      window.disconnect();
      window = await WindowsLaunch.connect(testScope: scope);
      _expect(await window.open());
      await verifySmokeLeadsFromOtherWindow(window);
    } else {
      await verifySmokeLeadsAfterReopen(window);
    }
    await _verifyAndEdit(window, edit: create);
  } finally {
    window.disconnect();
  }
}

typedef _Isolated = ({
  StorageHost host,
  String scope,
  String nonce,
  Directory root,
  String device,
});

/// One private temporary root per run, removed again only when it is still
/// the directory this run created on the same volume.
Future<void> _runIsolated(Future<void> Function(_Isolated run) body) async {
  if (!kDebugMode || !Platform.isWindows) {
    throw UnsupportedError('debug Windows only');
  }
  final device = const Uuid().v4();
  final nonce = const Uuid().v4().replaceAll('-', '');
  final host = _SmokeHost(nonce);
  final base = Directory.systemTemp.absolute;
  for (var d = base; ; d = d.parent) {
    if (host.redirected(d.path) ||
        File(p.join(d.path, '.ling-root.json')).existsSync()) {
      throw StateError('invalid-temporary-directory');
    }
    if (p.equals(d.path, d.parent.path)) break;
  }
  // 名字只用本轮随机标识，不加额外前缀：合成根自身越短，越容易在真实深目录里
  // 跑通原生冒烟。随机性与任务隔离不变。
  final root = Directory(p.join(base.path, 'lp-$nonce'));
  host.createPrivate(root);
  final identity = host.directoryId(root);
  final volume = host.volume(root.path);
  try {
    await body((
      host: host,
      scope: _scope(nonce),
      nonce: nonce,
      root: root,
      device: device,
    ));
  } finally {
    if (p.equals(base.path, root.parent.path) &&
        !host.redirected(root.path) &&
        host.volume(root.path) == volume &&
        host.directoryId(root) == identity) {
      root.deleteSync(recursive: true);
    }
  }
}

Future<Object?> _serve(
  _Isolated run,
  Completer<void> cancel,
  SmokePeers? peers,
) {
  return serveWindowsNotes(
    scope: run.scope,
    host: run.host,
    device: run.device,
    sandbox: run.root,
    cancelFixture: cancel.future,
    peers: peers,
  ).then<Object?>((_) => null, onError: (Object error) => error);
}

Future<void> runDesktopSmoke({bool separateClients = false}) async {
  await _runIsolated((run) async {
    for (final create in [true, false]) {
      final cancel = Completer<void>();
      final turns = create && separateClients ? _ClientTurns() : null;
      final server = _serve(run, cancel, turns?.peers);
      try {
        if (turns == null) {
          await _inProcess(run.scope, run.root, create);
        } else {
          await turns.run(run.nonce);
        }
        final error = await server.timeout(const Duration(seconds: 10));
        if (error != null) throw error;
      } finally {
        cancel.complete();
        await server.timeout(const Duration(seconds: 10));
      }
    }
  });
}

/// The lead roster over the same real background, windows and restricted
/// entry. One window appoints, another window reads the original name and the
/// colour actually stored, and a restarted background still holds the result.
Future<void> runDesktopLeadsSmoke() async {
  await _runIsolated((run) async {
    for (final create in [true, false]) {
      final cancel = Completer<void>();
      final server = _serve(run, cancel, null);
      try {
        var window = await WindowsLaunch.connect(testScope: run.scope);
        try {
          _expect(await window.open() != create);
          if (create) {
            final preview = await window.preview(run.root.path);
            _expect(
              p.isWithin(run.root.path, preview.destination) &&
                  run.root.listSync().isEmpty,
            );
            _expect(await window.open(create: true));
            await createSmokeLead(window);
            await createSuggestedSmokeLead(window);
            window.disconnect();
            window = await WindowsLaunch.connect(testScope: run.scope);
            _expect(await window.open());
            await verifySmokeLeadsFromOtherWindow(window);
          } else {
            await verifySmokeLeadsAfterReopen(window);
          }
          await window.stop();
        } finally {
          window.disconnect();
        }
        final error = await server.timeout(const Duration(seconds: 10));
        if (error != null) throw error;
      } finally {
        cancel.complete();
        await server.timeout(const Duration(seconds: 10));
      }
    }
  });
}
