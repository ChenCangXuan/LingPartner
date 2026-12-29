part of 'partner_packs_page.dart';

Widget _buildAvatar(
  BuildContext context,
  String? filePath,
  String? networkUrl,
  String title,
  PartnerTokenColors tokens, {
  SeatViewport? viewport,
  ImageProvider<Object>? fixedPreview,
}) {
  Widget inner;
  if (filePath != null && filePath.isNotEmpty) {
    inner = SeatViewportFrame.circle(
      size: AppSpacing.space12,
      viewport: viewport,
      child: Image(
        image: fixedPreview ?? FileImage(File(filePath)),
        fit: BoxFit.cover,
        gaplessPlayback: fixedPreview == null,
        errorBuilder: (_, _, _) => const SizedBox.shrink(),
      ),
    );
  } else if (networkUrl != null && networkUrl.isNotEmpty) {
    inner = SeatViewportFrame.circle(
      size: AppSpacing.space12,
      viewport: viewport,
      child: Image.network(
        networkUrl,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => const SizedBox.shrink(),
      ),
    );
  } else {
    inner = _fallbackAvatar(context, title, tokens);
  }
  return SizedBox(
    width: AppSpacing.space12,
    height: AppSpacing.space12,
    child: ClipOval(
      child: ColoredBox(color: tokens.primaryTint1, child: inner),
    ),
  );
}

Widget _fallbackAvatar(BuildContext context, String title, PartnerTokenColors tokens) {
  final String initial = title.trim().isNotEmpty
      ? title.trim().characters.first
      : '伙';
  return Center(
    child: Text(
      initial,
      style: Theme.of(context).textTheme.titleMedium
          ?.copyWith(color: tokens.primaryText, fontWeight: FontWeight.w600),
    ),
  );
}
