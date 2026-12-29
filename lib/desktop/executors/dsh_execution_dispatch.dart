import 'dsh_execution_models.dart';
import 'dsh_execution_port.dart';
import 'dsh_execution_request.dart';

/// Executes one parsed request whose fields are already allow-listed.
Future<Object?> executeDshRequest(
  DshExecutionPort port,
  DshForegroundRequest request,
) async {
  switch (request.action) {
    case 'list':
      return (await port.listSessions(cursor: request.cursor)).toWire();
    case 'history':
      return (await port.readHistory(
        _session(request),
        throughSeq: _integer(request.throughSeq, 'throughSeq'),
        beforeSeq: request.beforeSeq,
      )).toWire();
    case 'follow':
      return port
          .follow(_session(request), capability: request.capability)
          .map((event) => event.toWire());
    case 'queue':
      return (await port.sendPrompt(
        _session(request),
        text: _text(request.text, 'text'),
        mode: DshPromptMode.queue,
        requestId: _text(request.requestId, 'requestId'),
      )).toWire();
    case 'steer':
      return (await port.sendPrompt(
        _session(request),
        text: _text(request.text, 'text'),
        mode: DshPromptMode.steer,
        requestId: _text(request.requestId, 'requestId'),
      )).toWire();
    case 'update-queue':
      final text = request.text;
      await port.updateQueuedPrompt(
        _session(request),
        itemId: _text(request.itemId, 'itemId'),
        action: text == null
            ? const DshQueueAction.remove()
            : DshQueueAction.edit(text),
      );
      return null;
    case 'cancel-session':
      return (await port.cancelWholeSession(
        _session(request),
        confirmed: request.confirmed,
      )).toWire();
    case 'stop-turn':
      return (await port.stopCurrentTurn(
        _session(request),
        expectedTurn: _integer(request.expectedTurn, 'expectedTurn'),
      )).toWire();
    case 'approval':
    case 'question':
      throw const DshExecutionException(
        'pending-request-required',
        'Pending requests must come from the live event stream.',
      );
    default:
      throw const DshExecutionException(
        'invalid-request',
        'The foreground action is not supported.',
      );
  }
}

String _session(DshForegroundRequest request) =>
    _text(request.sessionId, 'sessionId');

String _text(String? value, String field) {
  if (value == null || value.trim().isEmpty) {
    throw DshExecutionException(
      'invalid-request',
      'The field $field is missing.',
    );
  }
  return value;
}

int _integer(int? value, String field) {
  if (value == null) {
    throw DshExecutionException(
      'invalid-request',
      'The field $field is missing.',
    );
  }
  return value;
}
