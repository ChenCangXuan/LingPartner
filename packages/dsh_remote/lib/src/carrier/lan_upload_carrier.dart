// SPDX-FileCopyrightText: 2026 DSH Remote contributors
// SPDX-License-Identifier: MIT
// See THIRD_PARTY_NOTICES.md.
// Authenticated LAN direct upload side-channel (`workspace.upload.lan.v1`) and
// shared sliding-window binary upload helpers.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';

import '../channel/rpc_client.dart';
import '../crypto/noise_ik.dart';
import '../protocol/control.dart';
import '../protocol/messages.dart';
import '../util/bytes.dart';

/// Minimum payload size eligible for opening a dedicated LAN upload socket.
const int lanUploadMinBytes = 1024 * 1024;

/// Maximum lifetime of a single-use LAN upload ticket (ms).
const int lanUploadTicketMs = 10000;

/// Maximum connect deadline for a single LAN candidate address.
const Duration lanUploadConnectTimeout = Duration(seconds: 3);

/// Maximum Noise IK handshake deadline on a LAN upload socket.
const Duration lanUploadHandshakeTimeout = Duration(seconds: 5);

/// Concurrent in-flight binary chunk window for LAN direct uploads.
const int lanUploadWindowSize = 6;

/// Concurrent in-flight binary chunk window for main-tunnel scoped uploads.
const int tunnelBinaryUploadWindowSize = 3;

/// Verified Noise static keys for establishing an authenticated LAN upload
/// side-channel within an already pinned [RemoteHostSession].
class LanUploadAuth {
  const LanUploadAuth({
    required this.localPrivateKey,
    required this.localPublicKey,
    required this.remoteIdentityKey,
  });

  final String localPrivateKey;
  final String localPublicKey;
  final String remoteIdentityKey;
}

/// Validated response from `workspace.upload.lan.open`.
class LanUploadOffer {
  const LanUploadOffer({
    required this.sessionId,
    required this.uploadId,
    required this.connectionId,
    required this.url,
    required this.expiresInMs,
  });

  final String sessionId;
  final String uploadId;
  final String connectionId;
  final String url;
  final int expiresInMs;
}

/// Opens a LAN WebSocket connection; injectable for unit tests.
typedef LanUploadSocketConnector = Future<WebSocket> Function(Uri url, Duration timeout);

/// Calls `workspace.upload.lan.open` over the authenticated main tunnel.
typedef LanUploadOfferOpener = Future<Object?> Function(Map<String, Object?> params);

Future<WebSocket> _defaultLanSocketConnector(Uri url, Duration timeout) {
  var expired = false;
  final opening = WebSocket.connect(url.toString()).then((socket) {
    if (expired) {
      unawaited(socket.close(WebSocketStatus.normalClosure).catchError((Object _) {}));
    }
    return socket;
  });
  return opening.timeout(
    timeout,
    onTimeout: () {
      expired = true;
      throw TimeoutException('LAN upload WebSocket connect timed out', timeout);
    },
  );
}

final RegExp _ipv4PartPattern = RegExp(r'^\d{1,3}$');
final RegExp _uuidPattern = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
final RegExp _lanUploadPathPattern = RegExp(r'^/ds-harness-remote/upload/[A-Za-z0-9_-]{43}$');
final RegExp _scopedBucketPattern = RegExp(r'^[A-Za-z0-9._-]{1,64}$');

/// Returns true iff [address] is a canonical RFC1918 private IPv4 literal.
/// Mirrors `assets/host_kit/lib/remote/protocol/lan-upload.mjs::isLanUploadAddress`.
bool isLanUploadAddress(String address) {
  final parts = address.split('.');
  if (parts.length != 4) return false;
  final nums = <int>[];
  for (final part in parts) {
    if (!_ipv4PartPattern.hasMatch(part)) return false;
    final value = int.parse(part);
    if (value > 255 || value.toString() != part) return false;
    nums.add(value);
  }
  final a = nums[0];
  final b = nums[1];
  return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168);
}

/// Strictly validates a `workspace.upload.lan.open` offer against expected scope.
/// Mirrors `assets/host_kit/lib/remote/protocol/lan-upload.mjs::validateLanUploadOffer`.
LanUploadOffer validateLanUploadOffer(
  Object? input, {
  required String address,
  required String connectionId,
  required String sessionId,
  required String uploadId,
}) {
  final map = asMap(input);
  const expectedKeys = {'sessionId', 'uploadId', 'connectionId', 'url', 'expiresInMs'};
  if (map == null ||
      map.length != expectedKeys.length ||
      !map.keys.every(expectedKeys.contains)) {
    throw const ProtocolError('Invalid LAN upload offer.');
  }
  final offerSessionId = map['sessionId'];
  final offerUploadId = map['uploadId'];
  final offerConnectionId = map['connectionId'];
  final rawUrl = map['url'];
  final expiresInMs = map['expiresInMs'];
  if (offerSessionId is! String ||
      offerSessionId.isEmpty ||
      offerSessionId.length > 512 ||
      offerUploadId is! String ||
      !_uuidPattern.hasMatch(offerUploadId) ||
      offerConnectionId is! String ||
      offerConnectionId.isEmpty ||
      offerConnectionId.length > 512 ||
      rawUrl is! String ||
      rawUrl.length > 512 ||
      expiresInMs is! int ||
      expiresInMs <= 0 ||
      expiresInMs > lanUploadTicketMs) {
    throw const ProtocolError('Invalid LAN upload offer.');
  }
  final uri = Uri.tryParse(rawUrl);
  if (uri == null ||
      !isLanUploadAddress(address) ||
      uri.scheme != 'ws' ||
      uri.host != address ||
      !uri.hasPort ||
      uri.port < 1 ||
      uri.port > 65535 ||
      uri.userInfo.isNotEmpty ||
      rawUrl.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment ||
      !_lanUploadPathPattern.hasMatch(uri.path) ||
      offerConnectionId != connectionId ||
      offerSessionId != sessionId ||
      offerUploadId != uploadId) {
    throw const ProtocolError('Invalid LAN upload offer.');
  }
  return LanUploadOffer(
    sessionId: offerSessionId,
    uploadId: offerUploadId,
    connectionId: offerConnectionId,
    url: rawUrl,
    expiresInMs: expiresInMs,
  );
}

/// Computes the exact Noise IK prologue bound to [offer].
/// Mirrors `assets/host_kit/lib/remote/protocol/lan-upload.mjs::createLanUploadPrologue`.
Uint8List createLanUploadPrologue(LanUploadOffer offer) {
  final uri = Uri.parse(offer.url);
  final ticket = uri.pathSegments.last;
  return Uint8List.fromList(
    utf8.encode(
      jsonEncode([
        'ds-harness-remote/lan-upload/v1',
        offer.connectionId,
        offer.sessionId,
        offer.uploadId,
        ticket,
      ]),
    ),
  );
}

/// Validates a workspace upload file basename.
bool isSafeWorkspaceUploadName(String name, {int maxBytes = 220}) =>
    name.isNotEmpty &&
    utf8.encode(name).length <= maxBytes &&
    name != '.' &&
    name != '..' &&
    !RegExp(r'[\x00-\x1f\x7f/\\<>:"|?*]').hasMatch(name) &&
    !name.endsWith('.') &&
    !name.endsWith(' ') &&
    !name.startsWith('.dsh-upload-') &&
    !RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)', caseSensitive: false).hasMatch(name);

/// Validates a Host-returned scoped vault path (`.dsh-uploads/<bucket>/<name>`).
bool isValidScopedUploadPath(String path, String finalName) {
  const prefix = '.dsh-uploads/';
  if (!path.startsWith(prefix)) return false;
  final rest = path.substring(prefix.length);
  final slash = rest.indexOf('/');
  if (slash <= 0) return false;
  final bucket = rest.substring(0, slash);
  final namePart = rest.substring(slash + 1);
  if (bucket == '.' || bucket == '..' || !_scopedBucketPattern.hasMatch(bucket)) {
    return false;
  }
  return namePart == finalName;
}

/// Validates a commit or instant-open result object from the Host.
WorkspaceUploadedFile parseWorkspaceUploadResult(
  Object? raw, {
  required int expectedBytes,
  required bool scoped,
  required bool instant,
  String? ownerId,
  String? sha256,
}) {
  final result = asMap(raw);
  final finalName = result?['name'];
  final path = result?['path'];
  final bytes = result?['bytes'];
  final pathValid = finalName is String &&
      path is String &&
      (scoped ? isValidScopedUploadPath(path, finalName) : path == './$finalName');
  if (finalName is! String ||
      !isSafeWorkspaceUploadName(finalName, maxBytes: 227) ||
      !pathValid ||
      bytes is! int ||
      bytes != expectedBytes) {
    throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload commit result.');
  }
  return WorkspaceUploadedFile(
    name: finalName,
    path: path,
    bytes: expectedBytes,
    instant: instant,
    deduplicated: result?['deduplicated'] == true,
    reused: result?['reused'] == true,
    ownerId: ownerId,
    sha256: sha256,
  );
}

/// Sends `[startOffset, totalBytes)` in `[chunkBytes]` slices using a bounded
/// concurrent sliding window of [windowSize] in-flight RPCs.
///
/// Fails fast on the first chunk error or invalid ACK so the caller can stop
/// sending immediately and issue `workspace.upload.abort`.
Future<void> uploadChunksWithWindow({
  required Uint8List bytes,
  required String uploadId,
  required int startOffset,
  required int chunkBytes,
  required int windowSize,
  required Future<Object?> Function(int offset, Uint8List chunk) sendChunk,
  void Function(int sentBytes, int totalBytes)? onProgress,
}) {
  final totalBytes = bytes.length;
  if (startOffset >= totalBytes) {
    return Future<void>.value();
  }
  final ranges = <(int, int)>[];
  for (var offset = startOffset; offset < totalBytes;) {
    final end = offset + chunkBytes < totalBytes ? offset + chunkBytes : totalBytes;
    ranges.add((offset, end));
    offset = end;
  }
  final effectiveWindow = windowSize < 1 ? 1 : windowSize;
  final done = Completer<void>();
  var nextIndex = 0;
  var inFlight = 0;
  var failed = false;
  var ackedBytes = startOffset;

  void failNow(Object error, StackTrace stack) {
    if (failed) return;
    failed = true;
    if (!done.isCompleted) {
      done.completeError(error, stack);
    }
  }

  void pump() {
    while (!failed && inFlight < effectiveWindow && nextIndex < ranges.length) {
      final (offset, end) = ranges[nextIndex++];
      final length = end - offset;
      final slice = Uint8List.sublistView(bytes, offset, end);
      inFlight++;
      Future<Object?>.sync(() => sendChunk(offset, slice)).then(
        (ackRaw) {
          inFlight--;
          if (failed) return;
          final ack = asMap(ackRaw);
          final received = ack?['receivedBytes'];
          if (ack == null ||
              ack['uploadId'] != uploadId ||
              received is! int ||
              received < 0 ||
              received > totalBytes) {
            failNow(
              const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload chunk acknowledgement.'),
              StackTrace.current,
            );
            return;
          }
          ackedBytes += length;
          final reported = ackedBytes > totalBytes ? totalBytes : ackedBytes;
          onProgress?.call(reported, totalBytes);
          if (nextIndex < ranges.length) {
            pump();
          } else if (inFlight == 0 && !done.isCompleted) {
            done.complete();
          }
        },
        onError: (Object error, StackTrace stack) {
          inFlight--;
          failNow(error, stack);
        },
      );
    }
  }

  pump();
  return done.future;
}

/// Dedicated authenticated LAN WebSocket carrier for large binary uploads.
///
/// Any failure (offer refusal, 3 s connect timeout, handshake error, socket drop,
/// or upload RPC failure) cleans up resources and safely returns `null` so
/// [RemoteTunnelCarrier] can fall back silently to the main tunnel with a fresh
/// `uploadId`.
class LanUploadCarrier {
  LanUploadCarrier({
    required this.openOffer,
    required this.connectionId,
    required this.auth,
    required this.addresses,
    LanUploadSocketConnector? socketConnector,
    this.connectTimeout = lanUploadConnectTimeout,
    this.handshakeTimeout = lanUploadHandshakeTimeout,
    this.callTimeout = const Duration(seconds: 65),
    this.windowSize = lanUploadWindowSize,
  }) : _socketConnector = socketConnector ?? _defaultLanSocketConnector;

  final LanUploadOfferOpener openOffer;
  final String connectionId;
  final LanUploadAuth auth;
  final List<String> addresses;
  final LanUploadSocketConnector _socketConnector;
  final Duration connectTimeout;
  final Duration handshakeTimeout;
  final Duration callTimeout;
  final int windowSize;

  /// Attempts to upload [bytes] over a LAN direct channel. Returns `null` on
  /// any failure so the caller can fall back to the main tunnel seamlessly.
  Future<WorkspaceUploadedFile?> tryUpload({
    required String sessionId,
    required Uint8List bytes,
    required String name,
    String? placement,
    String? sha256,
    String? ownerId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final candidates = addresses.where(isLanUploadAddress).toList(growable: false);
    if (candidates.isEmpty) return null;

    for (final address in candidates) {
      final uploadId = uuidV7();
      final LanUploadOffer offer;
      try {
        final rawOffer = await openOffer(<String, Object?>{
          'sessionId': sessionId,
          'uploadId': uploadId,
          'address': address,
        });
        offer = validateLanUploadOffer(
          rawOffer,
          address: address,
          connectionId: connectionId,
          sessionId: sessionId,
          uploadId: uploadId,
        );
      } on Object {
        continue;
      }

      _LanNoiseRpcSocket? conn;
      var handshakeComplete = false;
      try {
        final uri = Uri.parse(offer.url);
        final socket = await _socketConnector(uri, connectTimeout);
        conn = _LanNoiseRpcSocket(
          socket: socket,
          noise: NoiseIkSession(
            role: NoiseRole.initiator,
            localPrivateKey: auth.localPrivateKey,
            localPublicKey: auth.localPublicKey,
            remotePublicKey: auth.remoteIdentityKey,
            prologue: createLanUploadPrologue(offer),
          ),
        );
        await conn.handshake(handshakeTimeout);
        handshakeComplete = true;

        final scope = <String, Object?>{'sessionId': sessionId, 'uploadId': uploadId};
        final openParams = <String, Object?>{
          ...scope,
          'name': name,
          'totalBytes': bytes.length,
          'encoding': 'binary-v1',
          'windowMax': windowSize,
          'placement': ?placement,
          'sha256': ?sha256,
          'ownerId': ?ownerId,
        };
        final opened = asMap(await conn.call('workspace.upload.open', openParams, timeout: callTimeout));
        if (opened == null || opened['uploadId'] != uploadId) {
          throw const ProtocolError('Invalid LAN workspace upload open acknowledgement.');
        }

        final isScoped = placement == 'scoped';
        if (opened['instant'] == true) {
          final uploaded = parseWorkspaceUploadResult(
            opened['result'],
            expectedBytes: bytes.length,
            scoped: isScoped,
            instant: true,
            ownerId: ownerId,
            sha256: sha256,
          );
          onProgress?.call(bytes.length, bytes.length);
          return uploaded;
        }

        final chunkBytes = opened['chunkBytes'];
        if (chunkBytes is! int || chunkBytes < 1 || chunkBytes > binaryUploadChunkBytes) {
          throw const ProtocolError('Invalid LAN workspace upload chunkBytes.');
        }
        final rawResume = opened['resumeOffset'];
        if (rawResume != null && (rawResume is! int || rawResume < 0 || rawResume > bytes.length)) {
          throw const ProtocolError('Invalid LAN workspace upload resumeOffset.');
        }
        final startOffset = (rawResume as int?) ?? 0;
        if (startOffset > 0) {
          onProgress?.call(startOffset, bytes.length);
        }

        final activeConn = conn;
        await uploadChunksWithWindow(
          bytes: bytes,
          uploadId: uploadId,
          startOffset: startOffset,
          chunkBytes: chunkBytes,
          windowSize: windowSize,
          sendChunk: (offset, chunk) => activeConn.call(
            'workspace.upload.chunk.binary',
            <String, Object?>{...scope, 'offset': offset, 'data': chunk},
            timeout: callTimeout,
          ),
          onProgress: onProgress,
        );

        final commitRaw = await conn.call('workspace.upload.commit', scope, timeout: callTimeout);
        final uploaded = parseWorkspaceUploadResult(
          commitRaw,
          expectedBytes: bytes.length,
          scoped: isScoped,
          instant: false,
          ownerId: ownerId,
          sha256: sha256,
        );
        onProgress?.call(bytes.length, bytes.length);
        return uploaded;
      } on Object {
        if (handshakeComplete) {
          // Transfer failed after reaching the Host over LAN; stop trying other
          // NICs so TunnelCarrier falls back immediately to the main tunnel.
          return null;
        }
        // Connect or handshake failed on this address; try next candidate NIC.
        continue;
      } finally {
        await conn?.close();
      }
    }
    return null;
  }
}

class _LanPendingRpc {
  _LanPendingRpc(this.completer, this.timer);

  final Completer<Object?> completer;
  final Timer timer;
}

/// Minimal Noise-IK + DSHF + `RemoteMessage` RPC session over a single
/// authenticated LAN upload WebSocket.
class _LanNoiseRpcSocket {
  _LanNoiseRpcSocket({required this.socket, required this.noise}) {
    _sub = socket.listen(
      _onData,
      onError: (Object error) => _fail(RemoteRpcException('TRANSPORT_CLOSED', '$error', isLocal: true)),
      onDone: () => _fail(const RemoteRpcException('TRANSPORT_CLOSED', 'LAN upload socket closed.', isLocal: true)),
      cancelOnError: true,
    );
  }

  final WebSocket socket;
  final NoiseIkSession noise;
  final SecureMessageCodec _incoming = SecureMessageCodec();
  final SecureMessageCodec _outgoing = SecureMessageCodec();
  final Map<String, _LanPendingRpc> _pending = {};
  final Completer<void> _handshakeDone = Completer<void>();
  StreamSubscription<Object?>? _sub;
  bool _closed = false;

  Future<void> handshake(Duration timeout) async {
    if (_closed) {
      throw const RemoteRpcException('TRANSPORT_CLOSED', 'LAN upload socket already closed.', isLocal: true);
    }
    _handshakeDone.future.ignore();
    try {
      socket.add(noise.writeHandshake());
      await _handshakeDone.future.timeout(timeout);
    } on Object {
      await close();
      rethrow;
    }
  }

  Future<Object?> call(String method, Object? params, {required Duration timeout}) {
    if (_closed || !noise.complete) {
      return Future<Object?>.error(
        const RemoteRpcException('TRANSPORT_CLOSED', 'LAN upload socket is not ready.', isLocal: true),
      );
    }
    final request = RemoteMessage.rpcRequest(method, params);
    final completer = Completer<Object?>();
    final timer = Timer(timeout, () {
      final pending = _pending.remove(request.id);
      if (pending != null && !pending.completer.isCompleted) {
        pending.completer.completeError(
          RemoteRpcException('RPC_TIMEOUT', 'LAN RPC $method timed out.', retryable: true, isLocal: true),
        );
      }
    });
    _pending[request.id] = _LanPendingRpc(completer, timer);
    try {
      final encoded = request.encode();
      final fragments = _outgoing.encode(encoded);
      for (final fragment in fragments) {
        socket.add(noise.encrypt(fragment));
      }
    } on Object catch (error) {
      final pending = _pending.remove(request.id);
      pending?.timer.cancel();
      _fail(RemoteRpcException('TRANSPORT_CLOSED', 'LAN send failed: $error', isLocal: true));
      return Future<Object?>.error(error);
    }
    return completer.future;
  }

  void _onData(Object? raw) {
    if (_closed) return;
    if (raw is! List<int>) {
      _fail(const RemoteRpcException('INVALID_MESSAGE', 'LAN upload socket received non-binary frame.', isLocal: true));
      return;
    }
    final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
    try {
      if (!noise.complete) {
        noise.readHandshake(bytes);
        if (!noise.complete) {
          throw const NoiseSessionError('SECURE_CHANNEL_FAILED', 'LAN Noise handshake incomplete.');
        }
        if (!_handshakeDone.isCompleted) _handshakeDone.complete();
        return;
      }
      final plaintext = _incoming.decode(noise.decrypt(bytes));
      if (plaintext == null) return;
      final message = RemoteMessage.decode(plaintext);
      switch (message.type) {
        case 'rpc.response':
          final payload = asMap(message.payload);
          final requestId = asString(payload?['requestId']);
          if (requestId == null) return;
          final pending = _pending.remove(requestId);
          pending?.timer.cancel();
          if (pending != null && !pending.completer.isCompleted) {
            pending.completer.complete(payload!['result']);
          }
        case 'rpc.error':
          final error = RpcErrorPayload.parse(message.payload);
          final pending = _pending.remove(error.requestId);
          pending?.timer.cancel();
          if (pending != null && !pending.completer.isCompleted) {
            pending.completer.completeError(
              RemoteRpcException(error.code, error.message, details: error.details, retryable: error.retryable ?? false),
            );
          }
        default:
          throw const ProtocolError('Unexpected message type on LAN upload socket.');
      }
    } on Object catch (error) {
      _fail(RemoteRpcException('SECURE_CHANNEL_FAILED', 'LAN upload socket error: $error', isLocal: true));
    }
  }

  void _fail(RemoteRpcException error) {
    if (_closed) return;
    _closed = true;
    if (!_handshakeDone.isCompleted) {
      _handshakeDone.completeError(error);
    }
    final entries = _pending.values.toList(growable: false);
    _pending.clear();
    for (final entry in entries) {
      entry.timer.cancel();
      if (!entry.completer.isCompleted) {
        entry.completer.completeError(error);
      }
    }
    noise.destroy();
    _incoming.reset();
    _outgoing.reset();
    unawaited(_sub?.cancel().catchError((Object _) {}));
    unawaited(socket.close(WebSocketStatus.normalClosure).catchError((Object _) {}));
  }

  Future<void> close() async {
    _fail(const RemoteRpcException('CLIENT_CLOSED', 'LAN upload socket closed.', isLocal: true));
    await _sub?.cancel().catchError((Object _) {});
    await socket.close(WebSocketStatus.normalClosure).catchError((Object _) {});
  }
}
