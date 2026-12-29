/// HTML 网页视觉直览、SVG 无损缩放三态背景与 Mermaid 图表渲染预览（总方案 §2.1 #1）。
///
/// 安全约束（与 `scripts/check_file_preview_boundary.py` 严格互锁）：
/// - 本地 HTTP 代理 [PageServer] 仅监听 `127.0.0.1` 随机端口 + 24 字节单页随机令牌；
/// - WebView 严禁注入任何 JS 桥，严禁文件选择弹窗，外链一律拦截交系统浏览器；
/// - 监听渲染进程回收（`onRenderProcessGone`）并原地提供一键恢复自愈。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/palette/palette_slots.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../remote/remote_file_preview_client.dart';
import 'remote_file_preview_error.dart' show describeRemotePreviewError;
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../../../widgets/common/rich_markdown/code_syntax_highlighter.dart';
import 'page_server.dart';
import 'preview_format_classifier.dart';
import 'webview_guard.dart';

/// SVG 矢量图三态背景（浅色底 / 深色底 / 透明棋盘格）。
enum SvgPreviewBackdrop { light, dark, checker }

/// Mermaid 渲染脚本镜像源（国内 npmmirror 优先）。
const List<String> kMermaidScriptUrls = <String>[
  'https://registry.npmmirror.com/mermaid/11.4.1/files/dist/mermaid.min.js',
  'https://cdn.jsdelivr.net/npm/mermaid@11.4.1/dist/mermaid.min.js',
  'https://unpkg.com/mermaid@11.4.1/dist/mermaid.min.js',
];

/// 生成支持 `10x` 双指无损缩放与三态背景切换的 SVG 宿主 HTML。
String buildSvgPreviewHtml(
  Uri svgUrl, {
  SvgPreviewBackdrop backdrop = SvgPreviewBackdrop.light,
}) {
  final String src = const HtmlEscape(HtmlEscapeMode.attribute)
      .convert(svgUrl.toString());
  final String cls = switch (backdrop) {
    SvgPreviewBackdrop.light => 'light',
    SvgPreviewBackdrop.dark => 'dark',
    SvgPreviewBackdrop.checker => 'checker',
  };
  const String full = '100%';
  return '''
<!doctype html>
<html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=10, user-scalable=yes">
<style>
html,body{margin:0;height:$full;}
body{display:flex;align-items:center;justify-content:center;background:#ffffff;}
body.dark{background:#16171a;}
body.checker{background-color:#ffffff;background-image:linear-gradient(45deg,#e4e4e7 25%,transparent 25%),linear-gradient(-45deg,#e4e4e7 25%,transparent 25%),linear-gradient(45deg,transparent 75%,#e4e4e7 75%),linear-gradient(-45deg,transparent 75%,#e4e4e7 75%);background-size:16px 16px;background-position:0 0,0 8px,8px -8px,-8px 0;}
img{width:$full;height:$full;object-fit:contain;box-sizing:border-box;padding:24px;}
</style></head>
<body class="$cls"><img src="$src" alt=""></body></html>''';
}

/// 生成零 JS 桥的 Mermaid 严格沙箱渲染 HTML（状态通过标准 console 信号回报，不注桥）。
String buildMermaidPreviewHtml(
  String source, {
  required bool dark,
  required Color background,
  required Color foreground,
}) {
  String cssColor(Color c) =>
      'rgb(${(c.r * 255).round()},${(c.g * 255).round()},${(c.b * 255).round()})';
  final String safeSource = jsonEncode(source).replaceAll('</', r'<\/');
  final String safeUrls = jsonEncode(kMermaidScriptUrls);
  final String origins = kMermaidScriptUrls
      .map((String url) => Uri.parse(url).origin)
      .toSet()
      .join(' ');
  const String full = '100%';
  return '''
<!doctype html>
<html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' $origins; style-src 'unsafe-inline'; img-src data:; font-src data:">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=6, user-scalable=yes">
<style>
html,body{margin:0;background:${cssColor(background)};color:${cssColor(foreground)};}
#chart{box-sizing:border-box;min-height:100vh;padding:24px 16px;display:flex;align-items:center;justify-content:center;}
#chart svg{max-width:$full;height:auto;}
</style></head>
<body><div id="chart"></div>
<script>
const source = $safeSource;
const urls = $safeUrls;
function report(tag){ try { console.info('DSHP_MERMAID:' + tag); } catch (_) {} }
async function render(){
  try {
    mermaid.initialize({startOnLoad:false, securityLevel:'strict', theme:'${dark ? 'dark' : 'default'}'});
    const out = await mermaid.render('dshp-chart', source);
    document.getElementById('chart').innerHTML = out.svg;
    report('ok');
  } catch (e) { report('syntax'); }
}
function load(i){
  if (i >= urls.length) { report('offline'); return; }
  const s = document.createElement('script');
  s.src = urls[i];
  s.onload = render;
  s.onerror = function(){ load(i + 1); };
  document.head.appendChild(s);
}
load(0);
</script></body></html>''';
}

/// HTML / SVG 应用内渲染预览面板（支持效果/源码切换、SVG 三态底色与渲染进程回收自愈）。
class WebPreviewPane extends StatefulWidget {
  const WebPreviewPane({
    super.key,
    required this.client,
    required this.sessionId,
    required this.hostPath,
    this.isSvg = false,
    this.showSource = false,
    this.svgBackdrop = SvgPreviewBackdrop.light,
    this.revision = 0,
    this.allowParentLevel = false,
    this.initialLocalFile,
    this.onFileMaterialized,
    this.onReloadedForTesting,
    this.webViewBuilderForTesting,
  });

  final RemoteFilePreviewClient client;
  final String sessionId;
  final String hostPath;
  final bool isSvg;
  final bool showSource;
  final SvgPreviewBackdrop svgBackdrop;
  final int revision;
  final bool allowParentLevel;
  final File? initialLocalFile;
  final ValueChanged<File>? onFileMaterialized;
  final ValueChanged<int>? onReloadedForTesting;
  final Widget Function(
    BuildContext context,
    int generation,
    VoidCallback simulateRendererGone,
  )?
  webViewBuilderForTesting;

  @override
  State<WebPreviewPane> createState() => _WebPreviewPaneState();
}

class _WebPreviewPaneState extends State<WebPreviewPane> {
  static const int _kPageMaxBytes = 32 * 1024 * 1024;
  static const int _kAssetMaxBytes = 128 * 1024 * 1024;

  PageServer? _server;
  Uri? _entryUrl;
  File? _latestEntryFile;
  InAppWebViewController? _controller;
  String? _sourceText;
  String? _errorMessage;
  bool _loading = true;
  int _progress = 0;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  @override
  void didUpdateWidget(covariant WebPreviewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision && _errorMessage == null) {
      unawaited(_reloadOnRevision(widget.revision));
    }
    if (widget.isSvg &&
        oldWidget.svgBackdrop != widget.svgBackdrop &&
        _controller != null &&
        _entryUrl != null) {
      unawaited(
        _controller!.loadData(
          data: buildSvgPreviewHtml(_entryUrl!, backdrop: widget.svgBackdrop),
          baseUrl: WebUri(_entryUrl.toString()),
        ),
      );
    }
  }

  @override
  void dispose() {
    _epoch++;
    _controller = null;
    unawaited(_server?.close());
    super.dispose();
  }

  Future<void> _reloadOnRevision(int revision) async {
    try {
      final File? updated = await _materializeEntry(forceRemoteRefresh: true);
      if (updated != null && mounted) {
        _latestEntryFile = updated;
        widget.onFileMaterialized?.call(updated);
        _sourceText = await _readSourceSnippet(updated);
        if (mounted) setState(() {});
      }
      await _controller?.reload();
      widget.onReloadedForTesting?.call(revision);
    } on Object {
      // 自动刷新遇瞬时网络异常时保留当前已渲染画面，等待下次保存或手动重试。
    }
  }

  Future<File?> _materializeEntry({bool forceRemoteRefresh = false}) async {
    final File? initial = widget.initialLocalFile;
    if (!forceRemoteRefresh && initial != null && await initial.exists()) {
      return initial;
    }
    final Directory tmp = await getTemporaryDirectory();
    final Directory cacheDir = Directory('${tmp.path}/remote_preview_web');
    return widget.client.materializeToFile(
      widget.sessionId,
      widget.hostPath,
      cacheDir: cacheDir,
      maxBytes: _kPageMaxBytes,
    );
  }

  Future<String> _readSourceSnippet(File file) async {
    final List<int> bytes = await file.readAsBytes();
    final String full = utf8.decode(bytes, allowMalformed: true);
    const int cap = 256 * 1024;
    if (full.length <= cap) return full;
    return '${full.substring(0, cap)}\n…（源码过长，已截断展示前段）';
  }

  Future<void> _boot() async {
    final int epoch = ++_epoch;
    setState(() {
      _loading = true;
      _errorMessage = null;
    });
    try {
      final File? entryFile = await _materializeEntry();
      if (entryFile == null) {
        throw const RemoteFilePreviewException('NOT_FOUND', '未能读取目标网页文件。');
      }
      _latestEntryFile = entryFile;
      widget.onFileMaterialized?.call(entryFile);
      final String source = await _readSourceSnippet(entryFile);
      final Directory tmp = await getTemporaryDirectory();
      final Directory assetCacheDir = Directory(
        '${tmp.path}/remote_preview_web',
      );
      final String entryNorm = widget.hostPath.replaceAll('\\', '/');
      final String siteRoot = previewParentDir(entryNorm);
      final PageServer server =
          _server ??
          await PageServer.start(
            (String requestedPath) async {
              if (requestedPath == entryNorm ||
                  requestedPath == '/$entryNorm') {
                return _latestEntryFile ?? entryFile;
              }
              return widget.client.materializeToFile(
                widget.sessionId,
                requestedPath,
                cacheDir: assetCacheDir,
                maxBytes: _kAssetMaxBytes,
              );
            },
            siteRoot: siteRoot.isEmpty ? '/' : siteRoot,
            allowParentLevel: widget.allowParentLevel,
          );
      if (!mounted || epoch != _epoch) {
        if (!identical(_server, server)) unawaited(server.close());
        return;
      }
      setState(() {
        _server = server;
        _entryUrl = server.urlOf(entryNorm);
        _sourceText = source;
        _loading = false;
      });
    } on Object catch (error) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _errorMessage = describeRemotePreviewError(
          error,
          fallback: '暂时无法加载该网页预览，请确认电脑连接正常后重试。',
        );
        _loading = false;
      });
    }
  }

  Future<NavigationActionPolicy> _decideNavigation(
    NavigationAction action,
  ) async {
    final String rawUrl = action.request.url?.toString() ?? '';
    if (rawUrl.isEmpty ||
        rawUrl == 'about:blank' ||
        rawUrl.startsWith('data:')) {
      return NavigationActionPolicy.ALLOW;
    }
    final PageServer? server = _server;
    if (server != null && server.owns(rawUrl)) {
      return NavigationActionPolicy.ALLOW;
    }
    final Uri? rebased = server?.rebase(rawUrl);
    if (rebased != null) {
      unawaited(
        _controller?.loadUrl(
          urlRequest: URLRequest(url: WebUri(rebased.toString())),
        ),
      );
      return NavigationActionPolicy.CANCEL;
    }
    final Uri? external = Uri.tryParse(rawUrl);
    if (external != null &&
        (external.scheme == 'http' || external.scheme == 'https')) {
      unawaited(launchUrl(external, mode: LaunchMode.externalApplication));
    }
    return NavigationActionPolicy.CANCEL;
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    if (_loading) {
      return const AppLoadingState(message: '正在准备网页预览');
    }
    if (_errorMessage != null) {
      return AppEmptyState(
        icon: AppIcons.globe,
        title: '无法打开网页预览',
        description: _errorMessage!,
        actionLabel: '重试',
        onAction: () => unawaited(_boot()),
      );
    }
    if (widget.showSource) {
      final String src = _sourceText ?? '';
      return Container(
        color: tokens.surfaceSunken,
        padding: const EdgeInsets.all(AppSpacing.pageMargin),
        child: SingleChildScrollView(
          child: SelectableText.rich(
            buildHighlightedCodeSpan(
              src,
              tokens: tokens,
              baseStyle: PartnerTypography.monoLabel(tokens.textPrimary),
              language: widget.isSvg ? 'xml' : 'html',
            ),
          ),
        ),
      );
    }
    final Uri? url = _entryUrl;
    if (url == null) return const SizedBox.shrink();

    return Stack(
      children: <Widget>[
        WebViewGuard(
          viewKeyPrefix: 'dshp-web-${widget.isSvg}',
          pageServer: _server,
          initialUrlRequest: widget.isSvg
              ? null
              : URLRequest(url: WebUri(url.toString())),
          initialData: widget.isSvg
              ? InAppWebViewInitialData(
                  data: buildSvgPreviewHtml(url, backdrop: widget.svgBackdrop),
                  baseUrl: WebUri(url.toString()),
                )
              : null,
          settings: buildGuardedWebViewSettings(
            javaScriptEnabled: true,
            supportZoom: true,
            transparentBackground: widget.isSvg,
            mediaPlaybackRequiresUserGesture: false,
          ),
          onWebViewCreated: (InAppWebViewController c) => _controller = c,
          shouldOverrideUrlLoading: (
            InAppWebViewController _,
            NavigationAction action,
          ) => _decideNavigation(action),
          onProgressChanged: (InAppWebViewController _, int value) {
            if (mounted && _progress != value) {
              setState(() => _progress = value);
            }
          },
          webViewBuilder: widget.webViewBuilderForTesting,
        ),
        if (_progress > 0 && _progress < 100)
          LinearProgressIndicator(
            value: _progress / 100,
            minHeight: 2,
            color: tokens.primary,
          ),
      ],
    );
  }
}

/// 从本地文件或远程会话读取 Mermaid 源码并显示图表。
class RemoteMermaidLoader extends StatefulWidget {
  const RemoteMermaidLoader({
    super.key,
    required this.client,
    required this.sessionId,
    required this.path,
    this.initialLocalFile,
  });

  final RemoteFilePreviewClient client;
  final String sessionId;
  final String path;
  final File? initialLocalFile;

  @override
  State<RemoteMermaidLoader> createState() => _RemoteMermaidLoaderState();
}

class _RemoteMermaidLoaderState extends State<RemoteMermaidLoader> {
  String? _source;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final Uint8List bytes = widget.initialLocalFile != null
          ? await widget.initialLocalFile!.readAsBytes()
          : await widget.client.readWholeBytes(
              widget.sessionId,
              widget.path,
              maxBytes: 512 * 1024,
            );
      if (!mounted) return;
      setState(() => _source = String.fromCharCodes(bytes));
    } on Object catch (error) {
      if (!mounted) return;
      setState(
        () => _error = describeRemotePreviewError(
          error,
          fallback: '图表源码读取失败，请稍后重试。',
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Center(
        child: AppEmptyState(
          icon: AppIcons.barChart,
          title: '图表加载失败',
          description: _error!,
          primaryActionLabel: '重新加载',
          onPrimaryAction: _load,
        ),
      );
    }
    if (_source == null) {
      return const AppLoadingState(message: '正在读取图表');
    }
    return MermaidPreviewPage(source: _source!, title: '图表预览');
  }
}

/// 全屏 Mermaid 图表渲染预览页（支持双指缩放与无网/语法异常降级提示，零 JS 桥）。
class MermaidPreviewPage extends StatefulWidget {
  const MermaidPreviewPage({
    super.key,
    required this.source,
    this.title = '图表预览',
  });

  final String source;
  final String title;

  @override
  State<MermaidPreviewPage> createState() => _MermaidPreviewPageState();
}

class _MermaidPreviewPageState extends State<MermaidPreviewPage> {
  static final Set<String> _kAllowedMermaidOrigins = kMermaidScriptUrls
      .map((String url) => Uri.parse(url).origin)
      .toSet();

  bool _ready = false;
  bool _showSource = false;
  String? _problem;

  void _onConsoleSignal(String message) {
    if (!message.startsWith('DSHP_MERMAID:')) return;
    final String tag = message.substring('DSHP_MERMAID:'.length).trim();
    if (!mounted) return;
    setState(() {
      if (tag == 'ok') {
        _ready = true;
        _problem = null;
      } else if (tag == 'syntax') {
        _ready = true;
        _problem = '图表语法存在问题，无法完成渲染，可切换查看源码。';
      } else if (tag == 'offline') {
        _ready = true;
        _problem = '当前无法加载图表渲染组件，请检查网络或切换查看源码。';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool dark = context.isDarkMode;
    return Scaffold(
      backgroundColor: tokens.surfaceBase,
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: widget.title,
            leading: Navigator.canPop(context)
                ? AppTopBarButton.back(context, liftSurface: true)
                : null,
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: _showSource ? AppIcons.barChart : AppIcons.code,
                label: _showSource ? '切换为图表效果' : '查看图表源码',
                onTap: () => setState(() => _showSource = !_showSource),
              ),
            ],
          ),
          Expanded(
            child: _showSource
                ? Container(
                    color: tokens.surfaceSunken,
                    padding: const EdgeInsets.all(AppSpacing.pageMargin),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        widget.source,
                        style: PartnerTypography.monoLabel(tokens.textPrimary),
                      ),
                    ),
                  )
                : Stack(
                    children: <Widget>[
                      WebViewGuard(
                        viewKeyPrefix: 'dshp-mermaid',
                        allowedExternalOrigins: _kAllowedMermaidOrigins,
                        recoveryTitle: '图表渲染进程已回收',
                        recoveryDescription: '点一下重新加载即可恢复图表显示。',
                        onRecovered: () => setState(() => _ready = false),
                        initialData: InAppWebViewInitialData(
                          data: buildMermaidPreviewHtml(
                            widget.source,
                            dark: dark,
                            background: tokens.surfaceBase,
                            foreground: tokens.textPrimary,
                          ),
                        ),
                        settings: buildGuardedWebViewSettings(
                          javaScriptEnabled: true,
                          supportZoom: true,
                        ),
                        shouldOverrideUrlLoading:
                            (
                              InAppWebViewController _,
                              NavigationAction action,
                            ) async {
                              final String u =
                                  action.request.url?.toString() ?? '';
                              if (u == 'about:blank' || u.startsWith('data:')) {
                                return NavigationActionPolicy.ALLOW;
                              }
                              return NavigationActionPolicy.CANCEL;
                            },
                        onConsoleMessage: (
                          InAppWebViewController _,
                          ConsoleMessage msg,
                        ) => _onConsoleSignal(msg.message),
                      ),
                      if (!_ready)
                        const Center(child: CircularProgressIndicator()),
                      if (_problem != null)
                        Positioned(
                          left: AppSpacing.pageMargin,
                          right: AppSpacing.pageMargin,
                          bottom: AppSpacing.lg,
                          child: Material(
                            color: tokens.surfaceCard,
                            borderRadius: BorderRadius.circular(
                              PaletteShape.of(context).radiusMd,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(AppSpacing.md),
                              child: Text(
                                _problem!,
                                style: TextStyle(
                                  fontSize: PartnerTypography.bodySmall,
                                  color: tokens.textSecondary,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
