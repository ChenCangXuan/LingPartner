/// 成果凭证微胶囊与统一平面预览弹层。
///
/// 供掌控驾驶舱、成果验收卡、任务看板、任务详情页与四分区待处理中心共用，
/// 统一替代各处重复的裸 `AlertDialog` 与私有凭证胶囊实现。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/cockpit_tokens.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../worker/models/workpad_proof_models.dart';
import 'app_bottom_sheet.dart';
import 'app_dialog_actions.dart';
import 'app_info_pill.dart';
import 'app_tap_target.dart';
import 'app_toast.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

export 'pdf_pages_channel.dart';

/// 成果凭证类型的中文展示名。
String proofKindLabel(ProofKind kind) => switch (kind) {
  ProofKind.gate => '自动化检查',
  ProofKind.commit => '代码提交',
  ProofKind.release => '版本发布',
  ProofKind.file => '产出文件',
  ProofKind.screenshot => '界面截图',
  ProofKind.link => '相关链接',
  ProofKind.note => '补充说明',
};

/// 成果凭证类型对应的图标。
IconData proofKindIcon(ProofKind kind) => switch (kind) {
  ProofKind.gate => AppIcons.checkCircle,
  ProofKind.commit => AppIcons.gitCommit,
  ProofKind.release => AppIcons.hostKit,
  ProofKind.file => AppIcons.fileText,
  ProofKind.screenshot => AppIcons.image,
  ProofKind.link => AppIcons.link,
  ProofKind.note => AppIcons.noteDoc,
};

/// 成果凭证类型对应的 `AppInfoPill` 语义色档。
AppInfoPillTone proofKindPillTone(ProofKind kind) => switch (kind) {
  ProofKind.gate => AppInfoPillTone.primary,
  ProofKind.commit => AppInfoPillTone.primary,
  ProofKind.release => AppInfoPillTone.warning,
  ProofKind.file => AppInfoPillTone.primary,
  ProofKind.screenshot => AppInfoPillTone.primary,
  ProofKind.link => AppInfoPillTone.primary,
  ProofKind.note => AppInfoPillTone.secondary,
};

/// 成果凭证类型对应的语义强调色。
Color proofKindAccentColor(BuildContext context, ProofKind kind) {
  final PartnerTokenColors tokens = context.tokenColors;
  return switch (kind) {
    ProofKind.gate => SemanticColors.successOf(context),
    ProofKind.commit => tokens.primaryText,
    ProofKind.release => tokens.accent,
    // 纯装饰图标用中性色，色相不随主题换（契约 08 §8.12b.5）：statusInfo
    // 浅色是蓝、深色是米，跨主题换色相，用户无法形成稳定的「文件」印象。
    ProofKind.file => tokens.textSecondary,
    ProofKind.screenshot => tokens.textSecondary,
    ProofKind.link => tokens.primaryText,
    ProofKind.note => tokens.textSecondary,
  };
}

/// 紧凑平面成果凭证微胶囊。
///
/// 对齐 `AppInfoPill` 的 4dp（`context.shape.radiusSm`）无边框淡底微胶囊基准：
/// 12dp 图标 + `label · value` 单行省略（等宽数字对齐），轻触默认弹出 [showProofPreviewSheet]。
class ProofBadgeChip extends StatelessWidget {
  const ProofBadgeChip({
    super.key,
    required this.proof,
    this.onTap,
    this.onOpenFilePreview,
  });

  final ProofItem proof;
  final VoidCallback? onTap;

  /// 文件或截图类交付物的应用内直览回调；提供时直接进入直览，不再弹「复制路径」表单。
  final void Function(ProofItem proof)? onOpenFilePreview;

  static const double _tintAlpha = 0.14;

  void _handleTap(BuildContext context) {
    if (onTap != null) {
      onTap!();
      return;
    }
    final bool isFileLike =
        proof.kind == ProofKind.file || proof.kind == ProofKind.screenshot;
    if (isFileLike && onOpenFilePreview != null) {
      onOpenFilePreview!(proof);
      return;
    }
    unawaited(showProofPreviewSheet(context, proof));
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color accentColor = proofKindAccentColor(context, proof.kind);
    final BorderRadius radius = BorderRadius.circular(context.shape.radiusSm);

    return AppTapTarget(
      borderRadius: radius,
      onTap: () => _handleTap(context),
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: CockpitCardTokens.proofChipMaxWidth,
        ),
        child: DecoratedBox(
          decoration: smoothDecoration(
            color: accentColor.withValues(alpha: _tintAlpha),
            borderRadius: radius,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.s1_5,
              vertical: AppSpacing.xs,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  proofKindIcon(proof.kind),
                  size: AppIconSize.xxs,
                  color: accentColor,
                ),
                const SizedBox(width: AppSpacing.xs),
                Flexible(
                  child: Text(
                    '${proof.label} · ${proof.value}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PartnerTypography.monoNum(
                      tokens.textPrimary,
                      size: PartnerTypography.label,
                      weight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 预览长正文时复制与退出始终位于同一操作区。
Future<void> showProofPreviewSheet(BuildContext context, ProofItem item) {
  final address = item.pathOrUrl?.trim();
  final hasAddress = address != null && address.isNotEmpty;
  final copyPayload = hasAddress ? address : item.value;
  var copying = false;
  return AppBottomSheet.showForm<void>(
    context,
    title: item.label,
    builder: (sheet, update) {
      final ink = sheet.tokenColors;
      Future<void> copy() async {
        if (copying) return;
        update(() => copying = true);
        try {
          await Clipboard.setData(ClipboardData(text: copyPayload));
        } on Object {
          if (!sheet.mounted) return;
          update(() => copying = false);
          AppToast.show(sheet, message: '复制失败，请重试', type: ToastType.warning);
          return;
        }
        if (!sheet.mounted) return;
        if (ModalRoute.isCurrentOf(sheet) == true) Navigator.pop(sheet);
        if (context.mounted) {
          AppToast.show(context, message: '已复制到剪贴板', type: ToastType.info);
        }
      }

      return (
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              proofKindLabel(item.kind),
              style: sheet.textTheme.labelMedium?.copyWith(
                color: ink.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            SelectableText(
              item.value,
              style: sheet.textTheme.bodyMedium?.copyWith(
                color: ink.textPrimary,
              ),
            ),
            if (hasAddress && address != item.value.trim()) ...[
              const SizedBox(height: AppSpacing.lg),
              Text(
                '路径或地址',
                style: sheet.textTheme.labelMedium?.copyWith(
                  color: ink.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              SelectableText(
                address,
                style: PartnerTypography.monoLabel(ink.textSecondary),
              ),
            ],
          ],
        ),
        actions: AppDialogActions(
          cancelKey: const ValueKey<String>('mission_proof_preview_close'),
          cancelLabel: '关闭',
          onCancel: () => Navigator.pop(sheet),
          confirmKey: const ValueKey<String>('mission_proof_preview_copy'),
          confirmLabel: '复制内容',
          confirmLoading: copying,
          onConfirm: copy,
        ),
      );
    },
  );
}
