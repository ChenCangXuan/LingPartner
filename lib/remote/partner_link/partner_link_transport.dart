/// 配对用的真实字节管道：一条 TCP 连接。
///
/// 管道只负责按帧边界传字节，不提供任何身份与保密。身份由 Noise IK 握手确认，
/// 保密由握手后的加密帧保证，所以这里不需要、也不允许再叠一层自制加密。
/// 只接受本机回环与私有网段地址；公网地址一律拒绝。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'partner_link_base.dart';
import 'partner_link_channel.dart';

/// 单帧长度前缀占 4 字节。
const int _headerBytes = 4;

/// 配对通道的正式拨号契约。
///
/// 上层只依赖这个接口取得 [PartnerLinkTransport]。地址范围校验、连接超时、
/// 可取消拨号与 socket 生命周期都留在生产实现里，调用方不得自己打开 Socket。
abstract interface class PartnerLinkTransportConnector {
  Future<PartnerLinkTransport> connect(
    PartnerLinkEndpoint endpoint, {
    Duration timeout,
  });
}

class _SocketTransport implements PartnerLinkTransport {
  _SocketTransport(this._socket) {
    _subscription = _socket.listen(
      _onData,
      // 对端可能先发完最后一帧再关闭连接。这里只结束流，
      // 已收到的帧照常可读；超长帧与刷帧才直接断开。
      onError: (Object _) => _remoteEnded(),
      onDone: _remoteEnded,
      cancelOnError: false,
    );
  }

  final Socket _socket;
  final StreamController<Uint8List> _controller = StreamController<Uint8List>();
  final List<int> _buffer = <int>[];
  StreamSubscription<Uint8List>? _subscription;
  bool _closed = false;
  bool _ended = false;

  @override
  Stream<Uint8List> get incoming => _controller.stream;

  void _onData(Uint8List chunk) {
    if (_closed) return;
    _buffer.addAll(chunk);
    while (_buffer.length >= _headerBytes) {
      final int size =
          (_buffer[0] << 24) |
          (_buffer[1] << 16) |
          (_buffer[2] << 8) |
          _buffer[3];
      if (size < 1 || size > partnerLinkMaxFrameBytes + 64) {
        _fail();
        return;
      }
      if (_buffer.length < _headerBytes + size) return;
      final Uint8List frame = Uint8List.fromList(
        _buffer.sublist(_headerBytes, _headerBytes + size),
      );
      _buffer.removeRange(0, _headerBytes + size);
      // 单订阅控制器自己缓存订阅前的帧，通道层再按上限拒收多余帧。
      _controller.add(frame);
    }
  }

  /// 对端结束或传输报错：已发出的帧仍可读，读完自然收尾。
  void _remoteEnded() {
    if (_closed || _ended) return;
    _ended = true;
    if (!_controller.isClosed) unawaited(_controller.close());
  }

  void _fail() {
    if (_closed) return;
    _closed = true;
    if (!_controller.isClosed) {
      _controller.addError(
        const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对连接已断开。'),
      );
      unawaited(_controller.close());
    }
    unawaited(_subscription?.cancel());
    _socket.destroy();
  }

  @override
  Future<void> send(Uint8List bytes) async {
    if (_closed || _ended) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '配对连接已断开。');
    }
    final Uint8List framed = Uint8List(bytes.length + _headerBytes);
    framed[0] = (bytes.length >> 24) & 0xff;
    framed[1] = (bytes.length >> 16) & 0xff;
    framed[2] = (bytes.length >> 8) & 0xff;
    framed[3] = bytes.length & 0xff;
    framed.setAll(_headerBytes, bytes);
    _socket.add(framed);
    await _socket.flush();
  }

  @override
  Future<void> close() async {
    if (_closed) {
      await _subscription?.cancel();
      return;
    }
    _closed = true;
    await _subscription?.cancel();
    // 刚接入就被取消时还没有订阅者，单订阅流不能阻塞 socket 回收。
    if (!_controller.isClosed) unawaited(_controller.close());
    _socket.destroy();
  }
}

/// 生产配对通道：只拨邀请给出的本机回环或私有网段地址。
class PartnerLinkTcpTransportConnector
    implements PartnerLinkTransportConnector {
  const PartnerLinkTcpTransportConnector();

  @override
  Future<PartnerLinkTransport> connect(
    PartnerLinkEndpoint endpoint, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final PartnerLinkEndpoint? checked = PartnerLinkEndpoint.tryParse(
      endpoint.toJson(),
    );
    if (checked == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '这个地址不在本机或私有网段内，无法直接配对。',
      );
    }
    try {
      final ConnectionTask<Socket> task = await Socket.startConnect(
        checked.host,
        checked.port,
      );
      final Socket socket;
      try {
        socket = await task.socket.timeout(timeout);
      } on Object {
        task.cancel();
        rethrow;
      }
      return _SocketTransport(socket);
    } on Object {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '连不上电脑，请确认电脑上的配对窗口还开着。',
      );
    }
  }
}

/// 兼容包装。新调用方应注入 [PartnerLinkTransportConnector]，不要直接拨号。
Future<PartnerLinkTransport> connectPartnerLink(
  PartnerLinkEndpoint endpoint, {
  Duration timeout = const Duration(seconds: 8),
}) => const PartnerLinkTcpTransportConnector().connect(
  endpoint,
  timeout: timeout,
);

/// 发起方：只接受一次接入，接入后立即停止监听。
class PartnerLinkListener {
  PartnerLinkListener._(this._server, this.endpoint);

  final ServerSocket _server;

  /// 手机按这个地址连进来。它只是拨号提示，不承载身份。
  final PartnerLinkEndpoint endpoint;
  bool _spent = false;

  /// 在本机一个私有网段地址上开一次性监听。
  static Future<PartnerLinkListener> bind({
    String? address,
    Duration ttl = const Duration(minutes: 3),
  }) async {
    final InternetAddress? lan = address == null
        ? await _lanAddress()
        : InternetAddress.tryParse(address);
    if (lan == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '这台电脑没有可用的私有网段地址，无法发起配对。',
      );
    }
    final ServerSocket server = await ServerSocket.bind(lan, 0, shared: false);
    final PartnerLinkEndpoint? checked = PartnerLinkEndpoint.tryParse(
      <String, Object?>{'host': server.address.address, 'port': server.port},
    );
    if (checked == null) {
      await server.close();
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '这台电脑没有可用的私有网段地址，无法发起配对。',
      );
    }
    final PartnerLinkListener listener = PartnerLinkListener._(server, checked);
    unawaited(Future<void>.delayed(ttl, listener.close));
    return listener;
  }

  /// 等一次接入。第二次接入一律拒绝。
  Future<PartnerLinkTransport> accept({
    Duration timeout = const Duration(minutes: 3),
  }) async {
    if (_spent) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.replay,
        '这次配对邀请已经被用过了，请重新发起。',
      );
    }
    _spent = true;
    try {
      final Socket socket = await _server.first.timeout(timeout);
      return _SocketTransport(socket);
    } on Object {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.expired,
        '没有设备在限定时间内接入，请重新发起。',
      );
    } finally {
      await close();
    }
  }

  Future<void> close() async {
    try {
      await _server.close();
    } on Object {
      // 监听已关闭时不重复处理。
    }
  }

  static Future<InternetAddress?> _lanAddress() async =>
      (await networks()).firstOrNull?.address;

  /// Prefer physical adapters. Keep other private networks selectable for
  /// machines whose Wi-Fi adapter has a custom name or a different route.
  static Future<List<({String name, InternetAddress address})>>
  networks() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final result = [
        for (final interface in interfaces)
          for (final address in interface.addresses)
            if (PartnerLinkEndpoint.tryParse({
                  'host': address.address,
                  'port': 1,
                }) !=
                null)
              (name: interface.name, address: address),
      ];
      int priority(String name) {
        if (RegExp(
          'virtual|vEthernet|VPN|VMware|WSL|Docker|TAP-|TUN|Hyper-V|虚拟',
          caseSensitive: false,
        ).hasMatch(name)) {
          return 2;
        }
        return RegExp(
              'wi-?fi|wlan|以太网|无线|Ethernet',
              caseSensitive: false,
            ).hasMatch(name)
            ? 0
            : 1;
      }

      result.sort((a, b) => priority(a.name).compareTo(priority(b.name)));
      return result.take(32).toList();
    } on Object {
      return [];
    }
  }
}

/// Reuse the private address approved during pairing. Never listen on all
/// interfaces or substitute another address when the old one is unavailable.
final class PartnerWorkListener {
  PartnerWorkListener._(this._server);

  final ServerSocket _server;

  static Future<PartnerWorkListener> bind(PartnerLinkEndpoint endpoint) async {
    final checked = PartnerLinkEndpoint.tryParse(endpoint.toJson());
    if (checked == null || checked.port < 1024) partnerLinkInvalid();
    final server = await ServerSocket.bind(
      InternetAddress(checked.host),
      checked.port,
      shared: false,
    );
    return PartnerWorkListener._(server);
  }

  Stream<PartnerLinkTransport> get connections =>
      _server.map<PartnerLinkTransport>(_SocketTransport.new);

  Future<void> close() async {
    await _server.close();
  }
}
