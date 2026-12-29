import 'package:flutter/material.dart';

import '../core/config/appearance_settings.dart';
import '../widgets/common/app_segmented_control.dart';
import 'desktop_preference_widgets.dart';

/// The desktop exposes a single appearance mode control. Drafts stay in
/// the parent dialog until the user saves appearance and icon together.
class DesktopAppearanceControls extends StatelessWidget {
  const DesktopAppearanceControls({
    super.key,
    required this.busy,
    required this.selected,
    required this.onChanged,
  });
  final bool busy;
  final AppearanceThemeMode selected;
  final ValueChanged<AppearanceThemeMode> onChanged;
  @override
  Widget build(BuildContext context) => DesktopPreferenceGroup(
    title: '深浅色',
    children: [
      ExcludeFocus(
        excluding: busy,
        child: IgnorePointer(
          ignoring: busy,
          child: AppSegmentedControl.singleValue<AppearanceThemeMode>(
            key: const ValueKey<String>('appearance.themeMode'),
            placement: SegmentedPlacement.formField,
            segments: [
              for (final mode in AppearanceThemeMode.values)
                SegmentItem(value: mode, label: mode.label),
            ],
            selectedValue: selected,
            onValueChanged: onChanged,
          ),
        ),
      ),
    ],
  );
}
