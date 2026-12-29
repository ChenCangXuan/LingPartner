/// 同步帧通道：把帧写信封桥接到真实加密配对通道的逐帧收发。
///
/// [PartnerLinkChannel] 的 `send` / `receive` 是仓内真实 Noise IK 加密帧接口，
/// 单帧上限 8 KiB。同步批可达 256 KiB，因此这里只做分段与重组，不做任何
/// 自制冷端加密；分段失败或通道关闭一律抛出，不伪造发送成功。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'partner_link_channel.dart';

abstract interface class DeviceSyncFrameChannel {
  Future<void> send(Map<String, Object?> frame);

  /// 收到下一整帧；到超时仍无完整帧返回 null，通道关闭或校验失败抛出。
  Future<Map<String, Object?>?> receive({Duration timeout});

  Future<void> close();

  bool get isClosed;
}

final class _Assembly {
  _Assembly(this.total);

  final int total;
  final Map<int, String> parts = <int, String>{};
}

/// 真实配对通道上的同步帧适配器。
final class PartnerLinkChannelFrameAdapter implements DeviceSyncFrameChannel {
  PartnerLinkChannelFrameAdapter(this._channel);

  static const int _chunkBytes = 4096;
  static const int _maxAssemblies = 8;
  static const int _maxSegmentBytes = 8000;

  final PartnerLinkChannel _channel;
  int _nextId = 1;
  final Map<int, _Assembly> _assemblies = <int, _Assembly>{};
  final List<Map<String, Object?>> _decoded = <Map<String, Object?>>[];

  @override
  bool get isClosed => _channel.isClosed;

  @override
  Future<void> send(Map<String, Object?> frame) async {
    if (_channel.isClosed) {
      throw StateError('sync frame channel closed');
    }
    final Uint8List raw = Uint8List.fromList(
      utf8.encode(jsonEncode(frame)),
    );
    final int count = (raw.length + _chunkBytes - 1) ~/ _chunkBytes;
    final int segmentId = _nextId++;
    for (int index = 0; index < count; index++) {
      final int start = index * _chunkBytes;
      final int end = start + _chunkBytes < raw.length
          ? start + _chunkBytes
          : raw.length;
      final String data = base64Encode(raw.sublist(start, end));
      final String text = jsonEncode(<String, Object?>{
        's': segmentId,
        'i': index,
        'n': count,
        'd': data,
      });
      if (utf8.encode(text).length > _maxSegmentBytes) {
        throw StateError('sync segment too large');
      }
      await _channel.send(text);
      if (count > 1) {
        // 给对端通道留出收帧与解密的时间，避免小帧上限造成积压。
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }
  }

  @override
  Future<Map<String, Object?>?> receive({
    Duration timeout = const Duration(milliseconds: 200),
  }) async {
    if (_decoded.isNotEmpty) return _decoded.removeAt(0);
    while (true) {
      final String text;
      try {
        text = await _channel.receive(timeout);
      } on Object {
        if (_channel.isClosed) rethrow;
        return null;
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(text);
      } on FormatException {
        throw StateError('sync frame segment not json');
      }
      if (decoded is! Map) throw StateError('sync frame segment not object');
      final Map<String, Object?> map = <String, Object?>{
        for (final MapEntry<Object?, Object?> entry in decoded.entries)
          '${entry.key}': entry.value,
      };
      if (!map.containsKey('s')) {
        return map;
      }
      final Object? s = map['s'];
      final Object? i = map['i'];
      final Object? n = map['n'];
      final Object? d = map['d'];
      if (s is! int || i is! int || n is! int || n < 1 || d is! String ||
          i < 0 || i >= n) {
        throw StateError('sync frame segment invalid');
      }
      final _Assembly assembly;
      final _Assembly? existing = _assemblies[s];
      if (existing == null) {
        if (_assemblies.length >= _maxAssemblies) {
          throw StateError('too many partial sync frames');
        }
        assembly = _Assembly(n);
        _assemblies[s] = assembly;
      } else {
        if (existing.total != n) {
          throw StateError('sync frame segment total mismatch');
        }
        assembly = existing;
      }
      if (assembly.parts.containsKey(i)) {
        throw StateError('sync frame segment duplicate');
      }
      assembly.parts[i] = d;
      if (assembly.parts.length < assembly.total) continue;
      _assemblies.remove(s);
      final BytesBuilder builder = BytesBuilder(copy: false);
      for (int part = 0; part < n; part++) {
        final String? encoded = assembly.parts[part];
        if (encoded == null) throw StateError('sync frame segment missing');
        builder.add(base64Decode(encoded));
      }
      final Object? full;
      try {
        full = jsonDecode(utf8.decode(builder.takeBytes()));
      } on Object {
        throw StateError('sync frame payload invalid');
      }
      if (full is! Map) throw StateError('sync frame payload not object');
      final Map<String, Object?> frame = <String, Object?>{
        for (final MapEntry<Object?, Object?> entry in full.entries)
          '${entry.key}': entry.value,
      };
      if (_decoded.isEmpty) return frame;
      _decoded.add(frame);
    }
  }

  @override
  Future<void> close() => _channel.close();
}
