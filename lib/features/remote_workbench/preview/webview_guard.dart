/// WebView 预览安全围栏与渲染进程回收自愈组件（总方案 §2.1 #1、P0-4）。
///
/// 安全策略（与 `scripts/check_file_preview_boundary.py` 严格互锁，零 JS 桥）：
/// 1. `shouldInterceptRequest` 严格放行当前 `PageServer`（`127.0.0.1:<port>/<token>/...`）
///    或显式白名单源（仅 Mermaid 脚本源），所有公网子资源（`<img>`/`<script>`/`fetch`/CSS/字体）
///    及其他非授权源一律拦截返回 `403` 空响应；
/// 2. 通过文档启动期零桥脚本 + 禁用 `allowFileAccess` / `allowContentAccess` 拦截 `<input type="file">`
///    与文件选择器 API，严禁网页拉起手机本地文件选择；
/// 3. 统一托管 `onRenderProcessGone` 渲染进程回收态，提供原地重建恢复视图。
library;

import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../core/theme/app_icons.dart';
import '../../../widgets/common/app_empty_state.dart';
import 'page_server.dart';

/// 禁止网页内 `<input type="file">` 与现代文件选择 API 的零桥防护脚本。
///
/// 仅拦截 DOM 文件选择入口，不向页面暴露任何原生通信桥接对象。
const String kBlockFileInputScriptSource = r'''
(function () {
  function isFileInput(el) {
    if (!el || !el.tagName) return false;
    return el.tagName.toUpperCase() === 'INPUT' && ((el.type || '').toLowerCase() === 'file');
  }
  document.addEventListener('click', function (e) {
    var target = e.target;
    while (target && target !== document) {
      if (isFileInput(target)) {
        e.preventDefault();
        e.stopImmediatePropagation();
        return false;
      }
      if (target.tagName && target.tagName.toUpperCase() === 'LABEL' && target.control && isFileInput(target.control)) {
        e.preventDefault();
        e.stopImmediatePropagation();
        return false;
      }
      target = target.parentNode;
    }
  }, true);
  if (typeof HTMLElement !== 'undefined' && HTMLElement.prototype && HTMLElement.prototype.click) {
    var origClick = HTMLElement.prototype.click;
    HTMLElement.prototype.click = function () {
      if (isFileInput(this)) return;
      return origClick.apply(this, arguments);
    };
  }
  if (typeof HTMLInputElement !== 'undefined' && HTMLInputElement.prototype && HTMLInputElement.prototype.showPicker) {
    var origPicker = HTMLInputElement.prototype.showPicker;
    HTMLInputElement.prototype.showPicker = function () {
      if (isFileInput(this)) return;
      return origPicker.apply(this, arguments);
    };
  }
  if (typeof window !== 'undefined' && typeof window.showOpenFilePicker === 'function') {
    window.showOpenFilePicker = function () {
      return Promise.reject(new DOMException('File picker disabled in preview', 'NotAllowedError'));
    };
  }
})();
''';

/// 校验子资源请求是否允许放行；返回 `null` 表示放行，返回 `403` [WebResourceResponse] 表示拦截。
WebResourceResponse? evaluateWebViewSubresourceRequest(
  String rawUrl, {
  PageServer? server,
  Map<String, String>? requestHeaders,
  Set<String> allowedExternalOrigins = const <String>{},
}) {
  final String trimmed = rawUrl.trim();
  if (trimmed.isEmpty ||
      trimmed == 'about:blank' ||
      trimmed.startsWith('data:')) {
    return null;
  }
  if (server != null) {
    if (server.owns(trimmed)) return null;
    if (server.rebase(trimmed) != null &&
        _hasOwnedReferer(server, requestHeaders)) {
      return null;
    }
  }
  if (allowedExternalOrigins.isNotEmpty) {
    final Uri? uri = Uri.tryParse(trimmed);
    if (uri != null &&
        uri.scheme == 'https' &&
        allowedExternalOrigins.contains(uri.origin)) {
      return null;
    }
  }
  return WebResourceResponse(
    statusCode: 403,
    reasonPhrase: 'Forbidden',
    contentType: 'text/plain', // endpoint-exempt: 标准 MIME 类型，非远控端点
    contentEncoding: 'utf-8',
    headers: const <String, String>{'X-DSHP-Blocked': 'origin-not-allowed'},
    data: Uint8List(0),
  );
}

bool _hasOwnedReferer(PageServer server, Map<String, String>? headers) {
  if (headers == null || headers.isEmpty) return false;
  for (final MapEntry<String, String> entry in headers.entries) {
    if (entry.key.toLowerCase() == 'referer') {
      return server.owns(entry.value.trim());
    }
  }
  return false;
}

/// 构造严格沙箱化的 [InAppWebViewSettings]（开启子资源拦截、禁用本地文件与内容访问）。
InAppWebViewSettings buildGuardedWebViewSettings({
  bool javaScriptEnabled = true,
  bool supportZoom = true,
  bool transparentBackground = false,
  bool mediaPlaybackRequiresUserGesture = false,
  bool allowsInlineMediaPlayback = true,
}) {
  return InAppWebViewSettings(
    javaScriptEnabled: javaScriptEnabled,
    allowFileAccess: false,
    allowContentAccess: false,
    allowFileAccessFromFileURLs: false,
    allowUniversalAccessFromFileURLs: false,
    supportZoom: supportZoom,
    builtInZoomControls: supportZoom,
    displayZoomControls: false,
    mediaPlaybackRequiresUserGesture: mediaPlaybackRequiresUserGesture,
    allowsInlineMediaPlayback: allowsInlineMediaPlayback,
    transparentBackground: transparentBackground,
    useShouldOverrideUrlLoading: true,
    useShouldInterceptRequest: true,
  );
}

/// 构造禁用 `<input type="file">` 的文档启动期零桥 [UserScript] 列表。
UnmodifiableListView<UserScript> buildGuardedUserScripts() {
  return UnmodifiableListView<UserScript>(<UserScript>[
    UserScript(
      groupName: 'dshp-block-file-input',
      source: kBlockFileInputScriptSource,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      forMainFrameOnly: false,
    ),
  ]);
}

/// 统一 WebView 安全策略与渲染进程崩溃恢复容器。
class WebViewGuard extends StatefulWidget {
  const WebViewGuard({
    super.key,
    required this.viewKeyPrefix,
    required this.settings,
    this.initialUrlRequest,
    this.initialData,
    this.pageServer,
    this.allowedExternalOrigins = const <String>{},
    this.shouldOverrideUrlLoading,
    this.onWebViewCreated,
    this.onProgressChanged,
    this.onConsoleMessage,
    this.onRecovered,
    this.recoveryTitle = '网页渲染进程已回收',
    this.recoveryDescription = '系统回收了后台网页进程，点一下重新加载即可恢复显示。',
    this.webViewBuilder,
  });

  final String viewKeyPrefix;
  final InAppWebViewSettings settings;
  final URLRequest? initialUrlRequest;
  final InAppWebViewInitialData? initialData;
  final PageServer? pageServer;
  final Set<String> allowedExternalOrigins;
  final Future<NavigationActionPolicy?> Function(
    InAppWebViewController controller,
    NavigationAction action,
  )?
  shouldOverrideUrlLoading;
  final void Function(InAppWebViewController controller)? onWebViewCreated;
  final void Function(InAppWebViewController controller, int progress)?
  onProgressChanged;
  final void Function(InAppWebViewController controller, ConsoleMessage msg)?
  onConsoleMessage;
  final VoidCallback? onRecovered;
  final String recoveryTitle;
  final String recoveryDescription;

  /// 测试可注入自定义视图构造器以在不依赖原生 Android WebView 的环境下验证策略与崩溃恢复。
  final Widget Function(
    BuildContext context,
    int generation,
    VoidCallback simulateRendererGone,
  )?
  webViewBuilder;

  @override
  State<WebViewGuard> createState() => WebViewGuardState();
}

class WebViewGuardState extends State<WebViewGuard> {
  bool _rendererGone = false;
  int _generation = 0;

  bool get isRendererGone => _rendererGone;
  int get generation => _generation;

  /// 标记渲染进程已回收（供 `onRenderProcessGone` 与单测调用）。
  void markRendererGone() {
    if (mounted && !_rendererGone) {
      setState(() => _rendererGone = true);
    }
  }

  void _recover() {
    setState(() {
      _rendererGone = false;
      _generation++;
    });
    widget.onRecovered?.call();
  }

  Future<WebResourceResponse?> _interceptRequest(
    InAppWebViewController _,
    WebResourceRequest request,
  ) async {
    return evaluateWebViewSubresourceRequest(
      request.url.toString(),
      server: widget.pageServer,
      requestHeaders: request.headers,
      allowedExternalOrigins: widget.allowedExternalOrigins,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_rendererGone) {
      return AppEmptyState(
        icon: AppIcons.refresh,
        title: widget.recoveryTitle,
        description: widget.recoveryDescription,
        actionLabel: '重新加载',
        onAction: _recover,
      );
    }
    if (widget.webViewBuilder != null) {
      return widget.webViewBuilder!(context, _generation, markRendererGone);
    }
    return InAppWebView(
      key: ValueKey<String>('${widget.viewKeyPrefix}-$_generation'),
      initialUrlRequest: widget.initialUrlRequest,
      initialData: widget.initialData,
      initialSettings: widget.settings,
      initialUserScripts: buildGuardedUserScripts(),
      onWebViewCreated: widget.onWebViewCreated,
      shouldOverrideUrlLoading: widget.shouldOverrideUrlLoading,
      shouldInterceptRequest: _interceptRequest,
      onProgressChanged: widget.onProgressChanged,
      onConsoleMessage: widget.onConsoleMessage,
      onRenderProcessGone:
          (InAppWebViewController _, RenderProcessGoneDetail _) {
            markRendererGone();
          },
    );
  }
}
