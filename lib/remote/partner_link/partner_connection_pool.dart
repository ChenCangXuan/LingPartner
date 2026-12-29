import 'dart:async';

import 'partner_link_channel.dart';
import 'partner_link_identity.dart';
import 'partner_work_route.dart' show PartnerWorkPeer;

/// 只保留一个已协商的空闲通道。使用中的请求各自独占，不复用失败请求。
final class PartnerConnectionPool {
  PartnerConnectionPool({this.idle = const Duration(seconds: 40)});
  final Duration idle;
  int _generation = 0;
  int get generation => _generation;
  Timer? _expiry;
  PartnerIdleConnection? _slot;
  String? _legacy;
  final _borrowed = <PartnerLinkChannel>{};

  bool supports(PartnerLinkCredential credential) =>
      _legacy != credential.sessionId;
  void unsupported(PartnerLinkCredential credential) {
    _legacy = credential.sessionId;
  }

  PartnerIdleConnection? take(
    PartnerLinkCredential credential,
    String endpoint, {
    required bool allowRemote,
  }) {
    final candidate = _slot;
    if (candidate == null) return null;
    _slot = null;
    _expiry?.cancel();
    final channel = candidate.channel;
    if (!candidate.credential.isSameCredential(credential) ||
        candidate.endpoint != endpoint ||
        channel.isClosed ||
        channel.isRemoteEnded ||
        (candidate.peer != null && !allowRemote)) {
      unawaited(channel.close());
      return null;
    }
    _borrowed.add(channel);
    return candidate;
  }

  void watch(PartnerLinkChannel channel) => _borrowed.add(channel);
  void release(PartnerLinkChannel channel) => _borrowed.remove(channel);

  bool keep(PartnerIdleConnection connection, int version) {
    final channel = connection.channel;
    _borrowed.remove(channel);
    if (version != _generation ||
        _slot != null ||
        channel.isClosed ||
        channel.isRemoteEnded) {
      return false;
    }
    _slot = connection;
    void retire() {
      if (!identical(_slot, connection)) return;
      _slot = null;
      _expiry?.cancel();
      unawaited(channel.close());
    }

    _expiry = Timer(idle, retire);
    if (!connection.watched) {
      connection.watched = true;
      unawaited(channel.remoteDone.then((_) => retire()));
    }
    return true;
  }

  Future<void> clear({bool includeBusy = true}) async {
    _generation++;
    _legacy = null;
    _expiry?.cancel();
    final old = _slot;
    _slot = null;
    final all = [if (old != null) old.channel, if (includeBusy) ..._borrowed];
    if (includeBusy) _borrowed.clear();
    await Future.wait(all.map((c) => c.close()));
  }
}

final class PartnerIdleConnection {
  PartnerIdleConnection(
    this.channel,
    this.credential,
    this.endpoint,
    this.peer,
  );
  final PartnerLinkChannel channel;
  final PartnerLinkCredential credential;
  final String endpoint;
  final PartnerWorkPeer? peer;
  bool watched = false;
}
