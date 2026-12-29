part of 'remote_message_stream.dart';

/// 回底浮钮：距底超过阈值才出现，带新消息数与待答数。
class _ScrollToBottomButton extends StatelessWidget {
  const _ScrollToBottomButton({
    required this.newCount,
    required this.waitingCount,
    required this.onTap,
  });

  final int newCount;
  final int waitingCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final int badge = newCount + waitingCount;
    return MinTouchTarget(
      tooltip: '回到最新消息',
      child: GestureDetector(
        onTap: onTap,
        child: Stack(
          clipBehavior: Clip.none,
          children: <Widget>[
            Container(
              width: PartnerChatMetrics.scrollToBottomSize,
              height: PartnerChatMetrics.scrollToBottomSize,
              decoration: _remoteScrollControlDecoration(context, tokens),
              child: Icon(
                AppIcons.arrowDown,
                size: AppIconSize.sm,
                color: AppElevation.floatingControlForeground(context, tokens),
              ),
            ),
            if (badge > 0)
              Positioned(
                right: -AppSpacing.xs,
                top: -AppSpacing.xs,
                child: Container(
                  constraints: const BoxConstraints(
                    minWidth: AppSpacing.lg,
                    minHeight: AppSpacing.lg,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.s0_75,
                  ),
                  decoration: smoothDecoration(
                    color: tokens.primary,
                    borderRadius: AppRadius.borderFull,
                  ),
                  child: Center(
                    child: Text(
                      badge > 99 ? '99+' : '$badge',
                      style: PartnerTypography.monoNum(
                        tokens.onInverseSurface,
                        size: PartnerTypography.micro,
                        weight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
