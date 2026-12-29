/// 配对通道：一段有界字节管道 + 仓内已有的 Noise IK 双向密钥持有证明。
///
/// 通道本身不提供身份。先在明文阶段交换公开身份（只含设备号与身份公钥），
/// 再用钉住的对端公钥做 Noise IK 握手。握手没有证明对端持有那把私钥、
/// 或者对端静态公钥与钉住的不一致，一律关闭通道，不重试、不降级。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart'
    show NoiseIkSession, NoiseRole, NoiseSessionError;

import 'partner_link_base.dart';

/// 配对用的有界双向字节管道。生产接受信传输，测试接内存回环。
abstract interface class PartnerLinkTransport {
  Future<void> send(Uint8List bytes);
  Stream<Uint8List> get incoming;
  Future<void> close();
}

/// 内存回环管道，只用于两端离线合成验证。
abstract final class MemoryPartnerLinkPipe {
  /// 单订阅控制器：对方订阅前发出的帧会缓存在管道里，不会丢。
  static (PartnerLinkTransport, PartnerLinkTransport) pair() {
    final StreamController<Uint8List> toServer = StreamController<Uint8List>();
    final StreamController<Uint8List> toClient = StreamController<Uint8List>();
    return (
      _LoopbackTransport(toServer, toClient.stream),
      _LoopbackTransport(toClient, toServer.stream),
    );
  }
}

class _LoopbackTransport implements PartnerLinkTransport {
  _LoopbackTransport(this._controller, this._incoming);

  final StreamController<Uint8List> _controller;
  final Stream<Uint8List> _incoming;
  bool _closed = false;

  @override
  Stream<Uint8List> get incoming => _incoming;

  @override
  Future<void> send(Uint8List bytes) async {
    if (_closed) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对通道已关闭。');
    }
    _controller.add(bytes);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    // 对方可能已经先拒绝而从未订阅这条回环，单订阅控制器此时不会完成关闭。
    // 关闭信号仍会送达未来订阅者，但不让拒绝路径等待无人读取的流。
    unawaited(_controller.close());
  }
}

/// 一条配对通道。握手前只能收发公开身份，握手后才能收发加密帧。
class PartnerLinkChannel {
  PartnerLinkChannel(this._transport) {
    _subscription = _transport.incoming.listen(
      _onRaw,
      // 对端可能先发完最后一帧再关闭连接，所以这里只记「对方已结束」，
      // 已经收到的帧仍要按顺序读完并逐帧校验，不能一关了之。
      onError: (Object _) => _onRemoteEnded(),
      onDone: _onRemoteEnded,
      cancelOnError: false,
    );
  }

  static const Duration handshakeTimeout = Duration(seconds: 10);
  static const int _maxPending = 8;

  final PartnerLinkTransport _transport;
  final List<Uint8List> _pending = <Uint8List>[];
  StreamSubscription<Uint8List>? _subscription;
  Completer<Uint8List>? _waiting;
  NoiseIkSession? _noise;
  bool _ready = false;
  bool _closed = false;
  bool _remoteEnded = false;

  bool get isClosed => _closed;

  bool get isReady => _ready;

  /// 对端已结束但本端尚未关闭。复用前据此丢弃半开通道，避免把请求写进
  /// 一条对方已不在的连接。
  bool get isRemoteEnded => _remoteEnded;

  final Completer<void> _remoteDone = Completer<void>();

  /// 对端结束的通知。复用的通道据此立即清理，不引入轮询或后台计时。
  Future<void> get remoteDone => _remoteDone.future;

  void _signalRemoteDone() {
    if (!_remoteDone.isCompleted) _remoteDone.complete();
  }

  /// 握手后的对端静态公钥，即钉住的那把。
  Uint8List? get peerStatic => _noise?.remoteStatic;

  void _onRaw(Uint8List bytes) {
    if (_closed) return;
    if (bytes.length > partnerLinkMaxFrameBytes + 64 ||
        _pending.length >= _maxPending) {
      _fail();
      return;
    }
    _pending.add(bytes);
    final Completer<Uint8List>? waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) {
      _waiting = null;
      waiting.complete(_pending.removeAt(0));
    }
  }

  Future<Uint8List> _nextRaw(Duration timeout) async {
    if (_pending.isNotEmpty) return _pending.removeAt(0);
    if (_closed || _remoteEnded) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对通道已关闭。');
    }
    final Completer<Uint8List> waiting = Completer<Uint8List>();
    _waiting = waiting;
    try {
      return await waiting.future.timeout(
        timeout,
        onTimeout: () => throw const PartnerLinkRefusal(
          PartnerLinkCode.expired,
          '对方没有在限定时间内回应。',
        ),
      );
    } finally {
      if (identical(_waiting, waiting)) _waiting = null;
    }
  }

  /// 对端结束或传输报错。已收到的帧照常可读，读完才拒绝。
  void _onRemoteEnded() {
    if (_closed || _remoteEnded) return;
    _remoteEnded = true;
    _signalRemoteDone();
    final Completer<Uint8List>? waiting = _waiting;
    _waiting = null;
    if (waiting != null && !waiting.isCompleted) {
      waiting.completeError(
        const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对通道已关闭。'),
      );
    }
  }

  /// 明文阶段：只用于交换公开身份，不带任何秘密。
  Future<void> sendPublic(String text) async {
    if (_closed) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对通道已关闭。');
    }
    final Uint8List bytes = Uint8List.fromList(utf8.encode(text));
    if (bytes.length > partnerLinkMaxFrameBytes) partnerLinkInvalid();
    await _transport.send(bytes);
  }

  Future<String> receivePublic(Duration timeout) async {
    final Uint8List raw = await _nextRaw(timeout);
    try {
      return utf8.decode(raw);
    } on FormatException {
      partnerLinkInvalid();
    }
  }

  /// Noise IK 握手。[expectedPeerKey] 是本次配对钉住的对端身份公钥。
  Future<void> handshake({
    required NoiseRole role,
    required String localPrivateKey,
    required String localPublicKey,
    required String expectedPeerKey,
    required List<int> prologue,
    Duration timeout = handshakeTimeout,
  }) async {
    if (_closed) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对通道已关闭。');
    }
    if (_noise != null) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '这条通道已经握过手。');
    }
    final NoiseIkSession session;
    try {
      session = NoiseIkSession(
        role: role,
        localPrivateKey: localPrivateKey,
        localPublicKey: localPublicKey,
        remotePublicKey: expectedPeerKey,
        prologue: prologue,
      );
    } on NoiseSessionError {
      await close();
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '本端身份密钥不可用，无法完成配对。',
      );
    }
    _noise = session;
    try {
      if (role == NoiseRole.initiator) {
        await _transport.send(session.writeHandshake());
        session.readHandshake(await _nextRaw(timeout));
      } else {
        session.readHandshake(await _nextRaw(timeout));
        await _transport.send(session.writeHandshake());
      }
    } on Object {
      // 没走完握手就是没证明身份：超时、断线、解密失败都按身份未验证拒绝，
      // 不给调用方一个「只是网络问题」的错觉去重试。
      await close();
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '对方没有通过身份校验。',
      );
    }
    if (!session.complete) {
      await close();
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '配对握手没有完成。',
      );
    }
    _ready = true;
  }

  /// 发送一帧加密文本。
  Future<void> send(String text) async {
    final NoiseIkSession? session = _noise;
    if (_closed) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对通道已关闭。');
    }
    if (!_ready || session == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '配对握手尚未完成。',
      );
    }
    final Uint8List bytes = Uint8List.fromList(utf8.encode(text));
    if (bytes.length > partnerLinkMaxFrameBytes) partnerLinkInvalid();
    await _transport.send(session.encrypt(bytes));
  }

  /// 接收下一帧加密文本。解密失败即关闭通道，不重试。
  Future<String> receive(Duration timeout) async {
    final NoiseIkSession? session = _noise;
    if (_closed) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对通道已关闭。');
    }
    if (!_ready || session == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '配对握手尚未完成。',
      );
    }
    final Uint8List raw = await _nextRaw(timeout);
    final Uint8List plain;
    try {
      plain = session.decrypt(raw);
    } on Object {
      await close();
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '配对通道内容无法验证。',
      );
    }
    try {
      return utf8.decode(plain);
    } on FormatException {
      partnerLinkInvalid();
    }
  }

  void _fail() {
    if (_closed) return;
    _closed = true;
    _ready = false;
    _remoteEnded = true;
    _signalRemoteDone();
    _pending.clear();
    _noise?.destroy();
    _noise = null;
    final Completer<Uint8List>? waiting = _waiting;
    _waiting = null;
    if (waiting != null && !waiting.isCompleted) {
      waiting.completeError(
        const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对通道已失效，请重新发起。'),
      );
    }
    unawaited(_subscription?.cancel());
    unawaited(_transport.close());
  }

  Future<void> close() async {
    if (_closed) {
      await _subscription?.cancel();
      return;
    }
    _closed = true;
    _ready = false;
    _remoteEnded = true;
    _signalRemoteDone();
    _pending.clear();
    _noise?.destroy();
    _noise = null;
    final Completer<Uint8List>? waiting = _waiting;
    _waiting = null;
    if (waiting != null && !waiting.isCompleted) {
      waiting.completeError(
        const PartnerLinkRefusal(PartnerLinkCode.cancelled, '配对已取消。'),
      );
    }
    await _subscription?.cancel();
    await _transport.close();
  }
}
