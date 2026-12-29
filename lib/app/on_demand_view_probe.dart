import 'package:flutter/material.dart';

import '../core/theme/app_spacing.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/on_demand_html_view.dart';

/// 按需视图容器的设备可验证面（契约 `09` §9.6.2；验收 E6–E11）。
///
/// ## 为什么需要这个入口
///
/// `on_demand_html_view.dart` 迁进来之后**零消费者**——`grep` 在
/// `lib/widgets/common/` 之外零命中。零消费者的组件有两个风险：
/// 1. 它可能根本渲染不出来（`InAppWebView` + `initialData` + `baseUrl: null`
///    这套组合在 inappwebview 6.x 上没被真跑过）
/// 2. 安全配置可能写对了但**生效方式与预期不同**（比如子资源拦截真的拦住了吗）
///
/// 代码级复核看不出这两件事，只有设备上真渲染一次才知道。
///
/// 所以本入口挂一段**真实形态的 HTML**（变更可视化样张：两棵树 + 变更标记），
/// 点开就能看到容器是否工作。它不是产品功能，是 E6/E7 的可验证面。
///
/// ## 样张 HTML 的三个用途
///
/// 1. **验证容器能渲染复杂 HTML**（SVG 画布、圆角卡片、连线、图例）
/// 2. **验证安全边界生效**：样张里刻意放一个 `<img src="https://httpbin.org/image/png">`，
///    若容器合规，这张图**必须加载失败**（子资源被 `shouldInterceptRequest` 拒掉）。
///    图上会显示「外部图片已被拦截」——那是**通过**的迹象，不是缺陷。
/// 3. **验证触摸手势**：画布可双指缩放，证明 WebView 内手势可用
class OnDemandViewProbe extends StatelessWidget {
  const OnDemandViewProbe({super.key});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const Text(
          '点「打开样张」验证容器：能渲染 SVG 画布与卡片，'
          '且外部图片必须被拦截（显示「已拦截」是通过的迹象）。',
        ),
        const SizedBox(height: AppSpacing.sm),
        FilledButton.tonal(
          onPressed: () => _open(context),
          child: const Text('打开变更可视化样张'),
        ),
      ],
    );
  }

  void _open(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext ctx) => Scaffold(
          body: SafeArea(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  // **第一形态：容器原样**（聊天流里的一小块）。
                  //
                  // 内部 `ConstrainedBox(maxHeight: 420)` 是契约 `09` §9.6.2
                  // 「超高内容有上限、可点开全屏」的刻意设计，不是缺陷。
                  // 这一形态验证的是**三件套**（标题 + 全屏/存入/关闭三个
                  // 带 Semantics 与 AutomationKeys 的按钮）。
                  OnDemandHtmlView(
                    title: '变更可视化样张',
                    html: _sampleHtml,
                    onExpand: () => _openFullScreen(ctx),
                    onClose: () => Navigator.of(ctx).maybePop(),
                    // 存入资料库归 `file_library` 管线（E10），本探针不接
                    // 真实管线——传 null 让按钮显示但禁用，避免假装能用。
                    onSave: null,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// **第二形态：全屏**。点容器顶栏的「全屏查看视图」进这里。
  ///
  /// 这一形态验证「撑满可用高度」——直接用底层 `OnDemandHtmlWebView`，
  /// 绕过 `ConstrainedBox(maxHeight: 420)` 的上限。
  void _openFullScreen(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext ctx) => Scaffold(
          // 顶栏走 `AppTopBar`（契约 08 §8.17.3）：全仓禁裸 `AppBar`，
          // 页面级动作全部收进 menuItems（它渲染成右侧唯一的「更多」）。
          body: Column(
            children: <Widget>[
              AppTopBar(
                title: '变更可视化样张（全屏）',
                leading: AppTopBarButton.back(
                  ctx,
                  onPressed: () => Navigator.of(ctx).maybePop(),
                ),
                menuItems: const <AppOverflowMenuItem>[],
              ),
              Expanded(
                child: SafeArea(
                  top: false,
                  child: OnDemandHtmlWebView(html: _sampleHtml),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 样张 HTML：一棵任务树的前后对照（用户点名的「父子变更」形态）。
///
/// **刻意保持自包含**：样式内联、SVG 内联、无外链。唯一的例外是那张
/// 故意放的 `http(s)` 图片——它用来验证子资源拦截真的生效。
const String _sampleHtml = '''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
<style>
  :root{
    --bg:#faf9f7;--card:#fff;--line:#e7e3dd;--text:#2c2a27;
    --muted:#8a857e;--accent:#c4562f;--ok:#3f7d4f;--warn:#b07d2a;
  }
  *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
  body{margin:0;padding:16px;background:var(--bg);color:var(--text);
    font:14px/1.5 -apple-system,system-ui,"PingFang SC",sans-serif}
  h1{font-size:17px;margin:0 0 4px}
  .sub{color:var(--muted);font-size:12px;margin-bottom:14px}
  .legend{display:flex;gap:14px;flex-wrap:wrap;margin-bottom:12px;font-size:12px;color:var(--muted)}
  .legend span::before{content:'';display:inline-block;width:9px;height:9px;
    border-radius:3px;margin-right:5px;vertical-align:-1px}
  .legend .m::before{background:var(--accent)}
  .legend .s::before{background:var(--warn)}
  .legend .n::before{background:var(--line)}
  .trees{display:flex;gap:10px;overflow-x:auto;padding-bottom:6px}
  .tree{flex:0 0 78%;background:var(--card);border:1px solid var(--line);
    border-radius:14px;padding:12px}
  .tree h2{font-size:12px;color:var(--muted);margin:0 0 10px;font-weight:600}
  .node{border:1px solid var(--line);border-radius:10px;padding:8px 10px;
    margin:0 0 8px;background:#fff;position:relative}
  .node.moved{border-color:var(--accent);background:#fdf3ef}
  .node.affected{border-color:var(--warn);background:#fdf8ec}
  .node .t{font-weight:600}
  .node .meta{color:var(--muted);font-size:12px;margin-top:3px}
  .node .tag{display:inline-block;font-size:11px;padding:1px 7px;border-radius:999px;
    background:var(--line);color:var(--muted);margin-left:6px}
  .node.moved .tag{background:var(--accent);color:#fff}
  .node.affected .tag{background:var(--warn);color:#fff}
  .indent{margin-left:16px;border-left:2px solid var(--line);padding-left:10px}
  .indent .node{margin-bottom:6px}
  .gap{color:var(--muted);font-size:12px;padding:6px 10px;font-style:italic}
  .blocked{margin-top:14px;padding:10px 12px;border:1px dashed var(--line);
    border-radius:10px;color:var(--muted);font-size:12px}
  .blocked img{max-width:100%;display:block;margin-top:6px;min-height:0}
</style>
</head>
<body>
  <h1>这轮我改了 2 条任务的父子关系</h1>
  <div class="sub">「平台能力建设」移到「Q4 发布会筹备」；其子任务随行，另 1 条留守原树</div>

  <div class="legend">
    <span class="m">被移动</span>
    <span class="s">受影响</span>
    <span class="n">未动</span>
  </div>

  <div class="trees">
    <!-- 原树：画出「现状」——留守子任务留在原位并高亮 -->
    <div class="tree">
      <h2>原任务树（现状）</h2>

      <div class="node">
        <div class="t">年度技术战略 <span class="tag">根</span></div>
        <div class="meta">3 个子任务</div>
      </div>
      <div class="indent">
        <div class="node moved">
          <div class="t">平台能力建设 <span class="tag">已移走</span></div>
          <div class="meta">现挂在「Q4 发布会筹备」下</div>
        </div>
        <div class="indent">
          <div class="node affected">
            <div class="t">接口重构 <span class="tag">已随行</span></div>
            <div class="meta">跟着父任务一起走了</div>
          </div>
          <div class="node affected">
            <div class="t">文档补齐 <span class="tag">已留在原树</span></div>
            <div class="meta">用户要求留在原树，现为「年度技术战略」的直接子任务</div>
          </div>
        </div>
        <div class="node">
          <div class="t">年度复盘 <span class="tag">未动</span></div>
        </div>
      </div>

      <div class="node">
        <div class="t">Q4 发布会筹备 <span class="tag">根</span></div>
      </div>
      <div class="indent">
        <div class="gap">（此位空——「平台能力建设」不在这里）</div>
      </div>
    </div>

    <!-- 现树：按层级对齐，被移动节点在目标树里的深度由模板算 -->
    <div class="tree">
      <h2>现任务树</h2>

      <div class="node">
        <div class="t">年度技术战略 <span class="tag">根</span></div>
      </div>
      <div class="indent">
        <div class="node affected">
          <div class="t">文档补齐 <span class="tag">升为直接子任务</span></div>
          <div class="meta">父任务移走后，它上升一层</div>
        </div>
        <div class="node">
          <div class="t">年度复盘 <span class="tag">未动</span></div>
        </div>
      </div>

      <div class="node">
        <div class="t">Q4 发布会筹备 <span class="tag">根</span></div>
      </div>
      <div class="indent">
        <div class="node moved">
          <div class="t">平台能力建设 <span class="tag">新位置</span></div>
          <div class="meta">深度 1，未变成根任务</div>
        </div>
        <div class="indent">
          <div class="node affected">
            <div class="t">接口重构 <span class="tag">随行</span></div>
          </div>
        </div>
      </div>
    </div>
  </div>

  <div class="blocked">
    下面这张外部图片是<b>故意放的</b>。若容器合规，它必须被拦掉——
    看不到图片、只看到这段说明，就是 E7 子资源拦截生效的证据。
    <img src="https://httpbin.org/image/png" alt="外部图片（应被拦截）">
  </div>
</body>
</html>
''';
