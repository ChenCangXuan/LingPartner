/// 同步帧泵：在一个已鉴别的连接上驱动 hello 握手、双向收发与断线清理。
library;

import 'dart:async';

import 'device_sync.dart';
import 'device_sync_batch.dart';
import 'device_sync_channel.dart';
import 'device_sync_frames.dart';

final class DeviceSyncPump {
  DeviceSyncPump({
    required this._session,
    required this._connection,
    required this._channel,
    required this._workspace,
    this.onClosed,
  });

  final DeviceSyncSession _session;
  final DeviceSyncConnection _connection;
  final DeviceSyncFrameChannel _channel;
  final String _workspace;
  final Future<void> Function()? onClosed;

  final Completer<void> _handshaken = Completer<void>();
  bool _closed = false;
  bool _helloSent = false;
  Map<String, Object?>? _localHeader;
  Future<void>? _running;
  Future<void> _operationTail = Future<void>.value();
  Future<void> _sendTail = Future<void>.value();

  DeviceSyncConnection get connection => _connection;
  String get workspace => _workspace;
  bool get isClosed => _closed;
  Future<void> get handshaken => _handshaken.future;

  Future<void> start() {
    final Future<void>? existing = _running;
    if (existing != null) return existing;
    final Future<void> future = _run();
    _running = future;
    return future;
  }

  Future<void> _exclusive(Future<void> Function() action) {
    final Future<void> next = _operationTail.then((_) => action());
    _operationTail = next.catchError((Object _) {});
    return next;
  }

  Future<void> _sendFrame(Map<String, Object?> frame) {
    final Future<void> next = _sendTail.then((_) => _channel.send(frame));
    _sendTail = next.catchError((Object _) {});
    return next;
  }

  Future<void> _run() async {
    try {
      final Map<String, Object?>? hello = await _session.localHello(
        connection: _connection,
        workspace: _workspace,
      );
      if (hello == null) {
        _fail();
        return;
      }
      _localHeader = hello;
      await _sendFrame(hello);
      _helloSent = true;
      while (!_closed && _connection.isLive && !_channel.isClosed) {
        final Map<String, Object?>? frame = await _channel.receive(
          timeout: const Duration(milliseconds: 200),
        );
        if (_closed || !_connection.isLive) break;
        if (frame == null) continue;
        await _exclusive(() => _dispatch(frame));
      }
    } on Object {
      // 通道断开、解密失败或写入失败：停止推送，不伪造成功。
    } finally {
      await _dispose();
    }
  }

  Future<void> _dispatch(Map<String, Object?> frame) async {
    final String type = '${frame['type'] ?? ''}';
    switch (type) {
      case DeviceSyncFrameType.hello:
        final DeviceSyncHandshake result = await _session.handleHello(
          _connection,
          frame,
        );
        if (!result.accepted) {
          _fail();
          return;
        }
        if (!_helloSent && result.frame != null) {
          await _sendFrame(result.frame!);
          _helloSent = true;
        }
        if (!_handshaken.isCompleted) _handshaken.complete();
        await _drainOutboundNow();
      case DeviceSyncFrameType.changesPull:
        final DeviceSyncOutboundBatch batch = await _session.handlePull(
          _connection,
          frame,
        );
        await _sendBatch(batch);
      case DeviceSyncFrameType.changesPush:
        final DeviceSyncReceipt receipt = await _session.handlePush(
          _connection,
          frame,
        );
        if (receipt.frame != null) await _sendFrame(receipt.frame!);
        if (receipt.result == DeviceSyncResult.unauthorized) _fail();
      case DeviceSyncFrameType.changesAck:
        final DeviceSyncResult result = await _session.handleAck(
          _connection,
          frame,
        );
        if (result == DeviceSyncResult.ok) await _drainOutboundNow();
      case DeviceSyncFrameType.snapshotManifest:
        final DeviceSyncReceipt receipt = await _session
            .handleSnapshotManifest(_connection, frame);
        if (receipt.result == DeviceSyncResult.unauthorized) _fail();
      case DeviceSyncFrameType.snapshotChunk:
        final DeviceSyncReceipt receipt = await _session.handleSnapshotChunk(
          _connection,
          frame,
        );
        if (receipt.frame != null) await _sendFrame(receipt.frame!);
        if (receipt.result == DeviceSyncResult.unauthorized) _fail();
      default:
        break;
    }
  }

  Future<void> _sendBatch(DeviceSyncOutboundBatch batch) async {
    if (batch.isEmpty) return;
    await _sendFrame(batch.frame);
    for (final Map<String, Object?> frame in batch.trailingFrames) {
      await _sendFrame(frame);
    }
    final DeviceSyncResult result = await _session.markDelivered(
      _connection,
      batch,
    );
    if (result != DeviceSyncResult.ok) _fail();
  }

  Future<void> drainOutbound() => _exclusive(_drainOutboundNow);

  Future<void> _drainOutboundNow() async {
    if (_closed || !_connection.isLive) return;
    if (!_handshaken.isCompleted) return;
    for (int round = 0; round < 4096; round++) {
      final DeviceSyncOutboundBatch batch = await _session.nextOutbound(
        connection: _connection,
        peerDeviceId: _connection.peerDeviceId,
        peerGeneration: _connection.peerGeneration,
        workspace: _workspace,
      );
      if (batch.isEmpty) return;
      await _sendBatch(batch);
      if (_closed) return;
    }
  }

  Future<void> requestPull({int afterSeq = 0, int limit = 100}) async {
    await _exclusive(() async {
      final Map<String, Object?>? header = _localHeader;
      if (header == null || _closed || !_helloSent) return;
      final Map<String, Object?> pull = <String, Object?>{
        'v': kDeviceSyncVersion,
        'type': DeviceSyncFrameType.changesPull,
        'device': header['device'],
        'generation': header['generation'],
        'session': header['session'],
        'workspace': header['workspace'],
        'afterSeq': afterSeq,
        'limit': limit,
      };
      await _sendFrame(pull);
    });
  }

  void _fail() {
    _closed = true;
    if (!_handshaken.isCompleted) _handshaken.complete();
  }

  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    try {
      await _channel.close();
    } on Object {
      // 通道已关闭不重复处理。
    }
    if (!_handshaken.isCompleted) _handshaken.complete();
  }

  Future<void> _dispose() async {
    _closed = true;
    if (!_handshaken.isCompleted) _handshaken.complete();
    await _session.releaseConnection(_connection);
    try {
      await _channel.close();
    } on Object {
      // 断开后清理失败不吞掉原错误，也不重试。
    }
    await onClosed?.call();
  }
}
