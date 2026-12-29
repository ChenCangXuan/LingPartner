/// 长文本全文页（v1.7-W3）：
/// 工具卡里的参数、返回结果与长回答超出门槛时只显示截断预览，
/// 「查看全文」进到本页看完整内容并可整体复制。
/// 依据 `docs/spec/08-界面与在场.md` §8.17.4 的长文本口径。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_top_bar.dart';
import 'stream/remote_message_selection.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 统一的打开入口，避免调用点各写一遍 MaterialPageRoute。
Future<void> openRemoteLongText(
  BuildContext context, {
  required String title,
  required String text,
  String? subtitle,
  bool monospace = true,
  ValueChanged<String>? onQuote,
  Route<dynamic>? workbenchRoute,
}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => RemoteLongTextPage(
        title: title,
        text: text,
        subtitle: subtitle,
        monospace: monospace,
        onQuote: onQuote,
        workbenchRoute: workbenchRoute,
      ),
    ),
  );
}

/// 全文页：等宽排版的纯文本查看与复制。
class RemoteLongTextPage extends StatelessWidget {
  const RemoteLongTextPage({
    super.key,
    required this.title,
    required this.text,
    this.subtitle,
    this.monospace = true,
    this.onQuote,
    this.workbenchRoute,
  });

  /// 页面标题（例如「工具返回结果」）。
  final String title;

  /// 完整正文。
  final String text;

  /// 可选的副标题（例如工具名、字符数）。
  final String? subtitle;

  /// 等宽排版（参数 / 结果 / diff 用），正文类长回答传 false。
  final bool monospace;

  /// 子页「引用」回传工作台回调（搭配 [workbenchRoute] 自动 `popUntil` 回跳并插入内联芯片）。
  final ValueChanged<String>? onQuote;
  final Route<dynamic>? workbenchRoute;

  Future<void> _copyAll(BuildContext context) async {
    if (text.trim().isEmpty) {
      AppToast.show(
        context,
        message: '暂无可复制的正文内容',
        type: ToastType.warning,
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) {
      return;
    }
    AppToast.show(context, message: '已复制正文', type: ToastType.success);
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String? sub = subtitle;
    final ValueChanged<String>? quoteAndPop = onQuote == null
        ? null
        : (String selected) => quoteFromRemoteSubpageAndPopToWorkbench(
            context,
            text: selected,
            onQuote: onQuote!,
            workbenchRoute: workbenchRoute,
          );
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: title,
            leading: AppTopBarButton.back(context),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              if (quoteAndPop != null && text.trim().isNotEmpty)
                AppOverflowMenuItem(
                  label: '引用正文',
                  icon: AppIcons.quote,
                  onTap: () => quoteAndPop(text),
                ),
              AppOverflowMenuItem(
                label: '复制正文',
                icon: AppIcons.copy,
                onTap: () => _copyAll(context),
              ),
            ],
          ),
          Expanded(
            child: Scrollbar(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.pageMargin,
                  AppSpacing.sm,
                  AppSpacing.pageMargin,
                  AppSpacing.section,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (sub != null && sub.isNotEmpty) ...<Widget>[
                      Text(
                        sub,
                        style: PartnerTypography.chatBody(tokens).copyWith(
                          fontSize: PartnerTypography.label,
                          color: tokens.textTertiary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                    ],
                    RemoteMessageSelection(
                      text: text,
                      onQuote: quoteAndPop,
                      child: Text(
                        text,
                        style: monospace
                            ? PartnerTypography.monoLabel(tokens.textPrimary)
                                .copyWith(
                                fontSize: PartnerTypography.uiMono,
                                height: PartnerTypography.uiBaseLineHeight /
                                    PartnerTypography.uiMono,
                              )
                            : PartnerTypography.chatBody(tokens),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
