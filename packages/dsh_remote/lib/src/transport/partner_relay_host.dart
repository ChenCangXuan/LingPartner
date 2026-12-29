// Desktop endpoint for authorized partner clients over the account control socket.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../protocol/control.dart';
import '../util/bytes.dart';
import 'relay_transport.dart' show ControlSocketConnector, ControlTracer;
import 'transport.dart';
import 'peer_connection.dart';
import 'rtc_chunking.dart';

part 'partner_rtc_answer.dart';

/// Authorization callback invoked before any `connect.accepted` is sent.
/// The caller verifies that [clientDeviceId] and [clientIdentityKey] belong to
/// the same account as this host. A thrown error or `false` rejects the link.
typedef PartnerRelayAuthorizer = Future<bool> Function(String clientDeviceId, String clientIdentityKey);

/// A WSS relay host that announces `role: "host"`, accepts authorized phone
/// connections and exposes each one as a [SecureHandshakeTransport]. Encryption
/// and RPC live above this transport; this class never generates keys or runs
/// DSH RPC.
class PartnerRelayHost {
  PartnerRelayHost._(this._socket, this._deviceId, this._authorize, this._tracer, this._answerer, this._iceServers);

  final RemotePeerConnector? _answerer;
  final Future<List<RemoteIceServer>> Function(String)? _iceServers;
  Set<String> _rtcModes = const {};
  List<String> get _offeredCapabilities => [
    if (_answerer != null) ...['transport.lan', 'transport.p2p', 'transport.turn'],
    'transport.relay',
    'transport.relay.attach',
  ];

  final WebSocket _socket;
  final String _deviceId;
  final PartnerRelayAuthorizer _authorize;
  final ControlTracer? _tracer;
  final StreamController<SecureHandshakeTransport> _incoming = StreamController<SecureHandshakeTransport>();
  final Map<String, _PartnerRelayTunnel> _tunnels = <String, _PartnerRelayTunnel>{};
  final Completer<void> _done = Completer<void>();

  ControlFrameLimits _limits = const ControlFrameLimits();
  int _heartbeatMs = 25000;
  DateTime _lastReceived = DateTime.now();
  Timer? _watchdog;
  int _socketGeneration = 0;
  bool _acknowledged = false;
  bool _closed = false;

  /// Authorized phone connections, each already bound to one
  /// `connect.incoming` and one `connectionId`.
  Stream<SecureHandshakeTransport> get incoming => _incoming.stream;

  /// Completes when the control socket closes or [close] is called.
  Future<void> get done => _done.future;

  bool get isClosed => _closed;

  /// Opens the Control WebSocket and waits for `hello.ack` negotiating
  /// relay and, when the platform supplies an answerer, WebRTC.
  static Future<PartnerRelayHost> connect({
    required Uri url,
    required String deviceId,
    required String accessToken,
    required PartnerRelayAuthorizer authorize,
    Duration timeout = const Duration(seconds: 10),
    ControlSocketConnector? connector,
    ControlTracer? tracer,
    RemotePeerConnector? answerer,
    Future<List<RemoteIceServer>> Function(String)? iceServers,
  }) async {
    final open = connector ?? _defaultConnector;
    final WebSocket socket;
    try {
      socket = await open(url, timeout);
    } on WebSocketException catch (error) {
      final status = error.httpStatusCode;
      throw RemoteTransportException(
        status == 401 || status == 403 ? 'AUTH_INVALID' : 'CONNECTION_FAILED',
        'Control WebSocket failed${status == null ? '' : ' (HTTP $status)'}.',
        retryable: status != 401 && status != 403,
      );
    } on TimeoutException {
      throw const RemoteTransportException('CONNECTION_FAILED', 'Control WebSocket connect timed out.');
    } on SocketException catch (error) {
      throw RemoteTransportException('CONNECTION_FAILED', 'Control WebSocket connect failed: ${error.message}');
    } on HttpException catch (error) {
      throw RemoteTransportException('CONNECTION_FAILED', 'Control WebSocket connect failed: ${error.message}');
    } on HandshakeException catch (error) {
      throw RemoteTransportException('CONNECTION_FAILED', 'TLS handshake failed: ${error.message}');
    }
    final host = PartnerRelayHost._(socket, deviceId, authorize, tracer, answerer, iceServers);
    try {
      await host._open(accessToken).timeout(timeout);
      return host;
    } on TimeoutException {
      await host.close();
      throw const RemoteTransportException('CONNECTION_FAILED', 'Relay control handshake timed out.');
    } on Object {
      await host.close();
      rethrow;
    }
  }

  static Future<WebSocket> _defaultConnector(Uri url, Duration timeout) {
    var expired = false;
    final opening = WebSocket.connect(url.toString()).then((socket) {
      if (expired) unawaited(socket.close(WebSocketStatus.normalClosure).catchError((Object _) {}));
      return socket;
    });
    return opening.timeout(
      timeout,
      onTimeout: () {
        expired = true;
        throw TimeoutException('Future not completed', timeout);
      },
    );
  }

  Future<void> _open(String accessToken) {
    final ready = Completer<void>();
    _ready = ready;
    _listen(_socket, _socketGeneration);
    _sendControl('hello', {
      'role': 'host',
      'deviceId': _deviceId,
      'accessToken': accessToken,
      'protocols': [protocolVersion],
      'capabilities': _offeredCapabilities,
    });
    return ready.future;
  }

  Completer<void>? _ready;

  void _listen(WebSocket socket, int generation) {
    socket.listen(
      (raw) {
        if (identical(_socket, socket) && generation == _socketGeneration) _onMessage(raw);
      },
      onError: (Object _) {
        if (identical(_socket, socket) && generation == _socketGeneration) {
          _fail(const RemoteTransportClosed('CONNECTION_FAILED', 'Control socket failed.'));
        }
      },
      onDone: () {
        if (identical(_socket, socket) && generation == _socketGeneration) {
          _fail(const RemoteTransportClosed('CONNECTION_FAILED', 'Control socket closed.'));
        }
      },
      cancelOnError: true,
    );
  }

  void _onMessage(Object? raw) {
    final ControlFrame frame;
    try {
      if (raw is! String) throw const ProtocolError('Relay control frames must be text JSON.');
      frame = decodeControlFrame(raw, _limits);
    } on ProtocolError catch (error) {
      _fail(RemoteTransportClosed(error.code, error.message, retryable: false));
      return;
    }
    _lastReceived = DateTime.now();
    _trace('in', frame.toJson());
    if (!_acknowledged) {
      if (frame.type == 'error') {
        final code = asString(asMap(frame.payload)?['code']);
        _fail(RemoteTransportClosed(code ?? 'CONNECTION_FAILED', 'Server rejected hello.', retryable: false));
        return;
      }
      if (frame.type != 'hello.ack') {
        _fail(
          const RemoteTransportClosed('INVALID_MESSAGE', 'Server sent a frame before hello.ack.', retryable: false),
        );
        return;
      }
      final p = frame.payload;
      final negotiated = acceptNegotiatedCapabilities(
        _offeredCapabilities,
        (p['capabilities'] as List<Object?>?)?.cast<String>(),
      );
      if (!negotiated.contains('transport.relay')) {
        _fail(
          const RemoteTransportClosed('CAPABILITY_NOT_SUPPORTED', 'Server did not negotiate Relay.', retryable: false),
        );
        return;
      }
      if (_answerer != null && p['webrtcEnabled'] != false) {
        _rtcModes = {
          for (final mode in const ['lan', 'p2p', 'turn'])
            if (negotiated.contains('transport.$mode')) mode,
        };
      }
      _limits = ControlFrameLimits(
        maxControlFrameBytes: p['maxControlFrameBytes']! as int,
        maxRelayFrameBytes: p['maxRelayFrameBytes']! as int,
      );
      _heartbeatMs = p['heartbeatIntervalMs']! as int;
      _acknowledged = true;
      _watchdog = Timer.periodic(Duration(milliseconds: _heartbeatMs), (_) => _checkHeartbeat());
      final ready = _ready;
      _ready = null;
      if (ready != null && !ready.isCompleted) ready.complete();
      return;
    }
    switch (frame.type) {
      case 'ping':
        _sendControl('pong', {'nonce': frame.payload['nonce']!});
      case 'pong':
      case 'connect.accepted':
      case 'connection.lease.ack':
        break;
      case 'connect.incoming':
        unawaited(_handleConnectIncoming(frame.payload));
      case 'error':
        _handleError(frame.payload);
      case 'signal.offer':
      case 'signal.ice':
      case 'transport.selected':
        final p = frame.payload;
        final link = _tunnels[p['connectionId']];
        if (p['targetDeviceId'] == _deviceId && link != null) {
          link._signal(frame.type, p);
        } else if (frame.type == 'signal.offer') {
          _trace('local', {'type': 'rtcStateUnbound'});
        }
      case 'secure.handshake':
        _handleHandshake(frame.payload);
      case 'relay':
        _handleRelay(frame.payload);
      default:
        _fail(const RemoteTransportClosed('PROTOCOL_MISMATCH', 'Unexpected Server control frame.', retryable: false));
    }
  }

  Future<void> _handleConnectIncoming(JsonMap p) async {
    final generation = _socketGeneration;
    final connectionId = p['connectionId']! as String;
    final clientDeviceId = p['clientDeviceId']! as String;
    final clientIdentityKey = p['clientIdentityKey']! as String;
    final preferredTransports = (p['preferredTransports']! as List<Object?>).cast<String>();
    final relayAssignment = p.containsKey('relayEndpoint') && p.containsKey('relayTicket') ? p : null;
    final relayEpoch = asInt(p['relayEpoch']);

    // Never accept a connection after the socket or this host was replaced.
    if (_closed || generation != _socketGeneration || !_acknowledged) return;

    var authorized = false;
    try {
      authorized = await _authorize(clientDeviceId, clientIdentityKey);
    } on Object {
      authorized = false;
    }
    if (_closed || generation != _socketGeneration || !_acknowledged) return;
    if (!authorized) {
      _sendControl('connect.rejected', {
        'connectionId': connectionId,
        'code': 'PEER_IDENTITY_MISMATCH',
        'message': 'Client identity was not authorized for this account.',
      });
      return;
    }

    final previous = _tunnels.remove(connectionId);
    previous?._closeLocally(const RemoteTransportClosed('CONNECTION_REPLACED', 'Connection replaced.'));
    final tunnel = _PartnerRelayTunnel(
      preferred: preferredTransports.toSet(),
      host: this,
      socketGeneration: generation,
      relayEpoch: relayEpoch,
      connectionId: connectionId,
      localDeviceId: _deviceId,
      remoteDeviceId: clientDeviceId,
    );
    _tunnels[connectionId] = tunnel;
    _sendControl('connect.accepted', {'connectionId': connectionId});
    if (tunnel._canNegotiate) {
      tunnel._negotiationTimer = Timer(
        const Duration(seconds: 45),
        () => tunnel._closeLocally(const RemoteTransportClosed('CONNECTION_FAILED', 'The transport choice timed out.')),
      );
    } else {
      tunnel._activate(RemoteTransportMode.relay);
    }

    if (relayAssignment != null &&
        preferredTransports.contains('relay') &&
        relayAssignment['relayEndpoint'] is String &&
        relayAssignment['relayTicket'] is String) {
      unawaited(
        tunnel._attach(
          Uri.parse(relayAssignment['relayEndpoint']! as String),
          relayAssignment['relayTicket']! as String,
        ),
      );
    }
  }

  void _handleError(JsonMap p) {
    final connectionId = p['connectionId'];
    if (connectionId is String) {
      _tunnels
          .remove(connectionId)
          ?._closeLocally(
            RemoteTransportClosed(p['code']! as String, p['message']! as String, retryable: p['retryable'] == true),
          );
    }
  }

  void _handleHandshake(JsonMap p) {
    final tunnel = _tunnels[p['connectionId']! as String];
    if (tunnel == null || p['targetDeviceId'] != _deviceId) return;
    tunnel._receiveHandshake(p['step']! as int, fromBase64Url(p['data']! as String));
  }

  void _handleRelay(JsonMap p) {
    final tunnel = _tunnels[p['connectionId']! as String];
    if (tunnel == null || p['targetDeviceId'] != _deviceId) return;
    tunnel._receiveRelay(fromBase64Url(p['ciphertext']! as String), p['counter']! as int);
  }

  void _checkHeartbeat() {
    final silentMs = DateTime.now().difference(_lastReceived).inMilliseconds;
    if (silentMs >= _heartbeatMs * 3) {
      _fail(const RemoteTransportClosed('HEARTBEAT_TIMEOUT', 'Control heartbeat timed out.'));
    }
  }

  void _sendControl(String type, JsonMap payload) {
    final socket = _socket;
    if (_closed || socket.readyState != WebSocket.open) {
      throw const RemoteTransportException('CONNECTION_FAILED', 'The relay control socket is closed.');
    }
    final frame = ControlFrame(type, payload);
    final encoded = encodeControlFrame(frame, _limits);
    _trace('out', frame.toJson());
    socket.add(encoded);
  }

  void _sendData(WebSocket socket, String type, JsonMap payload) {
    final frame = ControlFrame(type, payload);
    final encoded = encodeRelayDataFrame(frame, _limits);
    _trace('data-out', frame.toJson());
    socket.add(encoded);
  }

  void _trace(String direction, JsonMap frame) {
    final tracer = _tracer;
    if (tracer == null) return;
    final payload = asMapOrEmpty(frame['payload']);
    tracer(direction, {
      ...frame,
      'payload': {
        ...payload,
        if (payload.containsKey('accessToken')) 'accessToken': '<redacted>',
        if (payload.containsKey('relayEndpoint')) 'relayEndpoint': '<redacted>',
        if (payload.containsKey('relayTicket')) 'relayTicket': '<redacted>',
        if (payload.containsKey('sdp')) 'sdp': '<redacted>',
        if (payload.containsKey('candidate')) 'candidate': '<redacted>',
        if (payload.containsKey('data')) 'data': '<redacted>',
        if (payload.containsKey('ciphertext')) 'ciphertext': '<redacted>',
      },
    });
  }

  void _removeTunnel(_PartnerRelayTunnel tunnel) {
    if (_tunnels[tunnel.connectionId] == tunnel) _tunnels.remove(tunnel.connectionId);
  }

  Future<void> close() async {
    if (_closed) return;
    _fail(const RemoteTransportClosed('CLIENT_CLOSED', 'The host closed the connection.', retryable: false));
  }

  void _fail(RemoteTransportClosed reason) {
    if (_closed) return;
    _closed = true;
    _socketGeneration++;
    _acknowledged = false;
    _watchdog?.cancel();
    _watchdog = null;
    final tunnels = [..._tunnels.values];
    _tunnels.clear();
    for (final tunnel in tunnels) {
      tunnel._closeLocally(reason);
    }
    if (!_incoming.isClosed) unawaited(_incoming.close());
    unawaited(_socket.close(WebSocketStatus.normalClosure).catchError((Object _) {}));
    final ready = _ready;
    _ready = null;
    if (ready != null && !ready.isCompleted) ready.completeError(reason);
    if (!_done.isCompleted) _done.complete();
  }
}

class _PartnerRelayTunnel implements SecureHandshakeTransport {
  _PartnerRelayTunnel({
    required PartnerRelayHost host,
    required this.preferred,
    required int socketGeneration,
    required int? relayEpoch,
    required String connectionId,
    required String localDeviceId,
    required String remoteDeviceId,
  }) : _host = host,
       _socketGeneration = socketGeneration,
       _relayEpoch = relayEpoch,
       _info = RemoteConnectionInfo(
         connectionId: connectionId,
         localDeviceId: localDeviceId,
         remoteDeviceId: remoteDeviceId,
       );

  final PartnerRelayHost _host;
  final Set<String> preferred;
  bool get _canNegotiate => preferred.any(_host._rtcModes.contains);
  Timer? _negotiationTimer;
  _PartnerRtcAnswer? _rtc;
  RemoteTransportMode? _selected;
  final int _socketGeneration;
  final int? _relayEpoch;
  final RemoteConnectionInfo _info;

  String get connectionId => _info.connectionId;

  String get localDeviceId => _info.localDeviceId;

  String get remoteDeviceId => _info.remoteDeviceId;

  WebSocket? _data;
  bool _dataReady = false;
  bool _closed = false;
  RemoteTransportClosed? _pendingClose;
  TransportDataHandler? _onData;
  TransportHandshakeHandler? _onHandshake;
  TransportClosedHandler? _onClosed;
  final List<void Function()> _backlog = [];

  @override
  RemoteTransportMode get mode => _selected ?? (throw StateError('Transport not selected'));

  @override
  RemoteConnectionInfo get info => _info;

  Future<void> _attach(Uri endpoint, String ticket) async {
    final WebSocket socket;
    try {
      socket = await WebSocket.connect(endpoint.toString()).timeout(const Duration(seconds: 15));
    } on Object {
      _closeLocally(const RemoteTransportClosed('CONNECTION_FAILED', 'Relay data socket failed.'));
      return;
    }
    if (_closed || _host.isClosed || _socketGeneration != _host._socketGeneration) {
      unawaited(socket.close(WebSocketStatus.normalClosure).catchError((Object _) {}));
      return;
    }
    _data = socket;
    socket.listen(
      (raw) {
        if (identical(_data, socket)) _onDataMessage(socket, raw);
      },
      onError: (Object _) {
        if (identical(_data, socket)) {
          _closeLocally(const RemoteTransportClosed('CONNECTION_FAILED', 'Relay data socket failed.'));
        }
      },
      onDone: () {
        if (identical(_data, socket)) {
          _closeLocally(const RemoteTransportClosed('CONNECTION_FAILED', 'Relay data socket closed.'));
        }
      },
      cancelOnError: true,
    );
    try {
      _host._sendData(socket, 'relay.attach', {
        'connectionId': connectionId,
        'deviceId': localDeviceId,
        'peerDeviceId': remoteDeviceId,
        'ticket': ticket,
      });
    } on Object {
      _closeLocally(const RemoteTransportClosed('CONNECTION_FAILED', 'Relay data attach failed.'));
    }
  }

  void _onDataMessage(WebSocket socket, Object? raw) {
    if (_closed) return;
    final ControlFrame frame;
    try {
      if (raw is! String) throw const ProtocolError('Relay data frames must be text JSON.');
      frame = decodeRelayDataFrame(raw, _host._limits);
    } on ProtocolError catch (error) {
      _closeLocally(RemoteTransportClosed(error.code, error.message, retryable: false));
      return;
    }
    _host._trace('data-in', frame.toJson());
    final p = frame.payload;
    switch (frame.type) {
      case 'relay.ready':
        if (p['connectionId'] != connectionId ||
            (_relayEpoch != null && p['epoch'] != _relayEpoch) ||
            (p.containsKey('deviceId') && p['deviceId'] != localDeviceId) ||
            (p.containsKey('peerDeviceId') && p['peerDeviceId'] != remoteDeviceId)) {
          _closeLocally(
            const RemoteTransportClosed('INVALID_MESSAGE', 'Relay data attach does not match the connection.'),
          );
          return;
        }
        _dataReady = true;
        if (_canNegotiate) return;
        final selection = ControlFrame('transport.selected', {
          'connectionId': connectionId,
          'targetDeviceId': remoteDeviceId,
          'transport': 'relay',
        });
        _host._trace('out', selection.toJson());
        _host._socket.add(encodeControlFrame(selection, _host._limits));
      case 'ping':
        _host._sendData(socket, 'pong', p);
      case 'relay.detach':
        _closeLocally(const RemoteTransportClosed('CONNECTION_FAILED', 'The relay node detached the connection.'));
      case 'relay':
        if (!_dataReady) {
          _closeLocally(const RemoteTransportClosed('INVALID_MESSAGE', 'Relay data arrived before relay.ready.'));
          return;
        }
        if (p['connectionId'] != connectionId || p['targetDeviceId'] != localDeviceId) return;
        _receiveRelay(fromBase64Url(p['ciphertext']! as String), p['counter']! as int);
      default:
        break;
    }
  }

  void _receiveHandshake(int step, Uint8List data) {
    // Older servers do not forward a relay selection to the host.
    if (_selected == null && _rtc?.selected == null && preferred.contains('relay')) {
      _activate(RemoteTransportMode.relay);
    }
    _deliver(() => _onHandshake!(step, data));
  }

  void _receiveRelay(Uint8List ciphertext, int counter) {
    if (_selected != RemoteTransportMode.relay) return;
    _deliver(() => _onData!(ciphertext, counter));
  }

  void _deliver(void Function() action) {
    if (_closed) return;
    if (_onData == null) {
      _backlog.add(action);
    } else {
      action();
    }
  }

  @override
  void listen({
    required TransportDataHandler onData,
    required TransportHandshakeHandler onHandshake,
    required TransportClosedHandler onClosed,
  }) {
    _onData = onData;
    _onHandshake = onHandshake;
    _onClosed = onClosed;
    final backlog = [..._backlog];
    _backlog.clear();
    for (final action in backlog) {
      action();
    }
    final pending = _pendingClose;
    if (pending != null) {
      _pendingClose = null;
      onClosed(pending);
    }
  }

  @override
  Future<void> sendHandshake(int step, Uint8List data) async {
    _requireOpen();
    _host._sendControl('secure.handshake', {
      'connectionId': connectionId,
      'targetDeviceId': remoteDeviceId,
      'step': step,
      'data': toBase64Url(data),
    });
  }

  @override
  Future<void> send(Uint8List ciphertext, {required int counter}) async {
    _requireOpen();
    if (_selected != RemoteTransportMode.relay) {
      final rtc = _rtc;
      if (rtc == null) throw const RemoteTransportException('CONNECTION_FAILED', 'Data channel unavailable.');
      return rtc.send(ciphertext);
    }
    final payload = {
      'connectionId': connectionId,
      'targetDeviceId': remoteDeviceId,
      'counter': counter,
      'ciphertext': toBase64Url(ciphertext),
    };
    final socket = _data;
    if (socket != null) {
      if (!_dataReady) throw const RemoteTransportException('CONNECTION_FAILED', 'Relay data socket is not ready.');
      _host._sendData(socket, 'relay', payload);
    } else {
      _host._sendControl('relay', payload);
    }
  }

  void _requireOpen() {
    if (_closed || _host.isClosed || _socketGeneration != _host._socketGeneration) {
      throw const RemoteTransportException('CONNECTION_FAILED', 'The relay host connection is closed.');
    }
  }

  void _closeLocally(RemoteTransportClosed reason) {
    if (_closed) return;
    _closed = true;
    _dataReady = false;
    _negotiationTimer?.cancel();
    _rtc?.dispose();
    _host._removeTunnel(this);
    _backlog.clear();
    final socket = _data;
    _data = null;
    unawaited(socket?.close(WebSocketStatus.normalClosure).catchError((Object _) {}));
    if (_onClosed == null) {
      _pendingClose = reason;
    } else {
      _onClosed!(reason);
    }
  }

  @override
  Future<void> close() async {
    _closeLocally(const RemoteTransportClosed('CLIENT_CLOSED', 'The host closed the connection.', retryable: false));
  }
}
