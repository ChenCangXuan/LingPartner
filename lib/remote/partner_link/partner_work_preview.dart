import 'dart:convert';

import 'partner_work_route.dart';

import 'package:dsh_remote/dsh_remote.dart' show NoiseRole;

import 'partner_link_base.dart';
import 'partner_connection_pool.dart';
import 'partner_link_channel.dart';
import 'partner_link_guard.dart';
import 'partner_link_identity.dart';
import 'partner_link_service.dart';
import 'partner_link_transport.dart';

part 'partner_work_models.dart';

final class PartnerLinkSample {
  const PartnerLinkSample(this.name, this.path, this.roundTrip);
  final String name;
  final PartnerWorkPath path;
  final Duration roundTrip;
  String get label => switch (path) {
    PartnerWorkPath.lan || PartnerWorkPath.privateTcp => 'LAN',
    PartnerWorkPath.p2p => 'P2P',
    PartnerWorkPath.turn => 'TURN',
    PartnerWorkPath.relay => 'Relay',
    PartnerWorkPath.unmeasured => '路径未测得',
  };
}

/// The paired phone may request a bounded, read-only view of current work.
/// No local RPC names, parameters, private documents or session ids cross it.
final class PartnerWorkPreview {
  const PartnerWorkPreview(
    this.service,
    this.credential, {
    this.accountProvider,
  });

  final PartnerLinkService service;
  final PartnerLinkCredential credential;
  final PartnerLinkAccountProvider? accountProvider;

  static const _timeout = Duration(seconds: 6);
  static const _echo = 'lingpartner.work.echo.v1';
  static const _persistent = 'lingpartner.work.persistent.v2';
  static const _accepted = 'lingpartner.work.persistent.ready.v2';
  static final _compact = Expando<bool>();
  static bool compactFrames(PartnerLinkChannel channel) =>
      _compact[channel] == true;
  static const _request = 'lingpartner.work.preview.v1';
  // 保留现有握手和旧手机的只读摘要，新请求在加密后区分。
  static const _list = 'lingpartner.work.preview.v2';
  static const limit = 8;

  String get _addressKey => PartnerLinkStorageScope(
    account: credential.account,
    origin: credential.origin,
    deviceId: credential.localDeviceId,
    channel: credential.channel,
  ).key('work-endpoint');

  Future<void> remember(PartnerLinkEndpoint endpoint) async {
    if (PartnerLinkEndpoint.tryParse(endpoint.toJson()) == null) {
      partnerLinkInvalid();
    }
    await _check();
    await service.secretStore.write(
      _addressKey,
      jsonEncode({
        'session': credential.sessionId,
        'endpoint': endpoint.toJson(),
      }),
    );
  }

  Future<PartnerLinkEndpoint?> address() async {
    final value = await service.secretStore.read(_addressKey);
    if (value == null) return null;
    final data = jsonDecode(value);
    if (data is! Map || data['session'] != credential.sessionId) return null;
    return PartnerLinkEndpoint.tryParse(data['endpoint']);
  }

  Future<void> _check() async {
    if (credential.channel != service.appChannel ||
        !credential.scopes.contains(PartnerLinkScope.work)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '这次配对未授权查看工作。',
      );
    }
    final verdict = await service.check(
      PartnerLinkRequest(
        peerDeviceId: credential.peerDeviceId,
        peerIdentityKey: credential.peerPublicKey,
        sessionId: credential.sessionId,
        account: credential.account,
        origin: credential.origin,
        scope: PartnerLinkScope.work,
        access: PartnerLinkAccess.read,
        issuedAtMs: DateTime.now().millisecondsSinceEpoch,
        offline: false,
      ),
      accountProvider: accountProvider,
    );
    if (!verdict.allowed) {
      throw PartnerLinkRefusal(
        verdict.code ?? PartnerLinkCode.scopeNotGranted,
        '手机未获工作查看权限。',
      );
    }
  }

  Future<void> _open(PartnerLinkChannel channel, NoiseRole role) async {
    final identity = await service.tryIdentity();
    if (identity == null ||
        identity.deviceId != credential.localDeviceId ||
        identity.publicKey != credential.localPublicKey) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '本机身份已变化。',
      );
    }
    await channel.handshake(
      role: role,
      localPrivateKey: identity.privateKey,
      localPublicKey: identity.publicKey,
      expectedPeerKey: credential.peerPublicKey,
      prologue: utf8.encode(
        jsonEncode([
          _request,
          credential.sessionId,
          credential.account,
          credential.origin,
        ]),
      ),
      timeout: _timeout,
    );
    await _check();
  }

  // 只让此次 serve 刚解密的请求进入扩展操作。相同公钥的其他会话
  // 即便也完成过握手，也不能借用这次工作配对。
  static final _incoming =
      Expando<({PartnerLinkCredential credential, String raw})>();

  void claimDeviceRequest(PartnerLinkChannel channel, String raw) {
    final request = _incoming[channel];
    final peer = channel.peerStatic;
    if (request == null ||
        request.raw != raw ||
        !request.credential.isSameCredential(credential) ||
        !channel.isReady ||
        channel.isClosed ||
        peer == null ||
        partnerLinkEncodeKey(peer) != credential.peerPublicKey) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.peerMismatch,
        '未核实这次工作连接。',
      );
    }
    _incoming[channel] = null;
  }

  /// 每次请求只读一次当前工作板。第九条只用于判断是否还有更多工作。
  Future<void> serve(
    PartnerLinkChannel channel,
    Future<List<WorkPreviewDetail>> Function() read, {
    Future<bool> Function(PartnerLinkChannel channel, String request)?
    onRequest,
  }) async {
    Future<void> respond(String request) async {
      await _check();
      if (request == _echo) {
        final label = service.deviceLabel;
        await channel.send(jsonEncode({'name': label}));
        return;
      }
      if (onRequest != null) {
        _incoming[channel] = (credential: credential, raw: request);
        try {
          if (await onRequest(channel, request)) return;
        } finally {
          _incoming[channel] = null;
        }
      }
      String? selected;
      if (request != _request && request != _list) {
        final map = partnerLinkObject(decodePartnerLinkJson(request), const {
          'detail',
        });
        selected = _workId(map['detail']);
      }
      await _check();
      final rows = await read().timeout(_timeout);
      final visible = rows.take(limit);
      final items = [for (final row in visible) row.item];
      final preview = WorkPreview(items, more: rows.length > limit);
      // 同一标识出现两次时，既不显示重复行，也不猜测该打开哪件工作。
      WorkPreview.parse(preview.toJson());
      final Map<String, Object?> response;
      if (selected != null) {
        final match = visible
            .where((row) => row.item.workId == selected)
            .firstOrNull;
        response = match == null
            ? {'found': false}
            : {'detail': match.toJson()};
      } else if (request == _request) {
        response = {
          'items': [
            for (final item in items)
              {'title': item.title, 'status': item.status},
          ],
          'more': preview.more,
        };
      } else {
        response = preview.toJson();
      }
      await _check();
      await channel.send(jsonEncode(response));
    }

    try {
      await _open(channel, NoiseRole.responder);
      final first = await channel.receive(_timeout);
      if (first != _persistent) {
        await respond(first);
        return;
      }
      await channel.send(_accepted);
      _compact[channel] = true;
      while (!channel.isClosed && !channel.isRemoteEnded) {
        final String request;
        try {
          request = await channel.receive(const Duration(seconds: 60));
        } on PartnerLinkRefusal catch (e) {
          if (channel.isRemoteEnded ||
              channel.isClosed ||
              e.code == PartnerLinkCode.expired) {
            return;
          }
          rethrow;
        }
        await respond(request);
      }
    } finally {
      await channel.close();
    }
  }

  Future<WorkPreview> fetch(PartnerLinkTransportConnector connector) async =>
      WorkPreview.parse(await _exchange(connector, _list));

  /// null 仅表示电脑确认当前列表已不含此项。断线、换号与坏帧均抛错。
  Future<WorkPreviewDetail?> fetchDetail(
    PartnerLinkTransportConnector connector, {
    required String workId,
  }) async {
    final raw = await _exchange(
      connector,
      jsonEncode({'detail': _workId(workId)}),
    );
    final map = partnerLinkObject(raw, const {'found', 'detail'});
    if (map.length != 1) partnerLinkInvalid();
    if (map['found'] == false) return null;
    final detail = WorkPreviewDetail.parse(map['detail']);
    if (detail.item.workId != workId) partnerLinkInvalid();
    return detail;
  }

  Future<Object?> _exchange(
    PartnerLinkTransportConnector connector,
    String request,
  ) => withChannel(connector, (channel) async {
    await channel.send(request);
    return decodePartnerLinkJson(await channel.receive(_timeout));
  });

  /// 只测已认证链路的一次应用层请求与应答，不含解析设备、握手与手机复核耗时。
  Future<PartnerLinkSample> measure(
    PartnerLinkTransportConnector connector,
  ) async {
    PartnerWorkPath path = PartnerWorkPath.unmeasured;
    return withChannel(connector, (channel) async {
      final clock = Stopwatch()..start();
      await channel.send(_echo);
      final response = await channel.receive(_timeout);
      clock.stop();
      final payload = partnerLinkObject(decodePartnerLinkJson(response), const {
        'name',
      });
      final name = payload['name'];
      if (name is! String ||
          name.trim().isEmpty ||
          name.length > 128 ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(name)) {
        partnerLinkInvalid();
      }
      return PartnerLinkSample(name.trim(), path, clock.elapsed);
    }, onPath: (measured) => path = measured);
  }

  /// 请求独占已认证通道。新连接仅在业务数据发出前尝试协商，不重放调用。
  Future<T> withChannel<T>(
    PartnerLinkTransportConnector connector,
    Future<T> Function(PartnerLinkChannel channel) exchange, {
    void Function(PartnerWorkPath)? onPath,
  }) async {
    await _check();
    final endpoint = await address();
    final route = service.workRoute;
    if (endpoint == null && route == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '请用新版电脑端重新配对。',
      );
    }
    final key = jsonEncode(endpoint?.toJson());
    final pool = route?.pool;
    final version = pool?.generation;
    final reused = pool?.take(
      credential,
      key,
      allowRemote: route?.allowRemoteReuse?.call() ?? true,
    );

    Future<T> run(PartnerIdleConnection current, bool reusable) async {
      final channel = current.channel;
      var kept = false;
      try {
        if (pool != null && pool.generation != version) partnerLinkInvalid();
        route?.connected(credential, current.peer);
        final measured = PartnerWorkRoute.measuredPath(current.peer);
        onPath?.call(measured);
        final value = await exchange(channel);
        await _check();
        if (pool != null && version != pool.generation) partnerLinkInvalid();
        if (reusable &&
            pool != null &&
            (current.peer == null ||
                route?.allowRemoteReuse?.call() != false)) {
          kept = pool.keep(current, version!);
        }
        return value;
      } finally {
        pool?.release(channel);
        if (!kept) await channel.close();
      }
    }

    if (reused != null) return run(reused, true);
    while (true) {
      final connection = await route?.connect(
        credential,
        endpoint,
        connector,
        _timeout,
      );
      final channel = PartnerLinkChannel(
        connection?.transport ??
            await connector.connect(endpoint!, timeout: _timeout),
      );
      pool?.watch(channel);
      final peer = connection?.peer;
      final negotiate =
          pool != null &&
          pool.supports(credential) &&
          (peer == null || route?.allowRemoteReuse?.call() != false);
      try {
        await _open(channel, NoiseRole.initiator);
        if (negotiate) {
          try {
            await channel.send(_persistent);
            final answer = await channel.receive(_timeout);
            if (answer != _accepted) partnerLinkInvalid();
            _compact[channel] = true;
          } on PartnerLinkRefusal catch (e) {
            // 旧端会直接结束未识别的能力协商。只在认证已通过且还未调用 exchange 时兼容一次。
            if ((e.code != PartnerLinkCode.unavailable &&
                    e.code != PartnerLinkCode.expired) ||
                pool.generation != version) {
              rethrow;
            }
            pool.unsupported(credential);
            pool.release(channel);
            await channel.close();
            await _check();
            continue;
          }
        }
      } on Object {
        pool?.release(channel);
        await channel.close();
        rethrow;
      }
      return run(
        PartnerIdleConnection(channel, credential, key, peer),
        negotiate,
      );
    }
  }
}
