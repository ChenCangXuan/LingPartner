/// 找回草稿页：把升级前留下的、或被容量挤出去的草稿交回本人处置。
///
/// 这一页只做三件事，且都必须由本人主动点：
///
/// 1. **列出**可找回的草稿，标明它是升级前的旧记录还是被挤出去的，
///    并显示最后编辑时间；
/// 2. **放回输入框**：只写回本地草稿，不发送、不重挂附件、不覆盖已有内容；
/// 3. **不要了**：本人明确丢弃这一条。
///
/// 归属不同的记录只做展示、不给放回按钮：别人的正文不能借一次点击混进
/// 当前身份的输入框。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/utils/task_date_utils.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_top_bar.dart';
import 'remote_detail_widgets.dart';
import 'composer/remote_composer_draft_store.dart';
import 'workbench/remote_workbench_composer_coordinator.dart';
import 'workbench/remote_workbench_controller.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 从工作台打开找回草稿页；放回成功后切到那条会话，让用户立刻看到正文。
Future<void> openRemoteDraftRecovery(
  BuildContext context, {
  required RemoteWorkbenchController controller,
}) async {
  final String? restored = await Navigator.of(context).push<String>(
    MaterialPageRoute<String>(
      builder: (_) => RemoteDraftRecoveryPage(composer: controller.composer),
    ),
  );
  if (restored == null || !context.mounted) return;
  await controller.openSession(restored);
}

/// 找回草稿页。
class RemoteDraftRecoveryPage extends StatefulWidget {
  const RemoteDraftRecoveryPage({super.key, required this.composer});

  /// 输入栏协作者：可找回列表、归属判断与放回动作都在它身上。
  final RemoteWorkbenchComposerCoordinator composer;

  @override
  State<RemoteDraftRecoveryPage> createState() =>
      _RemoteDraftRecoveryPageState();
}

class _RemoteDraftRecoveryPageState extends State<RemoteDraftRecoveryPage> {
  List<RemoteRecoverableDraft> get _items => widget.composer.recoverableDrafts;

  void _restore(RemoteRecoverableDraft item) {
    final bool ok = widget.composer.restoreRecoverableDraft(item);
    if (!ok) {
      AppToast.show(
        context,
        message: '这条会话的输入框里已经有草稿了，先处理完再来放回',
        type: ToastType.warning,
      );
      return;
    }
    AppToast.show(context, message: '已放回输入框，不会自动发送', type: ToastType.success);
    Navigator.of(context).pop<String>(item.sessionId);
  }

  Future<void> _discard(RemoteRecoverableDraft item) async {
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '不要这条草稿了？',
      content: '丢掉之后这条正文就找不回来了。',
      confirmLabel: '丢掉',
      destructive: true,
      irreversible: true,
    );
    if (confirmed != true || !mounted) return;
    widget.composer.discardRecoverableDraft(item);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<RemoteRecoverableDraft> items = _items;
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(title: '找回草稿', leading: AppTopBarButton.back(context)),
          Expanded(
            child: items.isEmpty
                ? const AppEmptyState(
                    title: '没有可找回的草稿',
                    description: '升级前留下的草稿和被挤出去的草稿都会出现在这里。',
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      AppSpacing.sm,
                      AppSpacing.pageMargin,
                      AppSpacing.section,
                    ),
                    itemCount: items.length + 1,
                    separatorBuilder: (_, index) => index == 0
                        ? const SizedBox(height: AppSpacing.sm)
                        : const RemoteDivider(),
                    itemBuilder: (BuildContext context, int index) {
                      if (index == 0) return _header(tokens);
                      return _card(tokens, items[index - 1]);
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _header(PartnerTokenColors tokens) {
    return Text(
      '这些草稿不会自己回到输入框，也不会被发送。放回只是把正文与预设交还给你；'
      '附件路径会重新核对，不在的原样剔除。',
      style: PartnerTypography.emptyDescription(tokens.textSecondary),
    );
  }

  Widget _card(PartnerTokenColors tokens, RemoteRecoverableDraft item) {
    final bool mine = widget.composer.canRestoreRecoverable(item);
    final String origin = item.parked ? '草稿位不够时被挤出去的' : '升级前留下的旧记录';
    final String owner = mine ? '属于当前账号与设备' : '不属于当前账号与设备';
    final String when = item.updatedAt.toUiDateTime();
    return RemotePaperItem(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            item.preview,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: PartnerTypography.chatBody(tokens),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            '$origin · $when · 会话 ${_shortId(item.sessionId)}',
            style: PartnerTypography.emptyDescription(tokens.textSecondary),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            owner,
            style: PartnerTypography.emptyDescription(
              mine ? tokens.textTertiary : tokens.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Wrap(
            spacing: AppSpacing.sm,
            children: <Widget>[
              if (mine)
                AppButton(
                  label: '放回输入框',
                  icon: AppIcons.archiveRestore,
                  variant: AppButtonVariant.secondary,
                  onPressed: () => _restore(item),
                ),
              AppButton(
                variant: AppButtonVariant.neutralText,
                label: '不要了',
                onPressed: () => _discard(item),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _shortId(String id) {
    final String trimmed = id.trim();
    if (trimmed.isEmpty) return '-';
    return trimmed.length <= 8 ? trimmed : trimmed.substring(0, 8);
  }
}
