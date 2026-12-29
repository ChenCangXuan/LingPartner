import 'package:flutter/material.dart';

import '../../business/notes/note_cover_preferences.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import 'app_overflow_menu.dart';
import 'page_illustration.dart';

/// 可选题画的稳定对应；只允许使用这些已随包的原件。
PageScene noteCoverScene(NoteCoverArt art) => switch (art) {
  NoteCoverArt.lotusEgret => PageScene.lotusEgret,
  NoteCoverArt.riverKite => PageScene.riverKite,
  NoteCoverArt.willowPavilion => PageScene.willowPavilion,
  NoteCoverArt.returningBoat => PageScene.returningBoat,
};

String noteCoverLabel(NoteCoverArt art) => switch (art) {
  NoteCoverArt.lotusEgret => '荷塘白鹭',
  NoteCoverArt.riverKite => '纸鸢',
  NoteCoverArt.willowPavilion => '江亭',
  NoteCoverArt.returningBoat => '桥下归舟',
};

NoteCoverArt? noteCoverArtForScene(PageScene scene) {
  for (final NoteCoverArt art in NoteCoverArt.values) {
    if (noteCoverScene(art) == scene) return art;
  }
  return null;
}

/// 封面只取当前笔记实际使用的日期，按用户本地时区显示。
String noteCoverDateLabel(DateTime date) {
  final DateTime local = date.toLocal();
  return '${local.year}年${local.month}月${local.day}日';
}

/// 题字与封皮有足够明度差，墨线同时衬得住封皮、白鹭和日轮。
/// 浅色从纸色起算，深色沿用同一套主题的墨色。
@immutable
final class NoteCoverPalette {
  const NoteCoverPalette({
    required this.paper,
    required this.ink,
    required this.artInk,
    required this.artPaper,
    required this.artSun,
    required this.artAccent,
  });

  final Color paper;
  final Color ink;
  final Color artInk;
  final Color artPaper;
  final Color artSun;
  final Color artAccent;

  factory NoteCoverPalette.fromTokens(PartnerTokenColors colors) {
    final Color inverse = colors.inverseSurface;
    final Color onInverse = colors.onInverseSurface;
    final bool inverseIsLight =
        inverse.computeLuminance() >= onInverse.computeLuminance();
    final Color lightPaper = inverseIsLight ? inverse : onInverse;
    final Color darkInk = inverseIsLight ? onInverse : inverse;

    // 题字只叠在封皮上，墨线还会穿过日轮和白鹭。二者须分开取色。
    // 极暗的自选色仅提亮到能印清一笔深墨，保留用户选的色相。
    final deepestInk = HSLColor.fromColor(darkInk).withLightness(.04).toColor();
    final base = _contrastTone(
      Color.alphaBlend(colors.primary, colors.surfaceBase),
      lightPaper,
      against: deepestInk,
      minimum: minArtContrast,
    );
    final useLight =
        contrastRatio(lightPaper, base) >= contrastRatio(darkInk, base);
    final ink = useLight ? lightPaper : darkInk;
    final paper = _contrastTone(
      base,
      useLight ? darkInk : lightPaper,
      against: ink,
      minimum: minTextContrast,
    );
    final contour = _contrastTone(
      darkInk,
      deepestInk,
      against: paper,
      minimum: minArtContrast,
    );
    final ivory = _contrastTone(
      lightPaper,
      darkInk,
      against: paper,
      minimum: 1.32,
    );
    return NoteCoverPalette(
      paper: paper,
      ink: ink,
      artInk: contour,
      artPaper: ivory,
      artSun: ivory,
      artAccent: Color.lerp(ivory, paper, .36)!,
    );
  }

  static Color _contrastTone(
    Color original,
    Color target, {
    required Color against,
    required double minimum,
  }) {
    if (contrastRatio(original, against) >= minimum) return original;
    double low = 0;
    double high = 1;
    for (var i = 0; i < 12; i++) {
      final middle = (low + high) / 2;
      if (contrastRatio(Color.lerp(original, target, middle)!, against) >=
          minimum) {
        high = middle;
      } else {
        low = middle;
      }
    }
    return Color.lerp(original, target, high)!;
  }

  static const double minTextContrast = 4.5;
  static const double minArtContrast = 3;

  static double contrastRatio(Color a, Color b) {
    final double left = a.computeLuminance();
    final double right = b.computeLuminance();
    final double lighter = left > right ? left : right;
    final double darker = left > right ? right : left;
    return (lighter + .05) / (darker + .05);
  }
}

/// 可复用的笔记封面。桌面与手机共用同一组件，调用方决定宽度和动作区。
class NoteCover extends StatelessWidget {
  const NoteCover({
    super.key,
    required this.title,
    required this.kindLabel,
    required this.date,
    required this.art,
  });

  final String title;
  final String kindLabel;
  final DateTime date;
  final NoteCoverArt art;

  static const double artAspectRatio = 160 / 72;

  @override
  Widget build(BuildContext context) {
    final NoteCoverPalette palette = NoteCoverPalette.fromTokens(
      context.tokenColors,
    );
    final String resolvedTitle = title.trim().isEmpty ? '未命名笔记' : title;
    final String dateLabel = noteCoverDateLabel(date);
    final BorderRadius radius = BorderRadius.circular(context.shape.radiusXs);
    return DecoratedBox(
      decoration: BoxDecoration(color: palette.paper, borderRadius: radius),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          AppSpacing.md,
          AppSpacing.lg,
          AppSpacing.md,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: palette.ink,
                    width: AppSpacing.dividerWidth,
                  ),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.only(top: AppSpacing.sm),
                child: Row(
                  children: <Widget>[
                    ExcludeSemantics(
                      child: Container(
                        width: AppSpacing.s1_5,
                        height: AppSpacing.s1_5,
                        decoration: BoxDecoration(
                          color: palette.ink,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s1_5),
                    Expanded(
                      child: Text(
                        '$kindLabel · $dateLabel',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PartnerTypography.monoNum(
                          palette.ink,
                          size: PartnerTypography.caption,
                          weight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            _NoteCoverTitle(title: resolvedTitle, color: palette.ink),
            const SizedBox(height: AppSpacing.lg),
            AspectRatio(
              aspectRatio: artAspectRatio,
              child: LayoutBuilder(
                builder: (BuildContext context, BoxConstraints constraints) =>
                    PageIllustration(
                      noteCoverScene(art),
                      width: constraints.maxWidth,
                      ink: palette.artInk,
                      paper: palette.artPaper,
                      sun: palette.artSun,
                      highlight: palette.artAccent,
                    ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NoteCoverTitle extends StatefulWidget {
  const _NoteCoverTitle({required this.title, required this.color});

  final String title;
  final Color color;

  @override
  State<_NoteCoverTitle> createState() => _NoteCoverTitleState();
}

class _NoteCoverTitleState extends State<_NoteCoverTitle> {
  final GlobalKey<TooltipState> _tooltipKey = GlobalKey<TooltipState>();

  static const List<double> _sizes = <double>[
    PartnerTypography.display,
    PartnerTypography.h1,
    PartnerTypography.h2,
    PartnerTypography.h3,
  ];
  static const int _maxLines = 3;

  @override
  Widget build(BuildContext context) {
    final TextScaler scaler = MediaQuery.textScalerOf(context);
    final TextDirection direction = Directionality.of(context);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        TextStyle style = _style(context, _sizes.last);
        bool overflows = true;
        for (final double size in _sizes) {
          final TextStyle candidate = _style(context, size);
          final TextPainter painter = TextPainter(
            text: TextSpan(text: widget.title, style: candidate),
            textDirection: direction,
            textScaler: scaler,
            maxLines: _maxLines,
          )..layout(maxWidth: constraints.maxWidth);
          final bool fits = !painter.didExceedMaxLines;
          painter.dispose();
          style = candidate;
          if (fits) {
            overflows = false;
            break;
          }
        }
        final Widget content = SelectionArea(
          contextMenuBuilder: AppTextSelectionMenu.region,
          child: Semantics(
            header: true,
            child: Text(
              widget.title,
              maxLines: _maxLines,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
        );
        if (!overflows) return content;
        return Listener(
          onPointerUp: (_) => _tooltipKey.currentState?.ensureTooltipVisible(),
          child: Tooltip(
            key: _tooltipKey,
            message: widget.title,
            triggerMode: TooltipTriggerMode.manual,
            excludeFromSemantics: true,
            child: content,
          ),
        );
      },
    );
  }

  TextStyle _style(BuildContext context, double size) => PartnerTypography
      .readingTitle
      .copyWith(fontSize: size, color: widget.color);
}
