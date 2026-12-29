import 'package:flutter/material.dart';

import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/primary_page_scaffold.dart';

/// 伙伴专属页二级页的统一骨架（M5c-1 W2 定稿；W3 / W4 只读复用）。
///
/// ## 为什么要在 [PrimaryPageScaffold] 外面再包一层
///
/// 三个二级页（盾牌 / 时钟 / 指纹）的版式是同一件事：顶栏只有一个「返回」收在
/// 右侧「更多」里、左槽留空、页面左右边距由骨架给、正文自己是一个 ListView。
/// 让每页各拼一遍，拼错的形态只有两种：左槽多一个返回按钮（契约 08 §8.17.3
/// 明文禁止），或者顶栏出两条。
///
/// 所以这里把三件事一次定死：
///
/// 1. 顶栏走 [AppTopBar]（禁裸 AppBar），且右槽只有一个「更多」；
/// 2. 「返回」作为菜单首项固定注入，调用方给的 [menuItems] 展开在其后；
/// 3. 页边距走 [PageInset.pageMargin]，正文不再自己写水平 EdgeInsets。
///
/// ## 为什么把 topBar 交给 PrimaryPageScaffold
///
/// [PrimaryPageScaffold.showBack] 会画左槽返回按钮，而二级页左槽必须为空。
/// 传了 topBar 之后，它的 title / titleWidget / actions / showBack 全被忽略——
/// title 仍必传，只为满足它的构造断言，不会出现两条顶栏。
///
/// 根 key 落在 [PrimaryPageScaffold] 这一层元素上；标题只由
/// AppTopBar(title:) 给；[body] 原样透传，由页面自己给 ListView。
class PartnerPageScaffold extends StatelessWidget {
  const PartnerPageScaffold({
    super.key,
    required this.pageKey,
    required this.title,
    required this.body,
    this.menuItems = const <AppOverflowMenuItem>[],
    this.contentPadding = PageInset.pageMargin,
  });

  /// 页面根 key（自动化定位用；取 `AutomationKeys` 里的常量，不写字面量）。
  final ValueKey<String> pageKey;

  /// 顶栏标题（也是本页对外的唯一标题来源）。
  final String title;

  /// 正文。页面自己给 ListView，不在这里包。
  final Widget body;

  /// 「返回」之后的页面级动作。可以为空——「返回」一项已保证菜单非空。
  final List<AppOverflowMenuItem> menuItems;

  /// 正文要不要骨架给的左右页边距。
  ///
  /// 默认 [PageInset.pageMargin]（内容页的常态）。四段式档案页在 push 形态下
  /// 传 [PageInset.none]：它顶部的四段条自带 [SegmentedPlacement.pageToolbar]
  /// 的左右 pageMargin，记忆浏览与自我认知两个子页也各自带内距——骨架再加一层
  /// 就会变成两层内距，1080x2400 实机上四段条每段只剩约 68dp 文字宽度，
  /// 「底色与状态」被折成两行。embedded 形态同理（见页面 build 的说明）。
  final PageInset contentPadding;

  @override
  Widget build(BuildContext context) {
    return PrimaryPageScaffold(
      key: pageKey,
      title: title,
      topBar: AppTopBar(
        title: title,
        leading: AppTopBarButton.back(context),
        menuItems: menuItems,
      ),
      contentPadding: contentPadding,
      body: body,
    );
  }
}
