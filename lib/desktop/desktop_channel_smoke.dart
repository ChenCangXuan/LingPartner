import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/foundation.dart' show kDebugMode, listEquals;

import '../remote/remote_peer_connector.dart';

/// Native data-channel check for the background engine. No account, workspace,
/// STUN, TURN, microphone, or external signaling server is used.
Future<void> verifyDesktopDataChannel() async {
  if (!kDebugMode) throw StateError('Debug check only');
  final phone = _Endpoint();
  final computer = _Endpoint();
  try {
    await phone.open(computer);
    await computer.open(phone);
    final sdp = await phone.link!.createOffer(remoteDataChannelLabel);
    final reply = await (computer.link! as PartnerAnswerPeer).answerOffer(sdp);
    await phone.link!.setAnswer(reply);
    await Future.wait([phone.flush(), computer.flush()]);
    await Future.wait([phone.ready.future, computer.ready.future]);
    final first = Uint8List.fromList([71, 87, 120, 10]);
    final second = Uint8List.fromList([21, 0, 42, 99, 21]);
    await phone.link!.send(first);
    if (!listEquals(await computer.read.future, first)) {
      throw StateError('Inbound data mismatch');
    }
    await computer.link!.send(second);
    if (!listEquals(await phone.read.future, second)) {
      throw StateError('Outbound data mismatch');
    }
  } finally {
    await phone.link?.close();
    await computer.link?.close();
  }
}

class _Endpoint {
  final ready = Completer<void>();
  final read = Completer<Uint8List>();
  final queued = <Map<String, Object?>>[];
  RemotePeerConnection? link;
  bool applying = false;

  Future<void> open(_Endpoint other) async {
    link = await flutterPeerConnector(
      const [],
      RemotePeerHandlers(
        onOpen: () {
          if (!ready.isCompleted) ready.complete();
        },
        onIceCandidate: other.add,
        onMessage: (data) {
          if (!read.isCompleted) read.complete(data);
        },
        onClosed: (_) {},
      ),
    );
  }

  void add(Map<String, Object?> candidate) {
    if (!applying) {
      queued.add(candidate);
    } else {
      unawaited(link?.addIceCandidate(candidate).catchError((Object _) {}));
    }
  }

  Future<void> flush() async {
    applying = true;
    for (final candidate in queued) {
      await link!.addIceCandidate(candidate).catchError((Object _) {});
    }
    queued.clear();
  }
}
