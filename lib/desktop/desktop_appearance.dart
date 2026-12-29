import 'package:flutter/material.dart';

import '../core/config/appearance_settings.dart';
import '../core/theme/palette/palette_presets.dart';
import '../core/theme/palette/palette_slots.dart';
import '../core/theme/partner_theme_data.dart';
import '../core/theme/partner_token_colors.dart';
import 'desktop_window_frame.dart';

Future<void> loadWindowsAppearance() async {
  try {
    appearanceNotifier.value = await AppearanceSettings().load();
  } on Object catch (error) {
    debugPrint(
      '[windows] appearance settings unavailable: ${error.runtimeType}',
    );
  }
}

ThemeMode _desktopThemeMode(AppearanceThemeMode mode) => switch (mode) {
  AppearanceThemeMode.system => ThemeMode.system,
  AppearanceThemeMode.light => ThemeMode.light,
  AppearanceThemeMode.dark => ThemeMode.dark,
};

Widget buildDesktopMaterialApp({
  required AppearanceSettings appearance,
  required Widget home,
  bool floating = false,
}) {
  final PalettePreset preset = PalettePresets.byId(appearance.palettePresetId);
  final PartnerTokenColors lightTokens = PartnerTokenColors.fromSlotMap(
    preset.light,
    presetId: preset.id,
  );
  final PartnerTokenColors darkTokens = PartnerTokenColors.fromSlotMap(
    preset.dark,
    presetId: preset.id,
  );
  return MaterialApp(
    title: 'LingPartner',
    debugShowCheckedModeBanner: false,
    theme: PartnerThemeData.light(
      tokens: lightTokens,
      shape: preset.shape,
    ).copyWith(platform: TargetPlatform.windows),
    darkTheme: PartnerThemeData.dark(
      tokens: darkTokens,
      shape: preset.shape,
    ).copyWith(platform: TargetPlatform.windows),
    themeMode: _desktopThemeMode(appearance.themeMode),
    builder: floating ? null : DesktopWindowFrame.wrapNavigator,
    home: home,
  );
}
