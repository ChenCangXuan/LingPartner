import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../core/theme/app_icon_size.dart';

/// 伙伴入口与产品标志共用 assets/brand/app_icons/LingPartner-icon.json
/// 的轮廓和眼睛坐标。实心版镂空，线稿版把眼睛缩成两条短圆头线。
class PartnerBrandMark extends StatelessWidget {
  const PartnerBrandMark({
    super.key,
    required this.filled,
    required this.color,
    this.size = AppIconSize.lg,
  });

  final bool filled;
  final Color color;
  final double size;

  static const _outline =
      'M50 6L50 6A44 44 0 0 1 94 50L94 50A44 44 0 0 1 67.19217 90.502214C58.951901 94 51.960067 94 37.976398 94L19.538462 94C14.35227 94 11.759175 94 9.844389 92.836A8 8 0 0 1 7.164 90.155611C6 88.240825 6 85.64773 6 80.461538L6 62.023602C6 48.039933 6 41.048099 9.497786 32.80783A44 44 0 0 1 50 6Z';
  static const _eyes =
      'M41.413 45.331C40.76 40.682 42.558 36.587 45.429 36.183C48.3 35.78 51.157 39.221 51.811 43.87C52.464 48.519 50.666 52.614 47.795 53.018C44.924 53.421 42.066 49.98 41.413 45.331ZM64.189 42.13C63.536 37.481 65.334 33.386 68.205 32.982C71.076 32.579 73.934 36.02 74.587 40.669C75.24 45.318 73.442 49.413 70.571 49.817C67.7 50.22 64.843 46.779 64.189 42.13Z';
  static const _solid = '<path fill-rule="evenodd" d="$_outline$_eyes"/>';
  static const _line =
      '<g fill="none" stroke="currentColor" stroke-linejoin="round" stroke-linecap="round">'
      '<path d="$_outline" stroke-width="6.5"/>'
      '<path d="M46 40.6l1.1 7.8M68.8 37.4l1.1 7.8" stroke-width="9"/></g>';

  @override
  Widget build(BuildContext context) => SvgPicture.string(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">'
    '${filled ? _solid : _line}</svg>',
    colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
    width: size,
    height: size,
    excludeFromSemantics: true,
  );
}
