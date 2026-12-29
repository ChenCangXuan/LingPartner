part of 'partner_cloud_relay.dart';

/// 默认 HTTP 实现：只允许 HTTPS 或本机回环地址，系统默认校验 TLS 证书。
final class PartnerRelayHttpClient implements PartnerRelayHttpPort {
  PartnerRelayHttpClient({HttpClient? httpClient}) : _injected = httpClient;

  final HttpClient? _injected;

  Future<Map<String, Object?>> _post(
    String baseUrl,
    String path,
    Map<String, Object?> body, {
    String? token,
    String? deviceId,
    int? generation,
  }) async {
    final Uri base = Uri.parse(baseUrl);
    final bool loopback =
        base.host == '127.0.0.1' ||
        base.host == '::1' ||
        base.host == 'localhost';
    if (base.scheme != 'https' && !(base.scheme == 'http' && loopback)) {
      throw const PartnerRelayHttpException(0, 'insecure_origin');
    }
    final HttpClient client = _injected ?? HttpClient();
    try {
      final String prefix = base.path.endsWith('/')
          ? base.path.substring(0, base.path.length - 1)
          : base.path;
      final Uri uri = base.replace(path: '$prefix$path');
      final HttpClientRequest req = await client
          .postUrl(uri)
          .timeout(const Duration(seconds: 12));
      req.headers.set('content-type', 'application/json; charset=utf-8');
      if (token != null) req.headers.set('authorization', 'Bearer $token');
      if (deviceId != null) req.headers.set('x-device-id', deviceId);
      if (generation != null) {
        req.headers.set('x-device-generation', '$generation');
      }
      final List<int> payload = utf8.encode(jsonEncode(body));
      req.contentLength = payload.length;
      req.add(payload);
      final HttpClientResponse res = await req.close().timeout(
        const Duration(seconds: 12),
      );
      final String text = await utf8.decoder
          .bind(res)
          .join()
          .timeout(const Duration(seconds: 12));
      final Object? decoded = text.trim().isEmpty
          ? <String, Object?>{}
          : jsonDecode(text);
      final Map<String, Object?> map = decoded is Map
          ? decoded.map((Object? k, Object? v) => MapEntry('$k', v))
          : <String, Object?>{};
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw PartnerRelayHttpException(
          res.statusCode,
          '${map['error'] ?? 'http_error'}',
        );
      }
      return map;
    } on PartnerRelayHttpException {
      rethrow;
    } on TimeoutException {
      throw const PartnerRelayHttpException(0, 'timeout');
    } on HandshakeException {
      throw const PartnerRelayHttpException(0, 'handshake_exception');
    } on SocketException {
      throw const PartnerRelayHttpException(0, 'socket_exception');
    } on FormatException {
      throw const PartnerRelayHttpException(502, 'bad_gateway_response');
    } finally {
      if (_injected == null) client.close(force: true);
    }
  }

  @override
  Future<void> registerDevice(PartnerCloudRelayConfig device) async {
    await _post(
      device.baseUrl,
      '/v1/register', // endpoint-exempt: 自有密文中继 API 路径
      <String, Object?>{
        'deviceId': device.deviceId,
        'generation': device.generation,
        'token': device.token,
      },
    );
  }

  @override
  Future<void> deposit({
    required PartnerCloudRelayConfig from,
    required String toDevice,
    required int toGeneration,
    required Map<String, Object?> envelope,
  }) async {
    await _post(
      from.baseUrl,
      '/v1/deposit', // endpoint-exempt: 自有密文中继 API 路径
      <String, Object?>{
        'envelope': envelope,
        'toDevice': toDevice,
        'toGeneration': toGeneration,
      },
      token: from.token,
      deviceId: from.deviceId,
      generation: from.generation,
    );
  }

  @override
  Future<List<PartnerCloudEnvelope>> pull(
    PartnerCloudRelayConfig config, {
    int limit = 100,
  }) async {
    final Map<String, Object?> raw = await _post(
      config.baseUrl,
      '/v1/pull', // endpoint-exempt: 自有密文中继 API 路径
      <String, Object?>{'limit': limit},
      token: config.token,
      deviceId: config.deviceId,
      generation: config.generation,
    );
    final Object? items = raw['items'];
    if (items is! List) return const <PartnerCloudEnvelope>[];
    return <PartnerCloudEnvelope>[
      for (final Object? item in items)
        if (item is Map)
          PartnerCloudEnvelope.fromJson(
            item.map((Object? k, Object? v) => MapEntry('$k', v)),
          ),
    ];
  }

  @override
  Future<int> ack({
    required PartnerCloudRelayConfig config,
    required String fromDevice,
    required int fromGeneration,
    required int ackedUpTo,
  }) async {
    final Map<String, Object?> raw = await _post(
      config.baseUrl,
      '/v1/ack', // endpoint-exempt: 自有密文中继 API 路径
      <String, Object?>{
        'fromDevice': fromDevice,
        'fromGeneration': fromGeneration,
        'ackedUpTo': ackedUpTo,
      },
      token: config.token,
      deviceId: config.deviceId,
      generation: config.generation,
    );
    return (raw['ackedUpTo'] as num?)?.toInt() ?? ackedUpTo;
  }

  @override
  Future<int> ackMetaItems(
    PartnerCloudRelayConfig config,
    List<String> itemIds,
  ) async {
    final Map<String, Object?> raw = await _post(
      config.baseUrl,
      '/v1/ack-items', // endpoint-exempt: 自有密文中继 API 路径
      <String, Object?>{'itemIds': itemIds},
      token: config.token,
      deviceId: config.deviceId,
      generation: config.generation,
    );
    return (raw['released'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<void> revokeSelfGeneration(
    PartnerCloudRelayConfig config, {
    required int targetGeneration,
  }) async {
    await _post(
      config.baseUrl,
      '/v1/revoke', // endpoint-exempt: 自有密文中继 API 路径
      <String, Object?>{
        'targetDevice': config.deviceId,
        'targetGeneration': targetGeneration,
      },
      token: config.token,
      deviceId: config.deviceId,
      generation: config.generation,
    );
  }
}
