import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_button.dart';
import '../application/lead_scope_resolver.dart';

class LeadRosterUnavailableView extends StatelessWidget {
  const LeadRosterUnavailableView({
    super.key,
    required this.error,
    required this.switchReason,
    required this.onRetryAccount,
    required this.onUseLocal,
  });

  final Object? error;
  final String? switchReason;
  final VoidCallback onRetryAccount;
  final VoidCallback onUseLocal;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final String reason = error is LeadScopeUnavailable
        ? (error! as LeadScopeUnavailable).reason
        : '';
    final bool switched = switchReason != null;
    final bool localFailure = reason == 'local-identity';
    final bool accountUnavailable =
        switched || (error is LeadScopeUnavailable && !localFailure);
    final bool accountSwitch = switchReason == 'account-switched';
    final String title = switched
        ? (accountSwitch ? '账号已切换' : '当前伙伴已切换')
        : localFailure
        ? '本机负责人暂不可用'
        : accountUnavailable
        ? '当前账号未确认'
        : '负责人资料暂不可用';
    final String body = switched
        ? '前一个名册已收起，避免混在一起。确认后再打开当前名册。'
        : localFailure
        ? '这台手机的本机身份还没有准备好，没有改用其他名册。请稍后重试。'
        : accountUnavailable
        ? '可以继续使用本机负责人。本机名册只保存在这台手机，不会与其他账号合并。'
        : '数据还没有准备好，稍后再试。';
    final List<Widget> actions;
    if (switched) {
      actions = <Widget>[
        AppButton(
          key: const ValueKey<String>('leads.roster.acceptAccount'),
          size: AppButtonSize.small,
          icon: AppIcons.users,
          label: '查看当前名册',
          onPressed: onRetryAccount,
        ),
        const SizedBox(height: AppSpacing.sm),
        AppButton(
          key: const ValueKey<String>('leads.roster.useLocal'),
          variant: AppButtonVariant.neutral,
          size: AppButtonSize.small,
          label: '使用本机负责人',
          onPressed: onUseLocal,
        ),
      ];
    } else if (localFailure) {
      actions = <Widget>[
        AppButton(
          key: const ValueKey<String>('leads.roster.retryLocal'),
          variant: AppButtonVariant.neutral,
          size: AppButtonSize.small,
          icon: AppIcons.refresh,
          label: '重试',
          onPressed: onUseLocal,
        ),
      ];
    } else if (accountUnavailable) {
      actions = <Widget>[
        AppButton(
          key: const ValueKey<String>('leads.roster.useLocal'),
          size: AppButtonSize.small,
          icon: AppIcons.users,
          label: '使用本机负责人',
          onPressed: onUseLocal,
        ),
        const SizedBox(height: AppSpacing.sm),
        AppButton(
          key: const ValueKey<String>('leads.roster.retry'),
          variant: AppButtonVariant.neutral,
          size: AppButtonSize.small,
          icon: AppIcons.refresh,
          label: '重试',
          onPressed: onRetryAccount,
        ),
      ];
    } else {
      actions = <Widget>[
        AppButton(
          key: const ValueKey<String>('leads.roster.retry'),
          variant: AppButtonVariant.neutral,
          size: AppButtonSize.small,
          icon: AppIcons.refresh,
          label: '重试',
          onPressed: onRetryAccount,
        ),
      ];
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              AppIcons.users,
              size: AppIconSize.xxl,
              color: tokens.textTertiary,
            ),
            const SizedBox(height: AppSpacing.md),
            Text(
              title,
              textAlign: TextAlign.center,
              style: context.textTheme.titleMedium?.copyWith(
                color: tokens.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              body,
              textAlign: TextAlign.center,
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            ...actions,
          ],
        ),
      ),
    );
  }
}
