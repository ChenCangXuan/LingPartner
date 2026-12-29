import 'package:flutter/material.dart';

import '../../../../../business/tasks/schedule_art_preferences.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/theme/app_icon_size.dart';
import '../../../../../core/theme/app_icons.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/theme/partner_theme.dart';
import '../../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../../widgets/common/app_tap_target.dart';
import '../../../../../widgets/common/page_illustration.dart';
import '../../../../../widgets/common/schedule_art.dart';

final class ScheduleArtDecision {
  const ScheduleArtDecision(this.art);
  final ScheduleArt? art;
}

/// 原日程详情「更多」中的题画单选与移除入口，使用统一中央弹窗。
Future<ScheduleArtDecision?> showTaskScheduleArtPicker(
  BuildContext context, {
  required ScheduleArt? current,
}) {
  return AppBottomSheet.show<ScheduleArtDecision>(
    context,
    title: '日程题画',
    subtitle: '只在这台设备的周历中显示。',
    child: _ScheduleArtPanel(current: current),
  );
}

class _ScheduleArtPanel extends StatelessWidget {
  const _ScheduleArtPanel({required this.current});

  final ScheduleArt? current;

  @override
  Widget build(BuildContext context) {
    return ListView(
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      children: <Widget>[
        _ArtOption(
          key: const ValueKey<String>('task_sheet_art_option.none'),
          label: '无',
          selected: current == null,
          leading: const _ArtLeading(),
          onTap: () =>
              Navigator.of(context).pop(const ScheduleArtDecision(null)),
        ),
        for (final ScheduleArt art in ScheduleArt.values)
          _ArtOption(
            key: ValueKey<String>('task_sheet_art_option.${art.wire}'),
            label: scheduleArtLabel(art),
            selected: current == art,
            leading: _ArtLeading(art: art),
            onTap: () => Navigator.of(context).pop(ScheduleArtDecision(art)),
          ),
      ],
    );
  }
}

class _ArtLeading extends StatelessWidget {
  const _ArtLeading({this.art});

  final ScheduleArt? art;

  @override
  Widget build(BuildContext context) {
    final ScheduleArt? selected = art;
    return SizedBox(
      key: ValueKey<String>(
        'task_sheet_art_leading_${selected?.wire ?? 'none'}',
      ),
      width: AppSpacing.space16,
      height: AppSpacing.xxl,
      child: Center(
        child: selected == null
            ? Icon(
                AppIcons.closePlain,
                size: AppIconSize.md,
                color: context.tokenColors.iconSecondary,
              )
            : PageIllustration(
                scheduleArtScene(selected),
                width: AppSpacing.space16,
              ),
      ),
    );
  }
}

class _ArtOption extends StatelessWidget {
  const _ArtOption({
    super.key,
    required this.label,
    required this.selected,
    required this.leading,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Widget leading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final BorderRadius radius = BorderRadius.circular(context.shape.radiusXs);
    return Semantics(
      button: true,
      selected: selected,
      child: AppTapTarget(
        onTap: onTap,
        borderRadius: radius,
        child: Container(
          constraints: const BoxConstraints(
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: selected ? tokens.surfaceSunken : Colors.transparent,
            borderRadius: radius,
          ),
          child: Row(
            children: <Widget>[
              leading,
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Text(
                  label,
                  style: context.textTheme.bodyMedium?.copyWith(
                    color: tokens.textPrimary,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
              if (selected)
                Icon(
                  AppIcons.check,
                  size: AppIconSize.md,
                  color: tokens.primaryText,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
