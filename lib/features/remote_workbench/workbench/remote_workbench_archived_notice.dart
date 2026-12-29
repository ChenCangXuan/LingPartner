/// 已归档会话的只读提示条：说明当前会话不可写，并给出取消归档的唯一入口。
library;

import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/app_button.dart';

/// 归档只读态的顶部提示条。
///
/// 只在当前会话确实处于归档态时出现；取消归档成功后由上层撤掉，
/// 输入区随之恢复可写。请求在飞期间只锁这一颗按钮，不锁整页。
class RemoteArchivedNoticeBar extends StatefulWidget {
  const RemoteArchivedNoticeBar({
    super.key,
    required this.background,
    required this.foreground,
    required this.onUnarchive,
  });

  static const ValueKey<String> noticeKey = ValueKey<String>(
    'remote.workbench.archived.notice',
  );
  static const ValueKey<String> unarchiveKey = ValueKey<String>(
    'remote.workbench.archived.unarchive',
  );

  final Color background;
  final Color foreground;
  final Future<void> Function() onUnarchive;

  @override
  State<RemoteArchivedNoticeBar> createState() =>
      _RemoteArchivedNoticeBarState();
}

class _RemoteArchivedNoticeBarState extends State<RemoteArchivedNoticeBar> {
  /// 取消归档请求在飞：期间按钮不可再点，防连点重复请求。
  bool _busy = false;

  Future<void> _handleTap() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onUnarchive();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      key: RemoteArchivedNoticeBar.noticeKey,
      width: double.infinity,
      color: widget.background,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.pageMargin,
        vertical: AppSpacing.xs,
      ),
      child: Row(
        children: <Widget>[
          Icon(
            AppIcons.archive,
            size: AppIconSize.sm,
            color: widget.foreground,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: LayoutBuilder(
              builder: (context, bounds) {
                const full = '这个会话已归档，只能查看';
                final em = MediaQuery.textScalerOf(context)
                    .scale(PartnerTypography.caption);
                return Text(
                  bounds.maxWidth >= em * full.length ? full : '已归档，只读',
                  semanticsLabel: full,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: widget.foreground,
                  ),
                );
              },
            ),
          ),
          AppButton(
            key: RemoteArchivedNoticeBar.unarchiveKey,
            label: _busy ? '取消归档中' : '取消归档',
            variant: AppButtonVariant.neutralText,
            size: AppButtonSize.small,
            onPressed: _busy ? null : () => _handleTap(),
          ),
        ],
      ),
    );
  }
}
