/// 手机与 Windows 灵伙伴之间的有界复用字节流。
///
/// 底层只使用现有 SecureChannel 的 Noise IK 安全通道，不调用 DSH / Host Kit，
/// 不向对端开放任何 RPC 或命令执行。只有手机端能发起新逻辑流，电脑端只能在
/// 已有流上收发字节；每条流独立帧界、独立关闭，异常使整条连接结束且不补发。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart'
    show RemoteTransportMode, SecureChannel, SecureChannelClosed;

import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_network_preferences.dart';

/// 旧版电脑的兼容设置，仅在明确指定时使用。
const int partnerPeerMaxStreams = 6;

/// 加密帧在 [partnerLinkMaxFrameBytes] 之上允许的认证开销上限。
/// 与 [PartnerLinkChannel] 的 `_maxPending` 和 TCP 帧界保持一致。
const int partnerPeerTransportMaxBytes = partnerLinkMaxFrameBytes + 64;

enum _PartnerPeerSide { phone, desktop }

/// 帧类型闭集。只承载流边界与字节，不含方法名或命令字段。
enum _PartnerPeerFrameType { open, data, close, failed }

class _PartnerPeerFrame {
  const _PartnerPeerFrame(
    this.type,
    this.streamId, {
    required this.pairing,
    this.data,
  });

  final _PartnerPeerFrameType type;
  final int streamId;
  final bool pairing;
  final Uint8List? data;

  /// `1B type | 1B pairing | 4B streamId | 2B length | payload`。
  Uint8List encode() {
    final payload = data ?? const <int>[];
    final frame = Uint8List(8 + payload.length);
    frame[0] = type.index + 1;
    frame[1] = pairing ? 1 : 0;
    final view = ByteData.sublistView(frame);
    view.setUint32(2, streamId, Endian.big);
    view.setUint16(6, payload.length, Endian.big);
    frame.setRange(8, frame.length, payload);
    return frame;
  }

  static _PartnerPeerFrame decode(Uint8List frame) {
    if (frame.length < 8 || frame.length > 8 + partnerPeerTransportMaxBytes) {
      partnerLinkInvalid();
    }
    final rawType = frame[0];
    if (rawType < 1 || rawType > _PartnerPeerFrameType.values.length) {
      partnerLinkInvalid();
    }
    final pairingByte = frame[1];
    if (pairingByte > 1) {
      partnerLinkInvalid();
    }
    final view = ByteData.sublistView(frame);
    final streamId = view.getUint32(2, Endian.big);
    final length = view.getUint16(6, Endian.big);
    if (length != frame.length - 8) {
      partnerLinkInvalid();
    }
    final type = _PartnerPeerFrameType.values[rawType - 1];
    final payload = Uint8List.fromList(Uint8List.sublistView(frame, 8));
    if (type == _PartnerPeerFrameType.data) {
      if (payload.isEmpty || pairingByte != 0 || streamId == 0) {
        partnerLinkInvalid();
      }
      return _PartnerPeerFrame(type, streamId, pairing: false, data: payload);
    }
    if (payload.isNotEmpty ||
        streamId == 0 ||
        (type != _PartnerPeerFrameType.open && pairingByte != 0)) {
      partnerLinkInvalid();
    }
    return _PartnerPeerFrame(type, streamId, pairing: pairingByte == 1);
  }
}

/// 一条逻辑流，承载现有 [PartnerLinkTransport] 字节接口。
final class PartnerPeerStreamChannel implements PartnerLinkTransport {
  PartnerPeerStreamChannel._(this._owner, this.id, this._pairing);

  final PartnerPeerStream _owner;
  final int id;
  final bool _pairing;
  final StreamController<Uint8List> _incoming = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();
  bool _closed = false;

  /// 本条流是否承载配对阶段。
  bool get pairing => _pairing;

  /// 底层真实传输路径，按协商结果如实上报。
  RemoteTransportMode get mode => _owner.mode;

  /// 本条流的结束，关闭后即使无人订阅也不会挂起。
  Future<void> get done => _done.future;

  @override
  Stream<Uint8List> get incoming {
    final budget = _owner.preferences;
    if (budget == null || budget.kibPerSecond <= 0) return _incoming.stream;
    return _incoming.stream.asyncMap((bytes) async {
      final wait = budget.pace(bytes.length);
      if (wait != null) await wait;
      return bytes;
    });
  }

  @override
  Future<void> send(Uint8List bytes) {
    if (_closed) {
      return Future<void>.error(
        const PartnerLinkRefusal(PartnerLinkCode.unavailable, '这条流已经关闭。'),
      );
    }
    if (bytes.isEmpty || bytes.length > partnerPeerTransportMaxBytes) {
      partnerLinkInvalid();
    }
    final wait = _owner.preferences?.pace(bytes.length);
    if (wait == null) return _owner._sendData(this, bytes);
    return wait.then((_) {
      if (_closed) {
        throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '连接已关闭。');
      }
      return _owner._sendData(this, bytes);
    });
  }

  /// 只关闭本条流，不影响同一连接上的其他流。
  @override
  Future<void> close() => _owner._closeStream(this);

  void _deliver(Uint8List bytes) {
    if (!_closed && !_incoming.isClosed) {
      _incoming.add(bytes);
    }
  }

  void _complete() {
    if (_closed) {
      return;
    }
    _closed = true;
    if (!_incoming.isClosed) {
      unawaited(_incoming.close());
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  void _fail(Object error) {
    if (_closed) {
      return;
    }
    _closed = true;
    if (!_incoming.isClosed) {
      _incoming.addError(error);
      unawaited(_incoming.close());
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

/// 一条 SecureChannel 上的有界复用连接。
///
/// [phone] 与 [desktop] 按实际侧别限制帧行为：只有手机端能发送 open 帧，
/// 只有电脑端能接收 open 帧并向外暴露 [incoming]。双方都能在已有流上双向
/// 收发字节和单独关闭流。
final class PartnerPeerStream {
  PartnerPeerStream._(
    this._channel,
    this._side, {
    this.preferences,
    this.maxStreams,
  });

  final PartnerNetworkPreferences? preferences;
  final int? maxStreams;

  /// 手机侧入口：唯一允许发起新逻辑流的一端。
  static PartnerPeerStream phone(
    SecureChannel channel, {
    PartnerNetworkPreferences? preferences,
    int? maxStreams,
  }) => PartnerPeerStream._(
    channel,
    _PartnerPeerSide.phone,
    preferences: preferences,
    maxStreams: maxStreams,
  ).._listen();

  /// Windows 灵伙伴侧入口：只接收手机发起的逻辑流。
  static PartnerPeerStream desktop(SecureChannel channel) =>
      PartnerPeerStream._(channel, _PartnerPeerSide.desktop).._listen();

  final SecureChannel _channel;
  final _PartnerPeerSide _side;
  final Map<int, PartnerPeerStreamChannel> _streams =
      <int, PartnerPeerStreamChannel>{};
  int _highestReceived = 0;
  final StreamController<({bool pairing, PartnerLinkTransport transport})>
  _incoming =
      StreamController<({bool pairing, PartnerLinkTransport transport})>();
  final Completer<void> _done = Completer<void>();
  int _nextId = 1;
  bool _closed = false;
  bool _listening = false;

  /// 底层真实传输路径，禁止硬编码默认值。
  RemoteTransportMode get mode => _channel.mode;
  RemoteTransportMode? get measuredMode => _channel.measuredMode;

  /// 整条连接的结束，关闭后即使无人订阅也不会挂起。
  Future<void> get done => _done.future;

  /// 桌面侧按到达顺序接收手机发起的流，附带 pairing 与字节接口。
  Stream<({bool pairing, PartnerLinkTransport transport})> get incoming =>
      _incoming.stream;

  /// 手机侧开一条新流；[pairing] 表示配对阶段通道。
  ///
  /// 可按本人偏好限制外出并发，超过时排队，结束后重新检查当前连接。
  /// 每条流取唯一递增编号，关闭后编号不复用。
  Future<PartnerLinkTransport> open({bool pairing = false}) async {
    if (_side != _PartnerPeerSide.phone) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '只有手机能发起新流。',
      );
    }
    if (_closed) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '对端连接已关闭。');
    }
    while (!_closed &&
        (preferences?.concurrency ?? 0) > 0 &&
        _streams.length >= preferences!.concurrency) {
      await Future.any(_streams.values.map((stream) => stream.done));
    }
    if (_closed ||
        (maxStreams != null && _streams.length >= maxStreams!) ||
        _nextId > 0xffffffff) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '并发流数量已达上限。');
    }
    final id = _nextId++;
    final stream = PartnerPeerStreamChannel._(this, id, pairing);
    _streams[id] = stream;
    try {
      await _send(
        _PartnerPeerFrame(
          _PartnerPeerFrameType.open,
          id,
          pairing: pairing,
        ).encode(),
      );
      if (_closed) {
        throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '连接已断开。');
      }
      return stream;
    } on Object {
      _terminateAll(
        const PartnerLinkRefusal(PartnerLinkCode.unavailable, '建立会话失败。'),
      );
      rethrow;
    }
  }

  /// 关闭整条连接，连带结束所有流，不补发缓存字节。
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    for (final stream in [..._streams.values]) {
      stream._complete();
    }
    _streams.clear();
    if (!_incoming.isClosed) {
      unawaited(_incoming.close());
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
    await _channel.close();
  }

  void _listen() {
    if (_listening) {
      return;
    }
    _listening = true;
    _channel.listen(onMessage: _onMessage, onClosed: _onChannelClosed);
  }

  void _onChannelClosed(SecureChannelClosed reason) {
    if (_closed) {
      return;
    }
    _closed = true;
    final refusal = PartnerLinkRefusal(PartnerLinkCode.unavailable, '对端连接已断开。');
    for (final stream in [..._streams.values]) {
      stream._fail(refusal);
    }
    _streams.clear();
    if (!_incoming.isClosed) {
      _incoming.addError(refusal);
      unawaited(_incoming.close());
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  void _onMessage(Uint8List message) {
    if (_closed) {
      return;
    }
    final _PartnerPeerFrame frame;
    try {
      frame = _PartnerPeerFrame.decode(message);
    } on Object catch (error) {
      _terminateAll(error);
      return;
    }
    final id = frame.streamId;
    // Close and a final reply may cross on the wire. A retired stream is
    // never reused, so late traffic cannot enter another request.
    if ((frame.type == _PartnerPeerFrameType.data ||
            frame.type == _PartnerPeerFrameType.close) &&
        !_streams.containsKey(id)) {
      final highest = _side == _PartnerPeerSide.desktop
          ? _highestReceived
          : _nextId - 1;
      if (id <= highest) {
        return;
      }
      _terminateAll(
        const PartnerLinkRefusal(PartnerLinkCode.invalidFrame, '会话编号无效。'),
      );
      return;
    }
    switch (frame.type) {
      case _PartnerPeerFrameType.open:
        if (_side != _PartnerPeerSide.desktop) {
          _terminateAll(
            const PartnerLinkRefusal(
              PartnerLinkCode.scopeNotGranted,
              '手机端不接受主动新流。',
            ),
          );
          return;
        }
        if (id != _highestReceived + 1) {
          _terminateAll(
            const PartnerLinkRefusal(PartnerLinkCode.unavailable, '连接流编号异常。'),
          );
          return;
        }
        _highestReceived = id;
        final stream = PartnerPeerStreamChannel._(this, id, frame.pairing);
        _streams[id] = stream;
        if (!_incoming.isClosed) {
          _incoming.add((pairing: frame.pairing, transport: stream));
        }
      case _PartnerPeerFrameType.data:
        _streams[id]!._deliver(frame.data!);
      case _PartnerPeerFrameType.close:
        _streams.remove(id)!._complete();
      case _PartnerPeerFrameType.failed:
        _terminateAll(
          const PartnerLinkRefusal(PartnerLinkCode.unavailable, '对端已终止复用连接。'),
        );
    }
  }

  Future<void> _send(Uint8List frame) => _channel.send(frame);

  Future<void> _sendData(PartnerPeerStreamChannel stream, Uint8List bytes) {
    if (_closed) {
      return Future<void>.error(
        const PartnerLinkRefusal(PartnerLinkCode.unavailable, '对端连接已关闭。'),
      );
    }
    return _send(
      _PartnerPeerFrame(
        _PartnerPeerFrameType.data,
        stream.id,
        pairing: false,
        data: bytes,
      ).encode(),
    ).catchError((Object error) {
      _terminateAll(error);
      throw error;
    });
  }

  Future<void> _closeStream(PartnerPeerStreamChannel stream) async {
    if (stream._closed) {
      return;
    }
    stream._complete();
    _streams.remove(stream.id);
    if (_closed) {
      return;
    }
    try {
      await _send(
        _PartnerPeerFrame(
          _PartnerPeerFrameType.close,
          stream.id,
          pairing: false,
        ).encode(),
      );
    } on Object catch (error) {
      _terminateAll(error);
    }
  }

  void _terminateAll(Object error) {
    if (_closed) {
      return;
    }
    _closed = true;
    final refusal = error is PartnerLinkRefusal
        ? error
        : const PartnerLinkRefusal(
            PartnerLinkCode.unavailable,
            '对端连接已失效，请重新发起。',
          );
    for (final stream in [..._streams.values]) {
      stream._fail(refusal);
    }
    _streams.clear();
    if (!_incoming.isClosed) {
      _incoming.addError(refusal);
      unawaited(_incoming.close());
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
    unawaited(
      _channel
          .send(
            _PartnerPeerFrame(
              _PartnerPeerFrameType.failed,
              1,
              pairing: false,
            ).encode(),
          )
          .catchError((Object _) {}),
    );
    unawaited(_channel.close());
  }
}
