/// The drawer's conditional status area. Normal session/list chrome is unchanged.
library;

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/app_button.dart';

class RemoteDrawerRecovery extends StatelessWidget {
  const RemoteDrawerRecovery.chooseHost({required VoidCallback onOpenHosts})
    : this._(
        caption: '连接状态',
        title: '还没有连接电脑',
        shortTitle: '电脑还没连上',
        detail: '连上电脑后，才会显示它的会话。',
        icon: AppIcons.monitor,
        actionLabel: '选择电脑',
        actionIcon: AppIcons.chevronRight,
        onAction: onOpenHosts,
      );

  const RemoteDrawerRecovery.unverified({required VoidCallback onOpenHosts})
    : this._(
        caption: '连接状态',
        title: '暂未确认这台电脑',
        shortTitle: '电脑待确认',
        detail: '确认电脑身份后，才能显示它的会话。',
        icon: AppIcons.monitor,
        actionLabel: '检查电脑连接',
        actionIcon: AppIcons.chevronRight,
        onAction: onOpenHosts,
      );

  const RemoteDrawerRecovery.connecting()
    : this._(
        caption: '连接状态',
        title: '正在连接电脑',
        detail: '连接尚未完成。',
        icon: AppIcons.monitor,
      );

  RemoteDrawerRecovery.reconnecting({String? host})
    : this._(
        caption: _host(host),
        title: '正在重新连接电脑',
        shortTitle: '正在重连电脑',
        detail: '连上后再读取这台电脑的会话。',
        icon: AppIcons.monitor,
      );

  RemoteDrawerRecovery.readFailed({
    String? host,
    required VoidCallback onRetry,
    required bool retrying,
  }) : this._(
         caption: '已连接 · ${_host(host)}',
         title: '暂时读不到会话',
         shortTitle: '会话暂不可读',
         detail: '重新读取这台电脑的会话，不会切换电脑。',
         actionLabel: '重新读取',
         actionIcon: AppIcons.refresh,
         retrying: retrying,
         onAction: onRetry,
         connected: true,
       );

  const RemoteDrawerRecovery._({
    required this.caption,
    required this.title,
    required this.detail,
    this.shortTitle,
    this.icon,
    this.actionLabel,
    this.actionIcon,
    this.onAction,
    this.retrying = false,
    this.connected = false,
  });

  static String _host(String? host) {
    final String? name = host?.trim();
    return name == null || name.isEmpty ? '当前电脑' : name;
  }

  final String caption;
  final String title;
  final String? shortTitle;
  final String detail;
  final IconData? icon;
  final String? actionLabel;
  final IconData? actionIcon;
  final VoidCallback? onAction;
  final bool retrying;
  final bool connected;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final double nominalSize = PartnerTypography.titleLarge;
    final double actualSize = MediaQuery.textScalerOf(context)
        .scale(nominalSize);
    final String heading = actualSize > nominalSize + AppSpacing.sm
        ? shortTitle ?? title
        : title;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.space12,
        AppSpacing.xl,
        AppSpacing.xl,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (icon != null)
                Icon(icon, size: AppIconSize.xs, color: colors.textSecondary)
              else
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.s1_5),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: colors.statusSuccess,
                    ),
                    child: const SizedBox.square(dimension: AppSpacing.s1_5),
                  ),
                ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  caption,
                  style: context.textTheme.labelMedium?.copyWith(
                    color: connected
                        ? colors.statusSuccess
                        : colors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Semantics(
            header: true,
            liveRegion: true,
            child: Text(
              heading,
              style: PartnerTypography.sectionTitleOf(
                colors,
                size: PartnerTypography.titleLarge,
                color: colors.textPrimary,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            detail,
            style: PartnerTypography.emptyDescription(colors.textSecondary),
          ),
          if (actionLabel != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xl),
            _RecoveryButton(
              label: actionLabel!,
              icon: actionIcon,
              onPressed: onAction,
              retrying: retrying,
              primary: true,
            ),
          ],
        ],
      ),
    );
  }
}

class RemoteDrawerStaleNotice extends StatelessWidget {
  const RemoteDrawerStaleNotice({
    super.key,
    required this.onRetry,
    required this.retrying,
  });

  final VoidCallback onRetry;
  final bool retrying;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final label = Semantics(
      liveRegion: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            retrying ? '正在重新读取' : '会话未更新',
            style: context.textTheme.bodySmall?.copyWith(
              color: colors.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: AppSpacing.half),
          Text(
            '计数和状态沿用上次读取',
            style: context.textTheme.bodySmall?.copyWith(
              fontSize: PartnerTypography.caption,
              color: colors.textSecondary,
            ),
          ),
        ],
      ),
    );
    final button = _RecoveryButton(
      label: '重新读取',
      onPressed: onRetry,
      retrying: retrying,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl + AppSpacing.sm,
        AppSpacing.none,
        AppSpacing.pageMargin,
        AppSpacing.half,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final scaled = MediaQuery.textScalerOf(context)
              .scale(PartnerTypography.bodySmall);
          if (constraints.maxWidth < scaled * 16) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[label, button],
            );
          }
          return Row(
            children: <Widget>[
              Expanded(child: label),
              const SizedBox(width: AppSpacing.xs),
              button,
            ],
          );
        },
      ),
    );
  }
}

class _RecoveryButton extends StatelessWidget {
  const _RecoveryButton({
    required this.label,
    this.icon,
    this.onPressed,
    this.retrying = false,
    this.primary = false,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final bool retrying;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(
        minHeight: AppSpacing.space12,
        minWidth: AppSpacing.space12,
      ),
      child: AppButton(
        label: label,
        icon: icon,
        // The banner text already announces a retry. Keep its action slot
        // identical while awaiting the read, so list rows don't jump.
        loading: retrying && primary,
        loadingLabel: '读取中',
        variant: primary ? AppButtonVariant.primary : AppButtonVariant.ghost,
        onPressed: retrying && !primary ? null : onPressed,
      ),
    );
  }
}
