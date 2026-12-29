/// `dsh_remote` 与 flutter_webrtc 之间的协议翻译层（契约 07 §7.1.3）。
///
/// 这里只把上游的 [RemoteIceServer] / [RemotePeerHandlers] /
/// [RemotePeerConnection] 翻译成 flutter_webrtc 的 peer connection、
/// DataChannel、ICE candidate 与 stats 对象。它**不选路、不改策略**：
/// 落到 `lan` / `p2p` / `turn` / `relay` 哪一路由上游协商决定，
/// 本层只如实提供 `stats()`，让上游的 `selectedPeerPath(stats)` 自行判定。
/// 之所以保留这一层，是因为 `dsh_remote` 是纯 Dart 包，不能依赖 Flutter 插件；
/// 真实设备的 WebRTC 栈只能由 App 侧注入。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart'
    show
        BufferedPeerConnection,
        RemoteIceServer,
        RemotePeerConnection,
        PartnerAnswerPeer,
        RemotePeerConnector,
        RemotePeerHandlers,
        remoteDataChannelLabel,
        secureBufferedAmountHighWaterBytes;
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// 生产默认连接器：接到 `RemoteAccount.peerConnector` 后，
/// 上游每次建连都会用它尝试直连；不放连接器时上游只会建 Relay。
///
/// 写成顶层函数值而不是匿名 lambda：构造点在 `RemoteSessionPort`，
/// 但真正决定「用哪套平台 WebRTC 实现」的是这个 App 层入口，
/// 测试可以直接替换整值，不需要触碰平台通道。
final RemotePeerConnector flutterPeerConnector = _openFlutterPeer;

/// 协议 v1 的固定 DataChannel 标签。
///
/// 上游 `WebRtcTransport.negotiate` 会把它传给
/// `RemotePeerConnection.createOffer(remoteDataChannelLabel)`；
/// 本文件不另造标签，只把常量放在 App 层显式导出，方便装配测试与
/// 平台实现对照。
const String dshDataChannelLabel = remoteDataChannelLabel;

Future<RemotePeerConnection> _openFlutterPeer(
  List<RemoteIceServer> iceServers,
  RemotePeerHandlers handlers,
) async {
  final RTCPeerConnection pc = await createPeerConnection(<String, dynamic>{
    'iceServers': <Object?>[
      for (final RemoteIceServer server in iceServers) server.toJson(),
    ],
    'sdpSemantics': 'unified-plan',
    // `all` / `relay` 是上游在重试 TURN 时给出的策略，本层照传，不自行裁剪。
    'iceTransportPolicy': handlers.iceTransportPolicy.name,
  });
  return _FlutterPeerConnection(pc, handlers);
}

class _FlutterPeerConnection
    implements BufferedPeerConnection, PartnerAnswerPeer {
  _FlutterPeerConnection(this._pc, this._handlers) {
    _pc
      ..onIceCandidate = (RTCIceCandidate candidate) {
        if (!_closed && candidate.candidate != null) {
          _handlers.onIceCandidate(
            (candidate.toMap() as Map<Object?, Object?>)
                .cast<String, Object?>(),
          );
        }
      }
      ..onConnectionState = (RTCPeerConnectionState state) {
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          _end('connection ${state.name}');
        }
      }
      ..onIceConnectionState = (RTCIceConnectionState state) {
        if (state == RTCIceConnectionState.RTCIceConnectionStateFailed ||
            state == RTCIceConnectionState.RTCIceConnectionStateClosed) {
          _end('ICE ${state.name}');
        }
      };
  }

  // flutter_webrtc defaults to offering both audio and video. Work links
  // negotiate a single data-only channel, including on the answer side.
  static const _dataOnly = <String, dynamic>{
    'mandatory': {'OfferToReceiveAudio': false, 'OfferToReceiveVideo': false},
    'optional': <dynamic>[],
  };

  final RTCPeerConnection _pc;
  final RemotePeerHandlers _handlers;
  RTCDataChannel? _channel;
  bool _closed = false;
  Future<void>? _releasing;
  int _reportedBufferedAmount = 0;
  int _pendingSendBytes = 0;
  Timer? _bufferPollTimer;
  final List<(int maxBytes, Completer<void> completer)> _drainWaiters =
      <(int, Completer<void>)>[];

  @override
  Future<String> createOffer(String channelLabel) async {
    _checkOpen();
    // 上游传入的就是协议 v1 的 `remoteDataChannelLabel`；这里不另造标签。
    // DataChannel 必须有序：远程协议把一条 Noise 消息拆成有序分片。
    final RTCDataChannel channel = await _pc.createDataChannel(
      channelLabel,
      RTCDataChannelInit()..ordered = true,
    );
    // 原生通道可能在 dispose 之后才建完；晚到的通道必须立刻关掉，
    // 否则它会绕过 `_closed` 继续投递消息。
    if (_closed) {
      try {
        await channel.close();
      } on Object {
        // 平台侧 peer 可能已经释放；继续走下面的状态检查即可。
      }
      _checkOpen();
    }
    _bind(channel);
    final RTCSessionDescription offer = await _pc.createOffer(_dataOnly);
    _checkOpen();
    await _pc.setLocalDescription(offer);
    _checkOpen();
    final sdp = offer.sdp;
    if (sdp == null || !PartnerAnswerPeer.isDataOnly(sdp)) {
      throw StateError('平台未返回纯数据连接邀请');
    }
    return sdp;
  }

  @override
  Future<String> answerOffer(String sdp) async {
    _checkOpen();
    _pc.onDataChannel = (channel) {
      if (_closed ||
          channel.label != remoteDataChannelLabel ||
          _channel != null) {
        unawaited(channel.close().catchError((Object _) {}));
        return;
      }
      _bind(channel);
      if (channel.state == RTCDataChannelState.RTCDataChannelOpen) {
        _opened();
      }
    };
    await _pc.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
    _checkOpen();
    final answer = await _pc.createAnswer(_dataOnly);
    _checkOpen();
    await _pc.setLocalDescription(answer);
    _checkOpen();
    final value = answer.sdp;
    if (value == null || value.isEmpty) throw StateError('平台没有返回连接应答。');
    return value;
  }

  bool _reportedOpen = false;
  void _opened() {
    if (_closed || _reportedOpen) return;
    _reportedOpen = true;
    _handlers.onOpen();
  }

  void _bind(RTCDataChannel channel) {
    _channel = channel;
    channel
      ..bufferedAmountLowThreshold = secureBufferedAmountHighWaterBytes + 1
      ..onBufferedAmountChange = (int currentAmount, int _) {
        _onBufferedAmountChanged(currentAmount);
      }
      ..onBufferedAmountLow = (int currentAmount) {
        _onBufferedAmountChanged(currentAmount);
      }
      ..onDataChannelState = (RTCDataChannelState state) {
        if (_closed) return;
        if (state == RTCDataChannelState.RTCDataChannelOpen) _opened();
        if (state == RTCDataChannelState.RTCDataChannelClosed) {
          _end('DataChannel closed');
        }
      }
      ..onMessage = (RTCDataChannelMessage message) {
        if (_closed) return;
        final Uint8List data = message.isBinary
            ? message.binary
            : Uint8List.fromList(utf8.encode(message.text));
        _handlers.onMessage(data);
      };
  }

  @override
  Future<void> setAnswer(String sdp) =>
      _pc.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));

  @override
  Future<void> addIceCandidate(Map<String, Object?> candidate) =>
      _pc.addCandidate(
        RTCIceCandidate(
          candidate['candidate'] as String?,
          candidate['sdpMid'] as String?,
          (candidate['sdpMLineIndex'] as num?)?.toInt(),
        ),
      );

  @override
  int get bufferedAmount {
    final RTCDataChannel? channel = _channel;
    if (_closed || channel == null) return 0;
    final int reported = channel.bufferedAmount ?? _reportedBufferedAmount;
    return math.max(reported, _pendingSendBytes);
  }

  @override
  Future<void> waitForBufferedAmountBelow(int maxBytes) {
    final RTCDataChannel? channel = _channel;
    if (_closed || channel == null || bufferedAmount <= maxBytes) {
      return Future<void>.value();
    }
    channel.bufferedAmountLowThreshold = maxBytes + 1;
    final Completer<void> completer = Completer<void>();
    _drainWaiters.add((maxBytes, completer));
    _ensureBufferPollTimer();
    return completer.future;
  }

  void _onBufferedAmountChanged(int currentAmount) {
    _reportedBufferedAmount = currentAmount < 0 ? 0 : currentAmount;
    _notifyDrainWaiters();
  }

  void _ensureBufferPollTimer() {
    if (_closed || _bufferPollTimer != null) return;
    _bufferPollTimer = Timer.periodic(
      const Duration(milliseconds: 25),
      (_) => unawaited(_pollBufferedAmount()),
    );
  }

  Future<void> _pollBufferedAmount() async {
    final RTCDataChannel? channel = _channel;
    if (_closed || channel == null) {
      _stopBufferPollTimer();
      return;
    }
    try {
      final int live = await channel.getBufferedAmount();
      _reportedBufferedAmount = live < 0 ? 0 : live;
    } on Object {
      final int? cached = channel.bufferedAmount;
      if (cached != null) _reportedBufferedAmount = cached < 0 ? 0 : cached;
    }
    _notifyDrainWaiters();
  }

  void _notifyDrainWaiters() {
    if (_drainWaiters.isEmpty) {
      _stopBufferPollTimer();
      return;
    }
    final int current = bufferedAmount;
    for (int i = _drainWaiters.length - 1; i >= 0; i--) {
      final (int maxBytes, Completer<void> completer) = _drainWaiters[i];
      if (_closed || current <= maxBytes) {
        _drainWaiters.removeAt(i);
        if (!completer.isCompleted) completer.complete();
      }
    }
    if (_drainWaiters.isEmpty) {
      _stopBufferPollTimer();
    }
  }

  void _stopBufferPollTimer() {
    _bufferPollTimer?.cancel();
    _bufferPollTimer = null;
  }

  void _completeAllDrainWaiters() {
    _stopBufferPollTimer();
    _reportedBufferedAmount = 0;
    _pendingSendBytes = 0;
    if (_drainWaiters.isEmpty) return;
    final List<(int, Completer<void>)> waiters =
        List<(int, Completer<void>)>.of(_drainWaiters);
    _drainWaiters.clear();
    for (final (_, Completer<void> completer) in waiters) {
      if (!completer.isCompleted) completer.complete();
    }
  }

  @override
  Future<void> send(Uint8List data) async {
    final RTCDataChannel? channel = _channel;
    if (channel == null) throw StateError('DataChannel 尚未创建');
    _pendingSendBytes += data.length;
    try {
      await channel.send(RTCDataChannelMessage.fromBinary(data));
    } finally {
      _pendingSendBytes = math.max(0, _pendingSendBytes - data.length);
      final int? live = channel.bufferedAmount;
      if (live != null) _reportedBufferedAmount = live < 0 ? 0 : live;
      _notifyDrainWaiters();
    }
  }

  @override
  Future<List<Map<String, Object?>>> stats() async => <Map<String, Object?>>[
    for (final StatsReport report in await _pc.getStats())
      <String, Object?>{
        ...report.values.cast<String, Object?>(),
        // 上游判 TURN/同网段 p2p 需要 candidate 的 id/type 与候选类型字段，
        // 这里原样带出，不过滤、不补造，避免把「未测量」写成某一条路径。
        'id': report.id,
        'type': report.type,
      },
  ];

  @override
  Future<void> close() {
    _closed = true;
    return _release();
  }

  void _checkOpen() {
    if (_closed) throw StateError('WebRTC peer 已关闭');
  }

  void _end(String reason) {
    if (_closed) return;
    _closed = true;
    unawaited(_release());
    // `onClosed` 是上游切回下一条候选路径的信号，不在这里做路径决策。
    _handlers.onClosed(reason);
  }

  Future<void> _release() => _releasing ??= _disposePeer();

  Future<void> _disposePeer() async {
    _completeAllDrainWaiters();
    _channel = null;
    try {
      await _pc.close();
    } on Object {
      // 关闭失败也要继续 dispose，否则原生事件订阅会留在平台上。
    }
    try {
      await _pc.dispose();
    } on Object {
      // 平台侧已经释放是正常终态。
    }
  }
}
