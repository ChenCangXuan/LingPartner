import 'dart:convert';
import 'dart:typed_data';

import 'local_rpc_fields.dart';
import 'local_rpc_types.dart';
import 'storage_root.dart';
import 'windows_named_pipe.dart';
import 'windows_storage_host.dart';

/// Both process ids are supplied by the trusted launcher, never discovered
/// from a hello. Start a fresh endpoint when replacing a window process.
final class LocalRpcIdentity {
  LocalRpcIdentity({
    required this.channel,
    required this.instanceId,
    required this.clientId,
    required this.serverPid,
    required this.clientPid,
  }) : user = WindowsStorageHost().userId {
    if (!validRpcId(instanceId) ||
        !validRpcId(clientId) ||
        serverPid <= 0 ||
        clientPid <= 0) {
      throw LocalRpcError.identity;
    }
  }
  static const version = 1;
  final DesktopChannel channel;
  final String user, instanceId, clientId;
  final int serverPid, clientPid;
  String get scope => 'LingPartner/${channel.name}/$instanceId';
  RpcValues hello(String type) => {
    'type': type,
    'version': version,
    'user': user,
    'channel': channel.name,
    'instance': instanceId,
    'client': clientId,
    'serverPid': serverPid,
    'clientPid': clientPid,
  };

  void verify(RpcValues message, String type) {
    if (message['version'] is! int || message['version'] != version) {
      throw LocalRpcError.version;
    }
    final expected = hello(type);
    if (message.length != expected.length ||
        message['serverPid'] is! int ||
        message['clientPid'] is! int ||
        expected.entries.any((e) => message[e.key] != e.value)) {
      throw LocalRpcError.identity;
    }
  }
}

LocalRpcError rpcTransportError(PipeFailure error) => switch (error) {
  PipeFailure.timeout => LocalRpcError.timeout,
  PipeFailure.closed => LocalRpcError.disconnected,
  PipeFailure.busy => LocalRpcError.busy,
  PipeFailure.denied => LocalRpcError.identity,
  PipeFailure.unavailable => LocalRpcError.unavailable,
};

/// Network-order uint32 length, followed by one bounded UTF-8 JSON object.
Future<RpcValues> readRpcFrame(WindowsNamedPipe pipe, Duration timeout) async {
  final header = await pipe.readExact(4, timeout);
  final size = ByteData.sublistView(header).getUint32(0);
  if (size > WindowsNamedPipe.maxBytes) {
    throw LocalRpcError.tooLarge;
  }
  if (size == 0) {
    throw LocalRpcError.invalidFrame;
  }
  final bytes = await pipe.readExact(size, timeout);
  try {
    final value = jsonDecode(utf8.decode(bytes));
    if (value is RpcValues) {
      return value;
    }
  } on FormatException {
    throw LocalRpcError.invalidFrame;
  }
  throw LocalRpcError.invalidFrame;
}

Future<void> sendRpcFrame(
  WindowsNamedPipe pipe,
  RpcValues message,
  Duration timeout,
) {
  final body = utf8.encode(jsonEncode(message));
  if (body.length > WindowsNamedPipe.maxBytes) {
    throw LocalRpcError.tooLarge;
  }
  final bytes = Uint8List(body.length + 4);
  ByteData.sublistView(bytes).setUint32(0, body.length);
  bytes.setAll(4, body);
  return pipe.write(bytes, timeout);
}
