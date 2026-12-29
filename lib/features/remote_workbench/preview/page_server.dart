/// HTML / SVG / 音视频本地回环令牌代理（`PageServer`，总方案 §2.1 #1）。
///
/// 安全边界（与 `scripts/check_file_preview_boundary.py` 严格互锁）：
/// 1. 仅绑定 `127.0.0.1:0`（`InternetAddress.loopbackIPv4`），绝不监听外部网卡；
/// 2. 每页启动生成 24 字节密码学随机令牌（32 字符 base64url），页面关闭即失效；
/// 3. 仅服务目标 HTML 所在目录子树（可选放宽至向上一级目录），严格拒绝 `..`、
///    反斜杠、空字节、无效令牌与子树外路径；
/// 4. 支持 `206 Partial Content` 分段范围与 `Referer` 根路径纠偏重定向。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../../remote/remote_file_preview_client.dart';
import 'preview_format_classifier.dart';

/// 从远控宿主或本地缓存物化指定路径的回调。
typedef PageServerFetch = Future<File> Function(String hostPath);

/// 轻量本地回环 HTTP 预览代理。
class PageServer {
  PageServer._(
    this._server,
    this._token,
    this._fetch,
    this._siteRoot,
    this._allowedRoot,
  );

  /// 启动本地代理。
  ///
  /// [siteRoot] 为网页所在目录（用于 `/assets/...` 根路径 `Referer` 纠偏）；
  /// [allowParentLevel] 为 true 时允许访问 [siteRoot] 向上一级的同级资源目录，
  /// 默认只允许 [siteRoot] 自身子树。
  static Future<PageServer> start(
    PageServerFetch fetch, {
    required String siteRoot,
    bool allowParentLevel = false,
  }) async {
    final Random random = Random.secure();
    final String token = base64Url
        .encode(List<int>.generate(24, (_) => random.nextInt(256)))
        .replaceAll('=', '');
    final String cleanSiteRoot = _normalizeHostDir(siteRoot);
    final String allowedRoot = allowParentLevel
        ? _parentOf(cleanSiteRoot)
        : cleanSiteRoot;
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    return PageServer._(server, token, fetch, cleanSiteRoot, allowedRoot)
      .._listen();
  }

  final HttpServer _server;
  final String _token;
  final PageServerFetch _fetch;
  final String _siteRoot;
  final String _allowedRoot;
  final Set<Future<void>> _requests = <Future<void>>{};
  Future<void>? _closing;

  int get port => _server.port;
  String get token => _token;
  String get siteRoot => _siteRoot;
  String get allowedRoot => _allowedRoot;
  bool get isClosed => _closing != null;

  /// 将宿主文件路径编码为带本页随机令牌的 `127.0.0.1` URL。
  Uri urlOf(String hostPath) {
    final String normalized = _normalizeHostPath(hostPath);
    final List<String> segments = normalized
        .split('/')
        .where((String s) => s.isNotEmpty)
        .toList(growable: false);
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _server.port,
      pathSegments: <String>[_token, ...segments],
    );
  }

  /// 解析属于本代理且位于授权子树内的宿主路径；非法/越界/他源一律返回 null。
  String? hostPathOf(String url) {
    final Uri? uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        uri.port != _server.port) {
      return null;
    }
    return _pathOf(uri.pathSegments, rawPath: uri.path);
  }

  bool owns(String url) => hostPathOf(url) != null;

  /// 将不带令牌的本机根路径（如 `/assets/app.js`）改写为带令牌的站内 URL。
  Uri? rebase(String url) {
    final Uri? uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        uri.port != _server.port) {
      return null;
    }
    final String? path = _rootPath(uri.pathSegments, rawPath: uri.path);
    if (path == null) return null;
    return urlOf(path).replace(
      query: uri.hasQuery ? uri.query : null,
      fragment: uri.hasFragment ? uri.fragment : null,
    );
  }

  String? _pathOf(List<String> segments, {String rawPath = ''}) {
    if (_containsRawTraversal(rawPath)) return null;
    if (segments.length < 2 || segments.first != _token) return null;
    final List<String>? rest = _indexed(segments.sublist(1));
    if (rest == null) return null;
    final String candidate = _reconstructHostPath(rest);
    if (!_isWithinAllowedRoot(candidate)) return null;
    return candidate;
  }

  String? _rootPath(List<String> segments, {String rawPath = ''}) {
    if (_containsRawTraversal(rawPath)) return null;
    if (segments.isNotEmpty && segments.first == _token) return null;
    final List<String>? named = _indexed(segments);
    if (named == null) return null;
    final String base = _siteRoot == '/' ? '' : _siteRoot;
    final String candidate = '$base/${named.join('/')}';
    if (!_isWithinAllowedRoot(candidate)) return null;
    return candidate;
  }

  static List<String>? _indexed(List<String> segments) {
    final List<String> named = segments.isEmpty || segments.last.isEmpty
        ? <String>[...segments.take(max(0, segments.length - 1)), 'index.html']
        : segments;
    return _plain(named) ? named : null;
  }

  static bool _plain(List<String> segments) => !segments.any(
    (String s) =>
        s.isEmpty ||
        s == '.' ||
        s == '..' ||
        s.contains('\\') ||
        s.contains('\u0000'),
  );

  static bool _containsRawTraversal(String rawPath) {
    if (rawPath.isEmpty) return false;
    final String decoded;
    try {
      decoded = Uri.decodeFull(rawPath);
    } on ArgumentError {
      return true;
    }
    if (decoded.contains('\\') || decoded.contains('\u0000')) return true;
    return decoded.split('/').any((String seg) => seg == '..');
  }

  bool _isWithinAllowedRoot(String candidate) {
    final String normCandidate = _normalizeHostPath(candidate);
    final String normAllowed = _allowedRoot;
    if (normAllowed == '/') return true;
    final bool windowsDrive = _hasWindowsDrive(normAllowed);
    final String a = windowsDrive ? normAllowed.toLowerCase() : normAllowed;
    final String c = windowsDrive ? normCandidate.toLowerCase() : normCandidate;
    return c == a || c.startsWith('$a/');
  }

  static bool _hasWindowsDrive(String path) =>
      RegExp(r'^[A-Za-z]:(?:/|$)').hasMatch(path);

  static String _reconstructHostPath(List<String> segments) {
    if (segments.isNotEmpty && RegExp(r'^[A-Za-z]:$').hasMatch(segments.first)) {
      return segments.join('/');
    }
    return '/${segments.join('/')}';
  }

  static String _normalizeHostPath(String raw) {
    final String slash = raw.replaceAll('\\', '/').trim();
    if (_hasWindowsDrive(slash)) {
      return slash.endsWith('/') && slash.length > 3
          ? slash.substring(0, slash.length - 1)
          : slash;
    }
    if (!slash.startsWith('/')) return '/$slash';
    return slash.endsWith('/') && slash.length > 1
        ? slash.substring(0, slash.length - 1)
        : slash;
  }

  static String _normalizeHostDir(String raw) {
    if (raw.trim().isEmpty) return '/';
    return _normalizeHostPath(raw);
  }

  static String _parentOf(String dir) {
    if (dir == '/' || dir.isEmpty) return '/';
    if (RegExp(r'^[A-Za-z]:/?$').hasMatch(dir)) return dir;
    final int slash = dir.lastIndexOf('/');
    if (slash <= 0) return '/';
    return dir.substring(0, slash);
  }

  ({String path, bool root})? _requested(HttpRequest request) {
    final List<String> segments = request.uri.pathSegments;
    final String rawPath = request.uri.path;
    final String? direct = _pathOf(segments, rawPath: rawPath);
    if (direct != null) return (path: direct, root: false);
    final String? referer = request.headers.value(HttpHeaders.refererHeader);
    if (referer == null || !owns(referer)) return null;
    final String? rebased = _rootPath(segments, rawPath: rawPath);
    if (rebased != null) return (path: rebased, root: true);
    return null;
  }

  Future<void> close() => _closing ??= () async {
    await _server.close(force: true);
    await Future.wait(List<Future<void>>.of(_requests));
  }();

  void _listen() {
    _server.listen((HttpRequest request) {
      final Future<void> handling = _handle(request).catchError((Object _) {});
      _requests.add(handling);
      unawaited(handling.whenComplete(() => _requests.remove(handling)));
    });
  }

  Future<void> _handle(HttpRequest request) async {
    final HttpResponse response = request.response;
    response.headers
      ..set(HttpHeaders.cacheControlHeader, 'no-store')
      ..set('X-Content-Type-Options', 'nosniff');
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      return response.close();
    }
    final ({String path, bool root})? requested = _requested(request);
    if (requested == null) {
      response.statusCode = HttpStatus.forbidden;
      return response.close();
    }
    final String path = requested.path;
    if (requested.root) {
      final Uri to = urlOf(
        path,
      ).replace(query: request.uri.hasQuery ? request.uri.query : null);
      response
        ..statusCode = HttpStatus.found
        ..headers.set(HttpHeaders.locationHeader, to.toString());
      return response.close();
    }
    final File file;
    final int length;
    try {
      file = await _fetch(path);
      length = await file.length();
    } on Object catch (error) {
      final String code = switch (error) {
        RemoteFilePreviewException(:final String code) => code,
        _ => '',
      };
      response.statusCode = switch (code) {
        'workspace-file/not-found' ||
        'NOT_FOUND' ||
        'workspace-file/not-regular-file' => HttpStatus.notFound,
        'WORKSPACE_PATH_DENIED' => HttpStatus.forbidden,
        'workspace-file/too-large' => HttpStatus.requestEntityTooLarge,
        _ => HttpStatus.badGateway,
      };
      return response.close();
    }
    response.headers
      ..contentType = ContentType.parse(previewMimeTypeOf(path))
      ..set(HttpHeaders.acceptRangesHeader, 'bytes');
    final ({int start, int end})? range = parseByteRange(
      request.headers.value(HttpHeaders.rangeHeader),
      length,
    );
    int start = 0;
    int end = length;
    if (range != null) {
      if (range.start >= length) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        return response.close();
      }
      start = range.start;
      end = range.end;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${end - 1}/$length',
      );
    }
    response.contentLength = end - start;
    if (request.method == 'HEAD') return response.close();
    try {
      await response.addStream(file.openRead(start, end));
    } finally {
      await response.close();
    }
  }
}

/// 解析单个 `bytes=start-end` Range 请求头为 `[start, end)` 半开区间。
({int start, int end})? parseByteRange(String? header, int length) {
  if (header == null) return null;
  final RegExpMatch? match = RegExp(
    r'^bytes=(\d*)-(\d*)$',
  ).firstMatch(header.trim());
  if (match == null) return null;
  final String first = match.group(1)!;
  final String last = match.group(2)!;
  if (first.isEmpty && last.isEmpty) return null;
  if (first.isEmpty) {
    final int? n = int.tryParse(last);
    if (n == null || n <= 0) return null;
    return (start: max(0, length - n), end: length);
  }
  final int? start = int.tryParse(first);
  if (start == null) return null;
  final int? stop = last.isEmpty ? null : int.tryParse(last);
  if (last.isNotEmpty && (stop == null || stop < start)) return null;
  return (
    start: start,
    end: stop == null || stop >= length ? length : stop + 1,
  );
}
