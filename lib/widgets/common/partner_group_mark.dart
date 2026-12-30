import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import 'partner_brand_mark.dart';

/// 两个伙伴共用原来的轮廓。剪掉后排遮挡部分，让间隙透出所在行的背景。
class PartnerGroupMark extends StatelessWidget {
  const PartnerGroupMark({super.key, this.size = 28, this.selected = false});

  final double size;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final side = size * .68;
    return SizedBox.square(
      dimension: size,
      child: Stack(
        children: [
          ClipPath(
            clipper: const _BackPartnerClipper(),
            child: PartnerBrandMark(
              filled: selected,
              color: selected ? colors.textPrimary : colors.textSecondary,
              size: side,
            ),
          ),
          Align(
            alignment: Alignment.bottomRight,
            child: PartnerBrandMark(
              filled: true,
              color: colors.textPrimary,
              size: side,
            ),
          ),
        ],
      ),
    );
  }
}

final class _BackPartnerClipper extends CustomClipper<Path> {
  const _BackPartnerClipper();

  @override
  Path getClip(Size size) {
    final d = size.shortestSide;
    final overlap = Rect.fromLTWH(d * .465, d * .465, d, d);
    return Path.combine(
      PathOperation.difference,
      Path()..addRect(Offset.zero & size),
      Path()..addOval(overlap),
    );
  }

  @override
  bool shouldReclip(_BackPartnerClipper oldClipper) => false;
}
