part of 'blob_transfer.dart';

const int kBlobTransferProtocolVersion = 1;
const int kBlobMinFrameBytes = 512;

abstract final class BlobTransferFrameType {
  static const String hello = 'blob.hello';
  static const String offer = 'blob.offer';
  static const String chunk = 'blob.chunk';
  static const String ack = 'blob.ack';
  static const String complete = 'blob.complete';
  static const String priority = 'blob.priority';
  static const String cancel = 'blob.cancel';
  static const String error = 'blob.error';
}

/// 发送一帧已编码的附件协议消息。
abstract interface class BlobFrameSender {
  Future<void> sendBlobFrame(Map<String, Object?> frame);
}

final class CallbackBlobFrameSender implements BlobFrameSender {
  CallbackBlobFrameSender(this._send);

  final Future<void> Function(Map<String, Object?> frame) _send;

  @override
  Future<void> sendBlobFrame(Map<String, Object?> frame) => _send(frame);
}

/// 经配对会话的加密文本通道发送附件帧。
///
/// 单帧上限不得超过通道的帧上限；协商结果以握手为准。
final class PartnerLinkChannelBlobSender implements BlobFrameSender {
  PartnerLinkChannelBlobSender(
    this._channel, {
    int maxFrameBytes = partnerLinkMaxFrameBytes,
  }) : _maxFrameBytes = maxFrameBytes > partnerLinkMaxFrameBytes
           ? partnerLinkMaxFrameBytes
           : maxFrameBytes;

  final PartnerLinkChannel _channel;
  final int _maxFrameBytes;

  @override
  Future<void> sendBlobFrame(Map<String, Object?> frame) async {
    final String encoded = jsonEncode(frame);
    if (utf8.encode(encoded).length > _maxFrameBytes) {
      throw StateError('blob frame exceeds channel limit');
    }
    await _channel.send(encoded);
  }
}

/// 绑定一条已鉴别的设备同步连接后发送原始字节帧。
final class DeviceSyncConnectionBlobSender implements BlobFrameSender {
  DeviceSyncConnectionBlobSender({
    required this.connection,
    required this.send,
  });

  final DeviceSyncConnection connection;
  final Future<void> Function(Uint8List bytes) send;

  @override
  Future<void> sendBlobFrame(Map<String, Object?> frame) async {
    if (!connection.isLive) {
      throw StateError('blob connection closed');
    }
    await send(Uint8List.fromList(utf8.encode(jsonEncode(frame))));
  }
}

/// 一次附件协议握手的结果。
final class BlobHandshakeResult {
  const BlobHandshakeResult({
    required this.accepted,
    required this.version,
    required this.maxFrameBytes,
    this.reason,
    this.frame,
  });

  final bool accepted;
  final int version;
  final int maxFrameBytes;
  final String? reason;
  final Map<String, Object?>? frame;
}

final class _BlobLease {
  const _BlobLease({
    required this.connectionId,
    required this.authorityDeviceId,
    required this.authorityGeneration,
    required this.sessionId,
    required this.peerDeviceId,
    required this.peerGeneration,
    required this.maxFrameBytes,
  });

  final String connectionId;
  final String authorityDeviceId;
  final int authorityGeneration;
  final String sessionId;
  final String peerDeviceId;
  final int peerGeneration;
  final int maxFrameBytes;
}

final class _BlobFrameHeader {
  const _BlobFrameHeader({
    required this.type,
    required this.deviceId,
    required this.generation,
    required this.sessionId,
    required this.body,
  });

  final String type;
  final String deviceId;
  final int generation;
  final String sessionId;
  final Map<String, Object?> body;
}

Map<String, Object?> _blobFrame(
  SyncAuthority authority,
  String type, [
  Map<String, Object?> fields = const <String, Object?>{},
]) => <String, Object?>{
  'v': kBlobTransferProtocolVersion,
  'type': type,
  'device': authority.deviceId,
  'generation': authority.generation,
  'session': authority.sessionId,
  ...fields,
};

Map<String, Object?> _blobHelloFrame(
  SyncAuthority authority, {
  required int maxFrameBytes,
  int minVersion = kBlobTransferProtocolVersion,
}) => _blobFrame(authority, BlobTransferFrameType.hello, <String, Object?>{
  'minVersion': minVersion,
  'maxFrameBytes': maxFrameBytes,
});

Map<String, Object?> _stringKeyedMap(Object? raw) {
  if (raw is! Map) return <String, Object?>{};
  final Map<String, Object?> out = <String, Object?>{};
  for (final MapEntry<Object?, Object?> entry in raw.entries) {
    if (entry.key is String) out[entry.key! as String] = entry.value;
  }
  return out;
}

_BlobFrameHeader? _parseBlobFrame(Object? raw) {
  if (raw is! Map) return null;
  final Object? version = raw['v'];
  if (version is! int || version != kBlobTransferProtocolVersion) {
    return null;
  }
  final Object? type = raw['type'];
  final Object? device = raw['device'];
  final Object? generation = raw['generation'];
  final Object? session = raw['session'];
  if (type is! String ||
      type.isEmpty ||
      device is! String ||
      device.isEmpty ||
      generation is! int ||
      generation < 1 ||
      session is! String ||
      session.isEmpty) {
    return null;
  }
  return _BlobFrameHeader(
    type: type,
    deviceId: device,
    generation: generation,
    sessionId: session,
    body: _stringKeyedMap(raw),
  );
}

int _blobBase64Length(int rawLength) => ((rawLength + 2) ~/ 3) * 4;

/// 找到能在 [maxFrameBytes] 内装下的最大切片字节数。
int _fitBlobSliceLength({
  required int remaining,
  required int maxFrameBytes,
  required Map<String, Object?> Function(String base64Data) frameBuilder,
}) {
  if (remaining <= 0) return 0;
  int estimated = ((maxFrameBytes - 256) * 3) ~/ 4;
  if (estimated < 1) estimated = 1;
  int slice = remaining < estimated ? remaining : estimated;
  while (slice > 0) {
    final String placeholder = 'A' * _blobBase64Length(slice);
    final int frameBytes = utf8
        .encode(jsonEncode(frameBuilder(placeholder)))
        .length;
    if (frameBytes <= maxFrameBytes) return slice;
    final int overshoot = frameBytes - maxFrameBytes;
    int reduce = ((overshoot * 3) ~/ 4) + 8;
    if (reduce < 1) reduce = 1;
    slice -= reduce;
  }
  return 0;
}

int _frameWireBytes(Map<String, Object?> frame) =>
    utf8.encode(jsonEncode(frame)).length;

bool _sameDigestLists(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (int index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}
