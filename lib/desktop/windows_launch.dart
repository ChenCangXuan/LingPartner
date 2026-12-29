import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import 'background_entry.dart';
import 'companion/desktop_companion_host.dart';
import 'partner_link_control.dart';
import 'desktop_app_icon.dart';
import 'desktop_notes.dart';
import 'desktop_notes_connection.dart';
import 'desktop_work_rpc.dart';
import 'desktop_work_share.dart';
import 'desktop_partner_gateway.dart';
import 'executors/codex_execution_port.dart';
import '../remote/partner_link/partner_link_account.dart';
import '../remote/partner_link/partner_link_secret_store.dart';
import '../remote/partner_link/partner_link_service.dart';
import 'desktop_account.dart';
import '../remote/partner_link/partner_local_link.dart';
import 'local_rpc.dart';
import 'storage_root.dart';
import 'windows_named_pipe.dart';
import 'windows_storage_host.dart';
import 'workspaces/desktop_workspace_service.dart';
import 'workspaces/workspace_control_handler.dart';

export 'desktop_notes_connection.dart';
export 'desktop_work_rpc.dart' show WindowsLaunchWorkClient;

part 'windows_launch_native.dart';
part 'windows_launch_storage.dart';

const desktopChannel = DesktopChannel.community;
const _timeout = Duration(seconds: 10);
const _uuid = Uuid();
String get _scope => 'LingPartner/launch/1/${desktopChannel.name}';

// Setup, storage changes and shutdown stay on the verified window pipe.
// Business requests always use the narrower, session-bound LocalRpcServer.
Future<void> _send(WindowsNamedPipe pipe, RpcValues value) {
  final payload = utf8.encode(jsonEncode(value));
  if (payload.length > 16384) throw LocalRpcError.tooLarge;
  final frame = Uint8List(payload.length + 4);
  ByteData.sublistView(frame).setUint32(0, payload.length);
  frame.setAll(4, payload);
  return pipe.write(frame, _timeout);
}

Future<RpcValues> _read(WindowsNamedPipe pipe, Duration? wait) async {
  final size = ByteData.sublistView(await pipe.readExact(4, wait)).getUint32(0);
  if (size < 2 || size > 16384) throw LocalRpcError.invalidFrame;
  final parsed = jsonDecode(utf8.decode(await pipe.readExact(size, _timeout)));
  if (parsed is! RpcValues) throw LocalRpcError.invalidFrame;
  return parsed;
}

/// 窗口侧只依赖这一能力接口；普通连接不获得配对能力。
abstract interface class PartnerLinkControlConnection {
  Future<RpcValues> partnerLinkControl(String action, {RpcValues? params});
}

abstract interface class DesktopPauseConnection {
  Future<void> pauseNewWork(bool paused);
}

final class WindowsLaunch extends DesktopPauseConnection
    implements
        DesktopNotesConnection,
        PartnerLinkControlConnection,
        DesktopStorageControl {
  WindowsLaunch._(this._control);
  final WindowsNamedPipe _control;
  Future<void> _controlTail = Future.value();
  LocalRpcIdentity? _identity;
  String? _approval;
  String? _workspaceApproval;
  String? _moveApproval;
  String _dataDirectory = '';
  @override
  String get dataDirectory => _dataDirectory;

  @override
  bool get ready => _identity != null;

  @override
  Future<RpcValues> partnerLinkControl(String action, {RpcValues? params}) =>
      request('partnerLink.control', <String, Object?>{
        'action': action,
        ...?params,
      });

  static Future<WindowsLaunch> connect({
    String? testScope,
    int? expectedParent,
  }) async {
    if (expectedParent != null && testScope == null) {
      throw LocalRpcError.identity;
    }
    final scope = testScope ?? _scope;
    if (testScope == null) {
      try {
        return WindowsLaunch._(
          await WindowsNamedPipe.connectApplication(
            scope,
            const Duration(milliseconds: 220),
          ),
        );
      } on PipeFailure catch (error) {
        if (error != PipeFailure.timeout) rethrow;
      }
      // The runner is a Windows GUI-subsystem executable. This exact switch
      // starts only a headless engine and is rejected for unrelated parents.
      await Process.start(Platform.resolvedExecutable, const [
        '--ling-background',
      ], mode: ProcessStartMode.detached);
    }
    final pipe = await WindowsNamedPipe.connectApplication(scope, _timeout);
    if (expectedParent != null && pipe.peerPid != expectedParent) {
      pipe.close();
      throw LocalRpcError.identity;
    }
    return WindowsLaunch._(pipe);
  }

  Future<RpcValues> _exchange(
    String action, {
    String? parent,
    String? approval,
    String? path,
    String? rootId,
    bool? paused,
  }) {
    // One reader per control pipe, even while waiting for a slow preview.
    final response = _controlTail.then((_) async {
      try {
        await _send(_control, {
          'action': action,
          'parent': ?parent,
          'approval': ?approval,
          'path': ?path,
          'rootId': ?rootId,
          'paused': ?paused,
        });
        final reply = await _read(_control, _controlWait(action));
        if (reply['state'] == 'stopped' || reply['state'] == 'moved') {
          disconnect();
        }
        if (reply['error'] case final String error) throw StorageFailure(error);
        return reply;
      } on PipeFailure {
        disconnect();
        rethrow;
      }
    });
    _controlTail = response.then<void>((_) {}, onError: (Object _) {});
    return response;
  }

  @override
  Future<bool> open({bool create = false}) async {
    final response = await _exchange(create ? 'create' : 'open');
    if (response['state'] == 'choose') return false;
    if (response['state'] != 'ready') throw LocalRpcError.unavailable;
    _dataDirectory = response['dataDirectory'] as String;
    _identity = LocalRpcIdentity(
      channel: desktopChannel,
      instanceId: response['instance'] as String,
      clientId: response['client'] as String,
      serverPid: _control.peerPid,
      clientPid: pid,
    );
    return true;
  }

  @override
  Future<DirectoryPreview> preview(String parent) async =>
      _directoryPreview(await _exchange('preview', parent: parent));

  @override
  Future<DirectoryPreview> previewMove(String parent) async {
    _moveApproval = null;
    if (!ready) throw LocalRpcError.disconnected;
    final reply = await _exchange('previewMove', parent: parent);
    final location = _directoryPreview(reply);
    _moveApproval = reply['approval'] as String;
    return location;
  }

  @override
  Future<void> confirmMove() async {
    final approval = _moveApproval;
    _moveApproval = null;
    if (!ready || approval == null) {
      throw const StorageFailure('move-not-approved');
    }
    final reply = await _exchange('confirmMove', approval: approval);
    if (reply['state'] != 'moved') throw LocalRpcError.invalidResult;
  }

  @override
  Future<UpgradePreview> previewUpgrade(String parent) async {
    _approval = null;
    final reply = await _exchange('previewUpgrade', parent: parent);
    _approval = reply['approval'] as String;
    return (
      location: _directoryPreview(reply),
      count: reply['count'] as int,
      from: reply['from'] as int,
      to: reply['to'] as int,
    );
  }

  @override
  Future<void> confirmUpgrade() async {
    final approval = _approval;
    _approval = null;
    if (approval == null || ready) {
      throw const StorageFailure('upgrade-not-approved');
    }
    final result = await _exchange('upgrade', approval: approval);
    if (result['state'] != 'upgraded') throw LocalRpcError.invalidResult;
  }

  @override
  Future<WorkspaceFolderPreview> previewWorkspace(String path) async {
    _workspaceApproval = null;
    final RpcValues reply = await _exchange('workspacePreview', path: path);
    final Object? approval = reply['approval'];
    final Object? canonical = reply['path'];
    final Object? name = reply['name'];
    final Object? fileCount = reply['fileCount'];
    final Object? rejected = reply['rejectedCount'];
    final Object? unreadable = reply['unreadableCount'];
    final Object? truncated = reply['truncated'];
    final Object? existing = reply['alreadyAuthorized'];
    if (approval is! String ||
        canonical is! String ||
        name is! String ||
        fileCount is! int ||
        rejected is! int ||
        unreadable is! int ||
        truncated is! bool ||
        existing is! bool) {
      throw LocalRpcError.invalidResult;
    }
    _workspaceApproval = approval;
    return WorkspaceFolderPreview(
      approval: approval,
      path: canonical,
      name: name,
      fileCount: fileCount,
      rejectedCount: rejected,
      unreadableCount: unreadable,
      truncated: truncated,
      alreadyAuthorized: existing,
    );
  }

  @override
  Future<void> confirmWorkspace(String approval) async {
    if (_workspaceApproval == null || _workspaceApproval != approval) {
      throw const StorageFailure('workspace-preview-stale');
    }
    final RpcValues reply = await _exchange(
      'workspaceConfirm',
      approval: approval,
    );
    if (reply['state'] != 'updated') {
      throw LocalRpcError.invalidResult;
    }
    if (_workspaceApproval == approval) _workspaceApproval = null;
  }

  @override
  Future<void> resumeWorkspace(String rootId) async {
    _workspaceApproval = null;
    final RpcValues reply = await _exchange('workspaceResume', rootId: rootId);
    if (reply['state'] != 'updated') {
      throw LocalRpcError.invalidResult;
    }
  }

  @override
  Future<void> disableWorkspace(String rootId) async {
    _workspaceApproval = null;
    final RpcValues reply = await _exchange('workspaceDisable', rootId: rootId);
    if (reply['state'] != 'updated') {
      throw LocalRpcError.invalidResult;
    }
  }

  @override
  Future<CodexSelfCheckResult> codexSelfCheck() async {
    final result = CodexExecutionPort.readSelfCheck(
      await _exchange(CodexExecutionPort.controlMethod),
    );
    if (result == null) throw LocalRpcError.invalidResult;
    return result;
  }

  @override
  Future<RpcValues> request(String method, RpcValues params) async {
    final identity = _identity;
    if (identity == null) throw LocalRpcError.disconnected;
    final client = await LocalRpcClient.connect(identity, timeout: _timeout);
    try {
      if (method == 'work.read' || method == 'work.watch') {
        return await client.readWork(_uuid.v4(), method, params);
      }
      return await client.call(_uuid.v4(), method, params);
    } finally {
      client.close();
    }
  }

  @override
  Future<void> stop() async {
    try {
      final reply = await _exchange('stop');
      if (reply['state'] != 'stopped') throw LocalRpcError.unavailable;
    } on StorageFailure {
      rethrow;
    } catch (_) {
      disconnect();
      throw LocalRpcError.disconnected;
    }
    disconnect();
  }

  @override
  Future<void> pauseNewWork(bool paused) async {
    final reply = await _exchange('pauseNewWork', paused: paused);
    if (reply['state'] != 'updated' || reply['paused'] != paused) {
      throw LocalRpcError.invalidResult;
    }
  }

  @override
  void disconnect() {
    _moveApproval = null;
    _dataDirectory = '';
    _workspaceApproval = null;
    _identity = null;
    _control.close();
  }
}

Future<void> runWindowsBackground() {
  final host = WindowsStorageHost();
  return serveWindowsNotes(
    scope: _scope,
    host: host,
    device: _localDevice(host),
  );
}

typedef SmokePeers = ({
  Future<bool> Function(int) accept,
  bool Function(RpcValues) dropReply,
});

Future<bool> _accept(
  WindowsNamedPipe control,
  SmokePeers? peers, {
  bool resident = false,
}) async {
  while (true) {
    try {
      if (resident && peers == null) {
        await control.acceptApplication();
      } else {
        await control.acceptApplication().timeout(const Duration(minutes: 15));
      }
      if (peers != null && !await peers.accept(control.peerPid)) {
        control.disconnect();
        continue;
      }
      return true;
    } on TimeoutException {
      control.close();
      return false;
    } on PipeFailure catch (e) {
      if (e != PipeFailure.denied) rethrow;
      control.disconnect();
    }
  }
}

// A lost window can reconnect. Only an explicit stop or approved move exits.
Future<({StorageEstimate? move})?> _window(
  WindowsNamedPipe control,
  DesktopStorage storage,
  DesktopNotes notes,
  DesktopLeads leads,
  DesktopAppIconRpc appIcons,
  DesktopWorkspaces workspaces,
  DesktopWork work,
  DesktopCompanionHost companion,
  DesktopPartnerLinkControl? partnerLinkControl,
  SmokePeers? peers,
  Directory? sandbox,
) async {
  final identity = LocalRpcIdentity(
    channel: storage.channel,
    instanceId: _uuid.v4(),
    clientId: _uuid.v4(),
    serverPid: pid,
    clientPid: control.peerPid,
  );
  late final LocalRpcServer server;
  final moves = _MoveControl(storage, sandbox);
  final WorkspaceControlHandler workspaceControl = WorkspaceControlHandler(
    workspaces,
  );
  server = LocalRpcServer.listen(
    identity: identity,
    storage: storage,
    watch: (caller, method, params, cancelled) => method.startsWith('work.')
        ? work.watchRpc(caller, method, params, cancelled)
        : workspaces.watchRpc(caller, method, params, cancelled),
    handler: peers == null
        ? (caller, method, params) async {
            if (method == 'partnerLink.control' && partnerLinkControl != null) {
              return partnerLinkControl.poll(
                params['action'] as String,
                network: params['cursor'] as int?,
              );
            }
            if (companion.handles(method)) {
              return companion.handle(caller, method, params);
            }
            if (method.startsWith('work.')) {
              return work.handle(caller, method, params);
            }
            if (method.startsWith('lead.')) {
              return leads.handle(caller, method, params);
            }
            if (method.startsWith('appearance.icon.')) {
              return appIcons.handle(caller, method, params);
            }
            if (method.startsWith('workspace.')) {
              return workspaces.handleRpc(caller, method, params);
            }
            return notes.handle(caller, method, params);
          }
        : (caller, method, params) async {
            final RpcValues result;
            if (companion.handles(method)) {
              result = await companion.handle(caller, method, params);
            } else if (method.startsWith('work.')) {
              result = await work.handle(caller, method, params);
            } else if (method.startsWith('lead.')) {
              result = await leads.handle(caller, method, params);
            } else if (method.startsWith('appearance.icon.')) {
              result = await appIcons.handle(caller, method, params);
            } else if (method.startsWith('workspace.')) {
              result = await workspaces.handleRpc(caller, method, params);
            } else {
              result = await notes.handle(caller, method, params);
            }
            if (method == 'note.save' && peers.dropReply(result)) {
              // Fault injection happens only after the real database commit.
              server.disconnectPeer();
            }
            return result;
          },
    timeout: _timeout,
  );
  try {
    await _send(control, {
      'state': 'ready',
      'dataDirectory': storage.root.directory.absolute.path,
      'instance': identity.instanceId,
      'client': identity.clientId,
    });
    while (true) {
      final request = await _read(control, null);
      final Object? action = request['action'];
      if (action is String &&
          WorkspaceControlHandler.actions.contains(action)) {
        final RpcValues? reply = await workspaceControl.handle(request);
        if (reply != null) {
          await _send(control, reply);
          continue;
        }
      }
      if (request.length == 1 &&
          request['action'] == CodexExecutionPort.controlMethod) {
        await _codexSelfCheck(control);
        continue;
      }
      if (request['action'] == 'pauseNewWork' &&
          request['paused'] is bool &&
          request.length == 2) {
        final bool paused = request['paused'] as bool;
        work.setPausedNewWork(paused);
        await _send(control, {'state': 'updated', 'paused': paused});
        continue;
      }
      if (action == 'previewMove') {
        await _send(control, await moves.preview(request, control.peerPid));
        continue;
      }
      if (action == 'confirmMove' ||
          (action == 'stop' && request.length == 1)) {
        try {
          final move = action == 'confirmMove' ? moves.take(request) : null;
          await server.drainWrites(timeout: const Duration(seconds: 3));
          if (companion.busy) {
            await _send(control, {'error': 'writers-active'});
            continue;
          }
          return (move: move);
        } on StorageFailure catch (error) {
          await _send(control, {'error': error.code});
          continue;
        } on LocalRpcError catch (e) {
          if (e != LocalRpcError.writesPending) rethrow;
          await _send(control, {'error': 'writers-active'});
          continue;
        }
      }
      await _send(control, {'error': 'unexpected-request'});
    }
  } on PipeFailure {
    return null;
  } finally {
    await server.close(timeout: _timeout);
    await partnerLinkControl?.detachWindow();
  }
}

Future<void> serveWindowsNotes({
  required String scope,
  required StorageHost host,
  required String device,
  Directory? sandbox,
  Future<void>? cancelFixture,
  SmokePeers? peers,
  bool selfCheckOnly = false,
  bool production = false,
}) async {
  if (peers != null && (sandbox == null || cancelFixture == null)) {
    throw const StorageFailure('invalid-fixture');
  }
  if (selfCheckOnly &&
      (sandbox != null || cancelFixture != null || peers != null)) {
    throw const StorageFailure('invalid-fixture');
  }
  if (production && !selfCheckOnly) {
    throw const StorageFailure('invalid-fixture');
  }
  final control = WindowsNamedPipe.listen(scope);
  if (sandbox != null && cancelFixture != null) {
    unawaited(cancelFixture.then((_) => control.close()));
  }
  const account = 'windows-local';
  try {
    if (!await _accept(control, peers)) return;
    if (selfCheckOnly) {
      await _waitForSelfCheck(control, production: production);
      return;
    }
    StorageEstimate? selection;
    DesktopNotesUpgrade? upgrade;
    String? approval;
    var legacy = false;
    while (true) {
      final request = await _read(control, null);
      final action = request['action'];
      if (action == 'stop' && request.length == 1) {
        await _stopped(control);
        return;
      }
      if (action == CodexExecutionPort.controlMethod && request.length == 1) {
        await _codexSelfCheck(control);
        continue;
      }
      var admitted = false;
      try {
        if (action == 'upgrade' &&
            request.length == 2 &&
            legacy &&
            sandbox == null &&
            approval != null &&
            request['approval'] == approval &&
            upgrade != null) {
          final plan = upgrade;
          approval = null;
          upgrade = null;
          await plan.confirm(approved: true);
          legacy = false;
          await _send(control, {'state': 'upgraded'});
          continue;
        }
        // Approval belongs to the most recent preview on this control pipe.
        approval = null;
        upgrade = null;
        if (action == 'previewUpgrade' &&
            request.length == 2 &&
            request['parent'] is String &&
            legacy &&
            sandbox == null) {
          final parent = request['parent'] as String;
          final plan = await DesktopNotesUpgrade.preview(
            channel: desktopChannel,
            accountId: account,
            deviceId: device,
            destinationParent: Directory(parent),
            host: host,
          );
          upgrade = plan;
          approval = _uuid.v4();
          final estimate = plan.estimate;
          await _send(control, {
            'approval': approval,
            'destination': estimate.destination.path,
            'peak': estimate.peakBytes,
            'available': estimate.availableBytes,
            'count': plan.recordCount,
            'from': plan.fromVersion,
            'to': plan.toVersion,
          });
          continue;
        }
        if (action == 'preview' &&
            request.length == 2 &&
            request['parent'] is String) {
          selection = null;
          final requested = request['parent'] as String;
          if (peers != null && requested != '@smoke') {
            throw const StorageFailure('invalid-path');
          }
          final path = peers != null ? sandbox!.path : requested;
          if (sandbox != null && sandbox.path != path) {
            throw const StorageFailure('invalid-path');
          }
          final preview = DesktopStorage.previewFirstUse(
            host: host,
            channel: desktopChannel,
            accountId: account,
            deviceId: device,
            parent: Directory(path),
          );
          selection = preview;
          await _send(control, {
            'destination': preview.destination.path,
            'available': preview.availableBytes,
            'peak': preview.peakBytes,
          });
          continue;
        }
        if (request.length != 1 ||
            (action != 'open' && action != 'create') ||
            (action == 'create' && selection == null)) {
          throw const StorageFailure('unexpected-request');
        }
        final moved = await runDesktopBackground(
          host: host,
          channel: desktopChannel,
          accountId: account,
          deviceId: device,
          firstUsePreview: action == 'create' ? selection : null,
          resumeValidation: _moveValidation,
          serve: (storage) async {
            admitted = true;
            return _serveOpenStorage(control, storage, device, peers, sandbox);
          },
        );
        await _stopped(control, moved: moved);
        return;
      } on StorageFailure catch (e) {
        selection = null;
        approval = null;
        upgrade = null;
        if (e.code == 'database-upgrade-required') legacy = true;
        if (admitted) {
          await _stopped(control, error: e.code);
          return;
        }
        await _send(
          control,
          e.code == 'choose-root' ? {'state': 'choose'} : {'error': e.code},
        );
      }
    }
  } finally {
    control.close();
  }
}
