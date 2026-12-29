import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../business/file_library_item.dart';
import '../core/logging/app_logger.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_radius.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';
import '../services/file_library/file_storage_service.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/on_demand_html_view.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 资料库 html 条目的**按需渲染视图**（契约 `09` §9.6.2 后备路径；W6-2C）。
///
/// ## 为什么必须做这一屏
///
/// `OnDemandHtmlView` 迁进本工程后唯一的消费者是探针页
/// `lib/app/on_demand_view_probe.dart`——那是给 E6–E11 取证用的开发台入口，
/// **不是产品路径**：用户在 release 包里点不到它。于是「按需视图能渲染」
/// 这件事在产品面上一次也没发生过，E6/E7 的证据只能停在「代码级 + 探针」。
///
/// 这一屏把容器接到真实数据源上：资料库里 `file_type = html` 的条目，
/// 热层原件就是模型（或用户）产出的自包含 HTML，读出来即可渲染。
///
/// ## 守卫顺序（**不可调换**）
///
/// | # | 条件 | 给用户的原因 |
/// |---|---|---|
/// | 1 | `file_type != 'html'` | 这条不是网页，无法按需渲染 |
/// | 2 | `isCold` | 原件已归档到冷层，无法读取 |
/// | 3 | `originalFileUri` 为空 | 没有原件路径 |
/// | 4 | 读原件失败 | 原件读不出来（错误码 read-failed） |
/// | 5 | 原件不是 UTF-8 | 原件不是 UTF-8 文本（错误码 decode-failed） |
/// | 6 | 超过 2 MiB | 视图过大（>2MB），不渲染 |
///
/// 顺序本身就是判据：一条**冷层的非 html 条目**该说「这不是网页」而不是
/// 「原件在冷层」——前者是入口条件，后者是读取条件。
///
/// ## 只读边界（E10）
///
/// 容器里的「存入资料库」按钮传 `onSave: null`（按钮在、禁用），与探针同口径：
/// 真实管线是 `file_library`（契约 §9.6.2 第 5 条），它要求走写链的提案与确认，
/// 不是 WebView 自己写库。**本波不接那条管线**，也不给一个点了没反应的按钮。
class OnDemandViewPage extends StatefulWidget {
  const OnDemandViewPage({
    super.key,
    required this.item,
    required this.storage,
  });

  /// 资料库条目（`fileType` / `isCold` / `originalFileUri` 是守卫的输入）。
  final FileLibraryItem item;

  /// 热层文件存储（读原件字节）。
  final FileStorageService storage;

  /// 渲染上限：**2 MiB**。
  ///
  /// 为什么是字节而不是字符：读进来的是文件字节，UTF-8 下一个汉字占 3 字节，
  /// 用字符数判断会让「看起来不长」的网页真的把 WebView 撑死。
  static const int maxHtmlBytes = 2 * 1024 * 1024;

  @override
  State<OnDemandViewPage> createState() => _OnDemandViewPageState();
}

/// 一次读取的结局：要么有可渲染的 HTML，要么有一条能对用户说的原因。
class _ViewSource {
  const _ViewSource.ready(String this.html) : reason = null;

  const _ViewSource.blocked(String this.reason) : html = null;

  final String? html;
  final String? reason;

  bool get isReady => html != null;
}

class _OnDemandViewPageState extends State<OnDemandViewPage> {
  _ViewSource? _source;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 按上表的顺序逐条判。**任何一条不成立就停在那里**，不继续往下读。
  Future<void> _load() async {
    final FileLibraryItem item = widget.item;

    if (item.fileType != 'html') {
      _block('这条不是网页，无法按需渲染');
      return;
    }
    if (item.isCold) {
      _block('原件已归档，无法读取');
      return;
    }
    final String uri = item.originalFileUri.trim();
    if (uri.isEmpty) {
      _block('没有原件路径');
      return;
    }

    Uint8List bytes;
    try {
      bytes = await widget.storage.readHotFile(uri);
    } catch (error) {
      // 不把异常文本给用户（`AGENTS` §9）：里面常带完整路径。
      AppLogger.instance.w(
        '[OnDemandView] read failed type=${error.runtimeType}',
        tag: LogTag.ui,
      );
      _block('原件读不出来（错误码 read-failed）');
      return;
    }

    String html;
    try {
      html = utf8.decode(bytes);
    } on FormatException {
      _block('原件不是 UTF-8 文本（错误码 decode-failed）');
      return;
    }

    if (bytes.length > OnDemandViewPage.maxHtmlBytes) {
      _block('视图过大（>2MB），不渲染');
      return;
    }

    if (!mounted) return;
    setState(() => _source = _ViewSource.ready(html));
  }

  void _block(String reason) {
    if (!mounted) return;
    setState(() => _source = _ViewSource.blocked(reason));
  }

  @override
  Widget build(BuildContext context) {
    final _ViewSource? source = _source;
    return Scaffold(
      // 页面级稳定键（**不进 `AutomationKeys`**：那是五个互动类型的闭集，
      // 见 D11；这里用页面内 `ValueKey` 供自动化定位）。
      key: const ValueKey<String>('library.detail.onDemandViewPage'),
      body: Column(
        children: <Widget>[
          AppTopBar(
            // 标题给两行、折行优先于省略（契约 §8.12f.3）。`AppTopBar` 的
            // `title` 固定单行省略，所以走 `titleWidget` 在用法层解决。
            titleWidget: Text(
              widget.item.title,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: context.textTheme.titleMedium?.copyWith(
                fontSize: PartnerTypography.titleLarge,
                color: context.tokenColors.textPrimary,
              ),
            ),
            leading: AppTopBarButton.back(context, liftSurface: true),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.copy,
                label: '复制正文',
                onTap: () => _copyBody(context),
              ),
            ],
          ),
          Expanded(
            child: source == null
                ? const Center(child: CircularProgressIndicator())
                : source.isReady
                ? _buildHtml(context, source.html!)
                : _buildBlocked(source.reason!),
          ),
        ],
      ),
    );
  }

  Widget _buildHtml(BuildContext context, String html) {
    return ListView(
      padding: const EdgeInsets.all(AppSpacing.lg),
      children: <Widget>[
        OnDemandHtmlView(
          // 标题已经在顶栏显示，内嵌视图头不再重复一遍（契约 §8.12f.3）；
          // 头里的三个按钮照旧留在视图上沿。
          title: '',
          html: html,
          onExpand: () => _openFullScreen(context, html),
          onClose: () => Navigator.of(context).maybePop(),
          // E10：**视图内不写库**。「存入资料库」走 `file_library` 管线
          // （契约 §9.6.2 第 5 条），本波不接 → 传 null，按钮显示但禁用，
          // 与探针同口径。给一个点了没反应的按钮比没有更糟。
          onSave: null,
        ),
      ],
    );
  }

  /// 读完却渲染不了时，说清楚「为什么」以及「还能做什么」。
  ///
  /// **不给「降级为纯文本」这类替代**：契约 §0.4 的纪律是「权限/条件是前提，
  /// 不是降级路径」。原件读不出来就如实说读不出来。
  Widget _buildBlocked(String reason) {
    final ThemeData theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(AppSpacing.lg),
      children: <Widget>[
        Text('无法按需渲染', style: theme.textTheme.titleMedium),
        const SizedBox(height: AppSpacing.sm),
        Container(
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: smoothDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            radius: AppRadius.panel,
          ),
          child: Text(reason, style: theme.textTheme.bodyMedium),
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          '视图只是「看」，不影响这条资料本身：条目、抽取文本与原件都还在资料库里。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Future<void> _copyBody(
    BuildContext context, {
    String? htmlOverride,
  }) async {
    final String fallbackText = widget.item.extractedText.trim().isNotEmpty
        ? widget.item.extractedText
        : widget.item.summary.trim();
    final String content = (htmlOverride ?? _source?.html ?? fallbackText)
        .trim();
    if (content.isEmpty) {
      AppToast.show(
        context,
        message: '暂无可复制的正文内容',
        type: ToastType.warning,
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: content));
    if (!context.mounted) return;
    AppToast.show(
      context,
      message: '已复制正文',
      type: ToastType.success,
    );
  }

  /// 全屏形态：直接用底层容器，绕过 `OnDemandHtmlView` 的 420 高度上限。
  void _openFullScreen(BuildContext context, String html) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext ctx) => Scaffold(
          body: Column(
            children: <Widget>[
              AppTopBar(
                title: widget.item.title,
                leading: AppTopBarButton.back(
                  ctx,
                  liftSurface: true,
                  onPressed: () => Navigator.of(ctx).maybePop(),
                ),
                liftMenuSurface: true,
                menuItems: <AppOverflowMenuItem>[
                  AppOverflowMenuItem(
                    icon: AppIcons.copy,
                    label: '复制正文',
                    onTap: () => _copyBody(ctx, htmlOverride: html),
                  ),
                ],
              ),
              Expanded(
                child: SafeArea(
                  top: false,
                  child: OnDemandHtmlWebView(html: html),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
