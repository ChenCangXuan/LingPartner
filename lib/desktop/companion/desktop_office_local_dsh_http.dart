part of 'desktop_office_local_dsh.dart';

/// Only the official CLI's plain, root-mounted loopback launch URL.
/// Never pass pasted text to Uri.parse, exception constructors or tracing.
final class _Loopback implements HttpClient {
  _Loopback(this.origin, this.allowed);

  static final _url = RegExp(
    r'^(?:dsh web: )?http://127\.0\.0\.1:([1-9][0-9]{0,4})/\?token=([A-Za-z0-9._~-]+)$',
  );

  static (Uri, String) parse(String input) {
    if (input.length > 4096) throw _invalid;
    final match = _url.firstMatch(input.trim());
    if (match == null) throw _invalid;
    final port = int.parse(match[1]!);
    if (port > 65535 || port == 8559) throw _invalid;
    return (Uri.http('127.0.0.1:$port'), match[2]!);
  }

  final Uri origin;
  // The Dart VM network profiler retains request URLs and headers. Never
  // borrow a caller-installed transport or change global profiling settings.
  bool get _private =>
      !HttpClient.enableTimelineLogging && HttpOverrides.current == null;
  bool _upgradeStarted = false;
  final bool Function() allowed;
  final _direct = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..idleTimeout = const Duration(seconds: 10)
    ..findProxy = (_) => 'DIRECT';

  // Login returns the cookie on a 302/303. Validate Location without
  // fetching it. The SDK's regular login discards Location before validation.
  Future<DshCookie> login(String token) async {
    if (!_private || !allowed()) throw _denied;
    final req = await _direct.getUrl(
      origin.replace(path: '/', queryParameters: {'token': token}),
    );
    req.followRedirects = false;
    final res = await req.close();
    final target = res.headers.value(HttpHeaders.locationHeader);
    if (!allowed() ||
        (res.statusCode != 302 && res.statusCode != 303) ||
        (target != '/' && target != './' && target != '$origin/')) {
      throw _failed;
    }
    final cookie = res.cookies.singleWhere(
      (c) => c.name.startsWith('dsh-auth-') && c.value.isNotEmpty,
    );
    if (cookie.secure ||
        cookie.domain != null ||
        (cookie.path != null && cookie.path != '/') ||
        (cookie.maxAge ?? 1) <= 0 ||
        cookie.expires?.isBefore(DateTime.now()) == true) {
      throw _failed;
    }
    await res.drain<void>();
    return DshCookie(
      name: cookie.name,
      value: cookie.value,
      authority: origin.authority,
    );
  }

  // DshConnection and WebSocket.connect both use openUrl. The SDK may
  // re-enable followRedirects on POST, so also cap redirects at zero.
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    if (!_private ||
        !allowed() ||
        url.scheme != 'http' ||
        url.authority != origin.authority ||
        url.userInfo.isNotEmpty ||
        // dart:io reconstructs a WebSocket URI with an empty fragment.
        url.fragment.isNotEmpty ||
        !(method == 'GET' &&
                !_upgradeStarted &&
                url.path == '/api/remote.mux' ||
            method == 'POST' && url.path.startsWith('/api/'))) {
      throw const DshHttpException(403, 'Local connection refused');
    }
    if (method == 'GET') _upgradeStarted = true;
    final req = await _direct.openUrl(method, url);
    return req
      ..followRedirects = false
      ..maxRedirects = 0;
  }

  @override
  void close({bool force = false}) => _direct.close(force: true);

  @override
  Never noSuchMethod(Invocation invocation) => throw _denied;
}
