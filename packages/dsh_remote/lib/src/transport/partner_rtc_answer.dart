part of 'partner_relay_host.dart';

/// A platform adapter with an ordered remote DataChannel. The WebRTC app
/// supplies this separately from the account protocol's offering interface.
abstract interface class PartnerAnswerPeer implements RemotePeerConnection {
  static bool isDataOnly(String sdp) {
    final media = const LineSplitter().convert(sdp).where((line) => line.trimLeft().startsWith('m=')).toList();
    return media.length == 1 && media.single.startsWith('m=application ');
  }

  Future<String> answerOffer(String sdp);
}

extension _SelectPartnerTransport on _PartnerRelayTunnel {
  void _activate(RemoteTransportMode path) {
    if (_closed || _selected != null || _host.isClosed) return;
    if (!preferred.contains(path.name)) {
      _closeLocally(const RemoteTransportClosed('INVALID_MESSAGE', 'Unexpected transport selection.'));
      return;
    }
    _selected = path;
    _negotiationTimer?.cancel();
    if (path == RemoteTransportMode.relay) {
      _rtc?.dispose();
      _rtc = null;
    }
    if (!_host._incoming.isClosed) _host._incoming.add(this);
  }

  void _signal(String type, JsonMap payload) {
    if (_closed || !_canNegotiate) {
      if (type == 'signal.offer') _host._trace('local', {'type': 'rtcStateInactive'});
      return;
    }
    if (type == 'transport.selected') {
      final chosen = payload['transport'];
      if (_selected != null) {
        if (_selected!.name != chosen) {
          _closeLocally(const RemoteTransportClosed('INVALID_MESSAGE', 'Transport changed after selection.'));
        }
        return;
      }
      if (chosen == 'relay') {
        _activate(RemoteTransportMode.relay);
        return;
      }
      final rtc = _rtc;
      if (rtc == null ||
          !preferred.contains(chosen) ||
          !_host._rtcModes.contains(chosen) ||
          (chosen == 'turn') != rtc.relayOnly) {
        _closeLocally(const RemoteTransportClosed('INVALID_MESSAGE', 'Unnegotiated transport selection.'));
        return;
      }
      rtc.select(RemoteTransportMode.values.byName(chosen as String));
      return;
    }
    if (_selected == RemoteTransportMode.relay) return;
    if (type == 'signal.offer' && _rtc == null && _selected == null) {
      final answer = _rtc = _PartnerRtcAnswer(this);
      unawaited(answer.open(payload['sdp']! as String));
    } else if (type == 'signal.ice') {
      final candidate = asMap(payload['candidate']);
      if (candidate != null) _rtc?.add(candidate);
    }
  }
}

class _PartnerRtcAnswer {
  _PartnerRtcAnswer(this.tunnel);
  final _PartnerRelayTunnel tunnel;
  final _input = RtcChunkCodec(), _output = RtcChunkCodec();
  final _candidates = <JsonMap>[];
  RemoteTransportMode? selected;
  PartnerAnswerPeer? _peer;
  bool _ready = false, _disposed = false, _answered = false;
  bool get _current => !_disposed && !tunnel._closed && identical(tunnel._rtc, this);
  bool get relayOnly => !tunnel.preferred.any((e) => e == 'lan' || e == 'p2p');
  static final _relay = RegExp(r'(?:^|\s)typ\s+relay(?:\s|$)', caseSensitive: false);

  Future<void> open(String offer) async {
    try {
      // This link never negotiates audio, video or media capture.
      tunnel._host._trace('local', {'type': 'rtcStateStart'});
      if (!PartnerAnswerPeer.isDataOnly(offer)) {
        tunnel._host._trace('local', {'type': 'rtcStateMediaRejected'});
        throw const FormatException();
      }
      var servers = <RemoteIceServer>[];
      final fetch = tunnel._host._iceServers;
      if (fetch != null) {
        try {
          servers = await fetch(tunnel.connectionId).timeout(const Duration(seconds: 6));
        } on Object {
          if (relayOnly) rethrow;
        }
      }
      if (!_current) {
        tunnel._host._trace('local', {'type': 'rtcStateStale'});
        return;
      }
      if (!relayOnly) servers = stunOnlyIceServers(servers);
      if (relayOnly &&
          !servers.any((s) => s.urls.any((url) => RegExp('^turns?:', caseSensitive: false).hasMatch(url)))) {
        throw const FormatException();
      }
      final handlers = RemotePeerHandlers(
        iceTransportPolicy: relayOnly ? RemoteIceTransportPolicy.relay : RemoteIceTransportPolicy.all,
        onIceCandidate: (c) {
          if (!_current || (!relayOnly && _relay.hasMatch('${c['candidate']}'))) return;
          _signal('signal.ice', {'candidate': c});
        },
        onOpen: () {
          if (!_current) return;
          _ready = true;
          _publish();
        },
        onClosed: (_) => _fail(),
        onMessage: _message,
      );
      final connection = await tunnel._host._answerer!(servers, handlers);
      if (!_current || connection is! PartnerAnswerPeer) {
        await connection.close();
        _fail();
        return;
      }
      _peer = connection;
      final sdp = await connection.answerOffer(offer);
      if (!_current || sdp.trim().isEmpty) {
        _fail();
        return;
      }
      _signal('signal.answer', {'sdp': sdp});
      _answered = true;
      tunnel._host._trace('local', {'type': 'rtcStateAnswered'});
      for (final c in _candidates) {
        if (!_current) return;
        await connection.addIceCandidate(c).catchError((Object _) {});
      }
      _candidates.clear();
      _publish();
    } on Object {
      tunnel._host._trace('local', {'type': 'rtcStateFailed'});
      _fail();
    }
  }

  void _signal(String type, JsonMap data) {
    if (!_current) return;
    try {
      tunnel._host._sendControl(type, {
        'connectionId': tunnel.connectionId,
        'targetDeviceId': tunnel.remoteDeviceId,
        ...data,
      });
    } on Object {
      _fail();
    }
  }

  void add(JsonMap c) {
    if (!_current || (!relayOnly && _relay.hasMatch('${c['candidate']}'))) return;
    if (!_answered) {
      if (_candidates.length < 128) _candidates.add(c);
      return;
    }
    unawaited(_peer?.addIceCandidate(c).catchError((Object _) {}));
  }

  void select(RemoteTransportMode mode) {
    if (!_current || (selected != null && selected != mode)) {
      tunnel._closeLocally(const RemoteTransportClosed('CONNECTION_FAILED', 'Connection no longer available.'));
      return;
    }
    selected = mode;
    _publish();
  }

  void _publish() {
    if (_current && _ready && _answered && selected != null) tunnel._activate(selected!);
  }

  void _message(Uint8List data) {
    if (!_current || !_ready || selected == null) return;
    try {
      final whole = _input.decode(data);
      if (whole != null) tunnel._deliver(() => tunnel._onData!(whole, null));
    } on Object {
      _fail();
    }
  }

  Future<void> send(Uint8List data) async {
    for (final frame in _output.encode(data)) {
      final peer = _peer;
      if (!_current || peer == null || !_ready) {
        throw const RemoteTransportException('CONNECTION_FAILED', 'Data channel closed.');
      }
      if (peer is BufferedPeerConnection) {
        await (peer as BufferedPeerConnection)
            .waitForBufferedAmountBelow(512 * 1024)
            .timeout(const Duration(seconds: 15));
      }
      if (!_current) throw const RemoteTransportException('CONNECTION_FAILED', 'Data channel closed.');
      await peer.send(frame);
    }
  }

  void _fail() {
    if (!_current) return;
    // Before selection, let the initiator try TURN or relay on its schedule.
    if (selected != null) tunnel._closeLocally(const RemoteTransportClosed('CONNECTION_FAILED', 'Direct link closed.'));
    dispose();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _candidates.clear();
    unawaited(_peer?.close().catchError((Object _) {}));
    _peer = null;
  }
}
