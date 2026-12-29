import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../present/pack_paths.dart';
import '../../present/pack_validator.dart' show SeatViewport;
import '../../ui/partner/seat_viewport_frame.dart';
import 'partner_brand_mark.dart';

/// The same crop is used in the seat, the directory, and the identity editor.
/// A missing local asset never borrows a different person's image.
class CompanionPortrait extends StatelessWidget {
  const CompanionPortrait({
    super.key,
    required this.size,
    this.path,
    this.viewport,
    this.revision,
    this.missingLabel = '本机尚未安装这款形象',
  });
  final double size;
  final String? path, revision;
  final SeatViewport? viewport;
  final String missingLabel;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final file = path;
    Widget fallback() => Semantics(
      label: missingLabel,
      child: Center(
        child: FractionallySizedBox(
          widthFactor: .54,
          heightFactor: .54,
          child: FittedBox(
            child: PartnerBrandMark(filled: false, color: colors.iconSecondary),
          ),
        ),
      ),
    );
    return SizedBox.square(
      dimension: size,
      child: ClipOval(
        child: ColoredBox(
          color: colors.surfaceRaised,
          child: file == null || file.isEmpty
              ? fallback()
              : SeatViewportFrame.avatar(
                  size: size,
                  viewport: viewport,
                  child: Image(
                    image: packImageProvider(file, revision: revision),
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => fallback(),
                  ),
                ),
        ),
      ),
    );
  }
}
