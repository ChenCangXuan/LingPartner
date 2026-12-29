import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/logging/app_logger.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../devtest/automation_keys.dart';
import '../../skills/on_demand_view_security.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 按需视图容器（契约 `09` §9.6.2 后备路径）。
///
/// 模型通过 `render_view` 工具产出**自包含 HTML**（内联 CSS/JS/SVG），这里用
/// `initialData` 渲染，不启本地 HTTP server、不引新依赖。
///
/// **安全设置是新代码，不是先例的既有能力**（既有两处先例均。无任何拦截）：
/// - 实例显式关闭 `allowFileAccess` / `allowContentAccess` /
///   `allowUniversalAccessFromFileURL`（插件默认均为 true）
/// - 网络拦截用 `shouldInterceptRequest` 拒绝一切非 inline 子资源；
///   `shouldOverrideUrlLoading` 只拦主框架导航，拦不住 `<img src=http://…>`、
///   `fetch()`、XHR
/// - `baseUrl` 传 null；JS 保持开启（视图交互需要），但不注册任何
///   `JavaScriptHandler`——DOM 之外无通道。
///
/// **判据与容器只有一份实现**（W6-2C，审核报告 M9）：四条开关与
/// `baseUrl` / JS 开关 / JS Handler 数量**全部引用**
/// `lib/skills/on_demand_view_security.dart` 的 [WebViewSecuritySwitches]，
/// 本文件不再手写第二份字面量。此前那批常量是「有判据没消费方」，而容器里
/// 抄了一遍——两份实现必然漂移（改了一边、另一边静默失效）。
///
/// **自动化边界（§4.4）**：WebView 内部 DOM 对 UI Automator/marionette 不可见，
/// 这是随本包提交的规则修订所豁免的内容级部分；补偿是容器级三件套——展开/
/// 关闭/保存按钮带 `Semantics(label:)`、本类登记进 `_interactiveWidgetTypes`、
/// 按钮使用 `AutomationKeys` 稳定键。视图内容正确性用截图验收。
class OnDemandHtmlView extends StatelessWidget {
  /// 自包含 HTML 原文。
  final String html;

  /// 视图标题（工具入参给出的简短说明）。
  final String title;

  /// 展开到全屏（容器被裁切时用户可点开）。
  final VoidCallback? onExpand;

  /// 关闭该视图块。
  final VoidCallback? onClose;

  /// 显式存入资料库（走 file_library 现成 html 管线）。
  final VoidCallback? onSave;

  const OnDemandHtmlView({
    super.key,
    required this.html,
    required this.title,
    this.onExpand,
    this.onClose,
    this.onSave,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: '按需视图：$title',
      container: true,
      // **直接赋值，不要再包一层 `ValueKey(...)`**：
      // 本工程的 `AutomationKeys.onDemandView` 本身已经是
      // `ValueKey<String>`，再包一层会得到 `ValueKey<ValueKey<String>>`，
      // 而 `find.byKey(AutomationKeys.onDemandView)` 按值相等匹配，
      // 外层多包的那层匹配不到——容器根键静默失效（E8 三件套的根键）。
      // 实测：本工程此前有 17 处这种错误写法（与 34 处正确写法混用）。
      key: AutomationKeys.onDemandView,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          OnDemandHtmlViewHeader(
            title: title,
            onExpand: onExpand,
            onSave: onSave,
            onClose: onClose,
          ),
          // 渲染容器对超高内容有上限（§4.2），可点开全屏。
          //
          // **高度按内容自适应**（2026-11-06 视觉验收 C4-①）：此前是
          // `ConstrainedBox(maxHeight: 420)` 包着 WebView，而 WebView 在
          // 纵向无界约束下会**吃掉全部上限**——内容只有 100dp 时容器仍是
          // 420dp，屏上量到 318.1dp 纯白。现在由 `OnDemandHtmlWebView`
          // 上报内容高度，这里取 `min(内容高度, 420)`：
          //   - 上限保留（契约要求「超高内容有上限」），
          //   - 内容不足时容器就只占内容那么高。
          // 内容高度还没测出来时（第一帧）先用上限，避免「0 高 → 撑开」
          // 造成一次可见跳动。
          OnDemandHtmlViewSizedBody(
            html: html,
            maxHeight: OnDemandHtmlView.maxContentHeight,
          ),
        ],
      ),
    );
  }

  /// 容器内容区的最大高度（dp）。契约为「超高内容有上限」，数值沿用 420。
  static const double maxContentHeight = 420;
}

/// 把 `evaluateJavascript` 的返回值解析成高度（dp）。
///
/// ## 为什么需要这个函数而不直接 `as double`
///
/// 同一个 JS 表达式 `document.body.getBoundingClientRect().height` 在不同
/// 平台层上回来的**动态类型不一样**：
///
/// - Android：原生侧把结果当 JSON 串回传，插件 `json.decode` 后是 `double`
///   （`123.0`）或 `int`（整数时）；
/// - 有些平台/实现直接把结果包成**字符串**（`"123.0"`），或返回 `"null"`；
/// - 求值遇到异常时有的实现给 `null`，有的给空串。
///
/// 因此一律走「先认 `num`，再 `num.tryParse` 兜底字符串」，解析不出来返回
/// null（调用方据此退回旧 API / 上限 420）。**不要**写成 `raw as double`：
/// 那会在 `int` 与字符串两种情况下抛类型错误，而错误会被坐实的兜底吞掉，
/// 表现为「改了跟没改一样」——正是本卡要避免的那种静默失败。
///
/// 非有限值（`NaN` / `Infinity`）与 ≤0 的值按「解析不出来」处理：它们只会把
/// 容器高度算成非法值（0 高会让内容完全看不见），交给兜底路径。
double? parseJavascriptNumericHeight(Object? raw) {
  final double? value = switch (raw) {
    null => null,
    final num n => n.toDouble(),
    final String s => num.tryParse(s.trim())?.toDouble(),
    _ => null,
  };
  if (value == null || !value.isFinite || value <= 0) return null;
  return value;
}

/// 内容区高度解析器：拿到 WebView 控制器，返回内容高度（dp）。
///
/// 生产实现在 [OnDemandHtmlWebView] 的 `_defaultHeightResolver`：先读
/// `document.body.getBoundingClientRect().height`（内容高度），拿不到再退回
/// `controller.getContentHeight()`（文档高度）。可注入是为了单测能在
/// 没有原生 WebView 的情况下断言「高度 = min(内容, 420)」这条判据本身。
typedef OnDemandContentHeightResolver =
    Future<double?> Function(InAppWebViewController controller);

/// 按内容高度自适应的容器内容区（C4-① 的修复点）。
///
/// ## 它修的是什么
///
/// 旧实现把 `OnDemandHtmlWebView` 直接塞进 `ConstrainedBox(maxHeight: 420)`。
/// WebView 在纵向无界约束下会**占满上限**（它没有内在高度），于是内容只画到
/// y=670 时容器仍然高 420dp —— 屏上是一块 318dp 的纯白，而且容器白 (255)
/// 与页面底 (248) 只差 7 级，用户看不出「框」在哪。
///
/// ## 现在的形态
///
/// - 上限**保留**（契约要求「超高内容有上限」）：`ConstrainedBox(maxHeight: 420)`；
/// - 下限由内容撑开：测到内容高度后 `SizedBox(height: min(内容, 420))`；
/// - 还没测出来时（第一帧 / 测高失败）退回 `maxHeight`，不做「0 高再撑开」
///   的可见跳动；
/// - 加 1px 描边 + 卡片底色，让框在不满一屏时也看得见（判读 C4-① 的第三建议）。
class OnDemandHtmlViewSizedBody extends StatefulWidget {
  const OnDemandHtmlViewSizedBody({
    super.key,
    required this.html,
    required this.maxHeight,
    this.heightResolver,
    this.initialContentHeight,
    this.errorBuilder,
  });

  final String html;

  /// 高度上限（dp）。
  final double maxHeight;

  /// 测高方式（默认读 WebView 的内容高度）。
  final OnDemandContentHeightResolver? heightResolver;

  /// 首帧之前就已知道的内容高度（dp）。
  ///
  /// 两个真实用途：
  /// 1. 同一个视图被**重新展示**时（切换条目再切回），高度已知，不必再等
  ///    一次 WebView 加载——那一次等待会造成「先按上限画、再收缩」的跳动；
  /// 2. widget 测试：断言「高度 = min(内容, 420)」这条布局判据本身
  ///    （真 WebView 在测试里没有原生控制器，`getContentHeight` 取不到）。
  final double? initialContentHeight;

  final ImageErrorWidgetBuilder? errorBuilder;

  @override
  State<OnDemandHtmlViewSizedBody> createState() =>
      _OnDemandHtmlViewSizedBodyState();
}

class _OnDemandHtmlViewSizedBodyState extends State<OnDemandHtmlViewSizedBody> {
  /// 已测到的内容高度（dp）。null = 还没测出来。
  double? _contentHeight;

  @override
  void initState() {
    super.initState();
    _contentHeight = widget.initialContentHeight;
  }

  @override
  void didUpdateWidget(covariant OnDemandHtmlViewSizedBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialContentHeight != oldWidget.initialContentHeight &&
        widget.initialContentHeight != null) {
      _contentHeight = widget.initialContentHeight;
    }
  }

  void _onMeasured(double? height) {
    if (!mounted || height == null || height <= 0) return;
    if (_contentHeight != null && (_contentHeight! - height).abs() < 1) return;
    setState(() => _contentHeight = height);
  }

  @override
  Widget build(BuildContext context) {
    final double resolved = _contentHeight == null
        ? widget.maxHeight
        : _contentHeight!.clamp(1.0, widget.maxHeight);
    final PartnerTokenColors tokens = context.tokenColors;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: Container(
        // **可见边界**：容器白与页面底只差 7 级，不描边等于「没有框」。
        decoration: smoothDecoration(
          color: tokens.surfaceCard,
          radius: AppRadius.md,
          borderColor: tokens.dividerLine,
        ),
        child: ClipSmoothRect(
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: SizedBox(
            height: resolved,
            child: OnDemandHtmlWebView(
              html: widget.html,
              heightResolver: widget.heightResolver,
              onContentHeight: _onMeasured,
            ),
          ),
        ),
      ),
    );
  }
}
class OnDemandHtmlViewHeader extends StatelessWidget {
  final String title;
  final VoidCallback? onExpand;
  final VoidCallback? onSave;
  final VoidCallback? onClose;

  const OnDemandHtmlViewHeader({
    super.key,
    required this.title,
    this.onExpand,
    this.onSave,
    this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        // 标题为空时（调用方已在顶栏显示标题）不再占一行文字，
        // 只留右侧按钮；同屏不出现第二次标题（契约 §8.12f.3）。
        if (title.isNotEmpty)
          Expanded(
            child: Text(
              title,
              style: context.textTheme.titleSmall,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          )
        else
          // 没有标题时按钮靠右，不贴着视图左缘。
          const Spacer(),
        _ActionIcon(
          icon: AppIcons.maximize,
          label: '全屏查看视图',
          automationKey: AutomationKeys.onDemandViewExpand,
          onPressed: onExpand,
        ),
        _ActionIcon(
          icon: AppIcons.bookmarkAdd,
          label: '存入资料库',
          automationKey: AutomationKeys.onDemandViewSave,
          onPressed: onSave,
        ),
        _ActionIcon(
          icon: AppIcons.close,
          label: '关闭视图',
          automationKey: AutomationKeys.onDemandViewClose,
          onPressed: onClose,
        ),
      ],
    );
  }
}

class _ActionIcon extends StatelessWidget {
  final IconData icon;
  final String label;

  /// 稳定自动化键（契约 `09` §9.6.2 第 3 条；E8）。
  ///
  /// **类型是 `ValueKey<String>` 而不是裸 `String`**：本工程的
  /// `AutomationKeys` 一律是 `ValueKey<String>`（见
  /// `lib/devtest/automation_keys.dart`），直接赋值给 `key:` 即可。
  /// 旧工程的那四个常量是裸 String，迁移时按本工程口径改类型。
  final ValueKey<String> automationKey;
  final VoidCallback? onPressed;

  const _ActionIcon({
    required this.icon,
    required this.label,
    required this.automationKey,
    this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: label,
      button: true,
      key: automationKey,
      child: IconButton(
        icon: Icon(icon, size: AppIconSize.md),
        tooltip: label,
        onPressed: onPressed,
      ),
    );
  }
}

/// 判断子资源协议是否属于「inline 白名单」（契约 §4.1）。
///
/// 白名单只有无来源协议：空 scheme（initialData/about:blank）、`about`、
/// `data`、`blob`。`http`/`https`/`file`/`content`/`ws` 一律不在其中——
/// 这正是 `shouldInterceptRequest` 要拦的对象（`shouldOverrideUrlLoading`
/// 只拦主框架导航，拦不住 `<img src=http://…>`、`fetch()`、XHR）。
bool isInlineSubresourceScheme(String scheme) {
  final s = scheme.toLowerCase();
  return s.isEmpty || s == 'about' || s == 'data' || s == 'blob';
}

/// `WebViewSecuritySwitches.baseUrl`（契约要求 `null`）→ `WebUri?`。
///
/// 为什么要有这个转换函数而不是直接写 `baseUrl: null`：直接写就是**第二份
/// 字面量**——把常量改成非 null 时，容器仍然静默传 null，「判据说 null、
/// 实现也是 null」这件事就失去了可检查性。这里让容器**只读常量**：
/// 常量是 null 就传 null，将来有人放开常量，容器会跟着变（并在 diff 里可见）。
WebUri? _secureBaseUrl() {
  final String? raw = WebViewSecuritySwitches.baseUrl;
  return raw == null ? null : WebUri(raw);
}

/// 裸 WebView 渲染（无网络、无文件系统、无 JS bridge）。
class OnDemandHtmlWebView extends StatefulWidget {
  final String html;

  /// 内容高度测量方式（默认先量 body 边界高度，失败退回 `getContentHeight`）。
  ///
  /// 可注入是**判据要求**：widget 测试里没有原生 WebView，若不注入就永远
  /// 只能断言「容器有 420 上限」，无法断言「内容不足时容器 == 内容高度」
  /// （C4-① 的核心判据）。
  final OnDemandContentHeightResolver? heightResolver;

  /// 内容高度测出来时回调（dp）。null 表示测不出来（那时容器退回上限）。
  final ValueChanged<double?>? onContentHeight;

  const OnDemandHtmlWebView({
    super.key,
    required this.html,
    this.heightResolver,
    this.onContentHeight,
  });

  @override
  State<OnDemandHtmlWebView> createState() => _OnDemandHtmlWebViewState();
}

class _OnDemandHtmlWebViewState extends State<OnDemandHtmlWebView> {
  /// 拒绝计数（诊断用；只记计数，不记 URL——URL 可能含用户内容）。
  int _blockedRequests = 0;

  /// 内容高度（CSS px → dp）的默认口径。
  ///
  /// ## 为什么「CSS px 直接当 dp」而不是除以 `devicePixelRatio`
  ///
  /// `WebView.getContentHeight()` 返回的是**CSS px**，而 CSS px 与 dp 的换算
  /// 取决于**布局视口宽度**：`loadWithOverviewMode` 打开时，页面被缩放到
  /// 铺满 WebView 宽度，于是
  ///
  /// ```
  /// 渲染高度(device px) = cssHeight × (viewWidthDevicePx ÷ layoutWidthCssPx)
  /// ```
  ///
  /// 本工程的视图按契约 `09` §9.6.2 第 4 条生成（竖屏单列、`vw`/相对单位），
  /// 布局视口就是 device-width，即 `layoutWidthCssPx = viewWidthDevicePx ÷ dpr`，
  /// 代入得 `渲染高度 = cssHeight × dpr`，折成 dp 恰好是 `cssHeight`。
  /// **再除一次 dpr 会低估 2.6 倍**，容器装不下内容 → 裁切。
  ///
  /// 反过来，缺少 viewport meta 的页面会按 Android 默认的 980 CSS px 布局，
  /// 那时按 cssPx 当 dp 会**高估**——高估只会把空白留回来（并被 420 上限夹住），
  /// 不会裁切内容。两害相权，取高估这一侧。
  ///
  /// **未验证（证据债）**：`getContentHeight` 的两种口径（CSS px / 缩放后的
  /// device px）只在真机/模拟器上能量清，本波不占模拟器，所以这条兜底路径只
  /// 保证「不会因为低估而裁掉内容」。它现在只在前一条（body 高度）失败时才
  /// 生效，量错对象的那个坑不再由它承担。
  ///
  /// ## 取值顺序（W0-4 / R5）
  ///
  /// 1. **先量 body 的边界高度**：`document.body.getBoundingClientRect().height`。
  ///    这是「内容实际占多高」，与内容同生共死；
  /// 2. body 量不出来（null / ≤0 / 抛错）再退回旧 API `getContentHeight()`；
  /// 3. 两者都拿不到 → null → 容器退回 [OnDemandHtmlView.maxContentHeight]。
  ///
  /// **为什么不再以 `getContentHeight()` 为首选**（R5 的根因）：它返回的是
  /// **文档高度**，而样例 HTML 的 `body` 被 WebView 视口撑满（`html,body
  /// {height:100%}` 一类写法），于是文档高度 ≈ 视口高度 420 → 上游那条
  /// `min(内容, 420)` 等于恒等，屏上留 316.6dp 连续纯白。**根因是量错了
  /// 对象（文档 vs 内容），不是单位换算**，所以这里不引入「除以
  /// devicePixelRatio」。
  ///
  /// `evaluateJavascript` 只是**单向**读一个数值：它不需要、也没有注册
  /// 任何 JS 桥（E6 判据是「不注册 handler」，本改动不违反 E6）。
  ///
  /// 注：`evaluateJavascript` 是**单向求值**，与注册双向 handler
  /// （`add` + `JavaScriptHandler` 那套）是两件事——本类一个 handler 都不注册。
  Future<double?> _defaultHeightResolver(
    InAppWebViewController controller,
  ) async {
    final double? bodyHeight = await _measureBodyHeight(controller);
    if (bodyHeight != null && bodyHeight > 0) return bodyHeight;
    try {
      final int? cssPx = await controller.getContentHeight();
      if (cssPx == null || cssPx <= 0) return null;
      return cssPx.toDouble();
    } catch (_) {
      // 测不出来不是错误：容器退回上限（超高内容仍被夹住，不会撑破页面）。
      return null;
    }
  }

  /// 用一行 JS 读 body 的排版高度（CSS px == dp，理由见上）。
  Future<double?> _measureBodyHeight(
    InAppWebViewController controller,
  ) async {
    try {
      final Object? raw = await controller.evaluateJavascript(
        source: 'document.body.getBoundingClientRect().height',
      );
      return parseJavascriptNumericHeight(raw);
    } catch (_) {
      // 求值失败不是错误：交给 `getContentHeight()` 兜底。
      return null;
    }
  }

  void _reportHeight(InAppWebViewController controller) {
    final ValueChanged<double?>? report = widget.onContentHeight;
    if (report == null) return;
    final OnDemandContentHeightResolver resolver =
        widget.heightResolver ?? _defaultHeightResolver;
    unawaited(
      resolver(controller).then(report).catchError((Object _) => report(null)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return InAppWebView(
      // baseUrl 取自 `WebViewSecuritySwitches.baseUrl`（契约要求 null）：
      // 视图无来源，无法据此访问本地或远程资源。
      initialData: InAppWebViewInitialData(
        data: widget.html,
        mimeType: 'text/html',
        encoding: 'utf-8',
        baseUrl: _secureBaseUrl(),
      ),
      initialSettings: InAppWebViewSettings(
        // **四条 `allow*`/`baseUrl` 开关全部引用 `WebViewSecuritySwitches`**
        // （契约 `09` §9.6.2 第 1 条；E6）。常量是 static const、不可配，
        // 改成 true 会在 diff 里一眼可见——本文件不再维护第二份字面量。
        allowFileAccess: WebViewSecuritySwitches.allowFileAccess,
        allowContentAccess: WebViewSecuritySwitches.allowContentAccess,
        allowUniversalAccessFromFileURLs:
            WebViewSecuritySwitches.allowUniversalAccessFromFileURLs,
        // 第五条是同族开关，契约四条未列它；插件在部分版本默认 true，
        // **漏关等于给 `file://` 页面一条读同源文件的路径**，故仍然显式关闭。
        allowFileAccessFromFileURLs: false,
        // JS 开启（视图交互需要）；DOM 之外无通道：不注册 JavaScriptHandler。
        // 注意：`evaluateJavascript` 是**单向求值**，不需要注册 handler，
        // 与「不注册 handler」的判据不冲突（W0-4 的取值方式依赖这一条）。
        javaScriptEnabled: WebViewSecuritySwitches.javaScriptEnabled,
        // 禁止视图触发系统下载/外部应用跳转。
        supportMultipleWindows: false,
        useShouldOverrideUrlLoading: true,
      ),
      shouldOverrideUrlLoading: (controller, action) async {
        // 主框架导航一律取消：视图只允许 initialData 这一次加载。
        return NavigationActionPolicy.CANCEL;
      },
      onLoadStop: (InAppWebViewController controller, WebUri? url) async {
        // **必须等 `onLoadStop` 才量**：首帧之前读到的内容是 0（或上一次的旧值），
        // 量早了容器会先塌成 1dp 再弹回上限。
        // 再让出一帧：`onLoadStop` 时排版可能还没提交，Android 上实测早读
        // 会拿到「少一行」的高度。
        await Future<void>.delayed(const Duration(milliseconds: 16));
        if (!mounted) return;
        _reportHeight(controller);
      },
      shouldInterceptRequest: (controller, request) async {
        final url = request.url;
        // 只允许 initialData / about:blank / data: 这类无来源请求通过；
        // 任何 http(s)/file/content 子资源（img/fetch/XHR/script）都拒绝。
        final scheme = url.scheme.toLowerCase();
        final isInline = isInlineSubresourceScheme(scheme);
        if (!isInline) {
          _blockedRequests++;
          if (_blockedRequests <= 3) {
            // 只记计数与协议名，不记完整 URL（可能含用户内容）。
            AppLogger.instance.w(
              '[OnDemandView] blocked non-inline subresource '
              'scheme=$scheme count=$_blockedRequests',
              tag: LogTag.ui,
            );
          }
          return WebResourceResponse(
            contentType: 'text/plain',
            data: Uint8List(0),
          );
        }
        return null;
      },
    );
  }
}
