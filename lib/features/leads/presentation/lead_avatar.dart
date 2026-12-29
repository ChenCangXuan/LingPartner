import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../domain/lead_palette.dart';

class LeadAvatar extends StatelessWidget {
  const LeadAvatar({super.key, required this.paletteKey, this.size = listSize});

  static const double signatureSize = 32;
  static const double listSize = 40;
  static const double profileSize = 80;

  final String? paletteKey;
  final double size;

  @override
  Widget build(BuildContext context) {
    final String asset = LeadPaletteCatalog.assetPath(
      paletteKey: paletteKey,
      dark: context.isDarkMode,
      size: size,
    );
    final tokens = context.tokenColors;
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: size,
        child: SvgPicture.asset(
          asset,
          width: size,
          height: size,
          fit: BoxFit.contain,
          excludeFromSemantics: true,
          errorBuilder:
              (BuildContext context, Object error, StackTrace? stack) {
                return DecoratedBox(
                  decoration: BoxDecoration(
                    color: tokens.primaryTint1,
                    shape: BoxShape.circle,
                  ),
                  child: Center(
                    child: Icon(
                      AppIcons.user,
                      size: size * 0.56,
                      color: tokens.primaryText,
                    ),
                  ),
                );
              },
        ),
      ),
    );
  }
}
