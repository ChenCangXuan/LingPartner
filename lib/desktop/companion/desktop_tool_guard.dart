import '../executors/work_tool_port.dart';
import '../local_rpc_types.dart';

/// Check each new instruction. Stopping or inspecting a running tool never
/// depends on whether the user still allows new work.
final class DesktopToolGuard implements WorkToolPort {
  DesktopToolGuard._(this._port, this._check);
  final WorkToolPort _port;
  final Future<void> Function() _check;

  static Future<WorkToolPort> open(
    DesktopWorkCall? request, {
    required String provider,
    required String root,
    required bool writable,
    String? path,
    required Future<WorkToolPort> Function() launch,
  }) async {
    Future<void> check() async {
      const failure = WorkToolFailure('无法核对执行工具设置，请重新连接电脑。');
      if (request == null) throw failure;
      final reply = await request('office.request', {
        'action': 'tools',
        'request': 'check',
        'provider': provider,
        'root': root,
        'writable': writable,
        'path': ?path,
      });
      if (reply['allowed'] != true) {
        throw WorkToolFailure(reply['error'] as String? ?? failure.message);
      }
    }

    await check();
    return DesktopToolGuard._(await launch(), check);
  }

  @override
  String get sessionId => _port.sessionId;
  @override
  bool get connected => _port.connected;
  @override
  bool get running => _port.running;
  @override
  bool get canInterrupt => _port.canInterrupt;
  @override
  Stream<void> get changes => _port.changes;
  @override
  List<WorkToolLine> get lines => _port.lines;
  @override
  List<WorkToolAsk> get requests => _port.requests;
  @override
  Future<void> interrupt() => _port.interrupt();
  @override
  Future<void> close() => _port.close();
  @override
  Future<void> send(String text, {required String operationId}) async {
    await _check();
    await _port.send(text, operationId: operationId);
  }

  @override
  Future<void> answer(
    String requestId, {
    String? optionId,
    String? text,
  }) async {
    await _check();
    await _port.answer(requestId, optionId: optionId, text: text);
  }
}
