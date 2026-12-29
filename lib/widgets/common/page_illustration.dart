import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';

/// 随包图稿目录。仅供用户主动选择的内容插图使用。
enum PageScene {
  daybreak('daybreak'),
  swallows('swallows'),
  openBook('open-book'),
  eveningFolios('evening-folios'),
  paperBoat('paper-boat'),
  lighthouse('lighthouse'),
  windmill('windmill'),
  bookCat('book-cat'),
  stargazer('stargazer'),
  teapot('teapot'),
  reedPen('reed-pen'),
  camellia('camellia'),
  flyingGeese('flying-geese'),
  riverMap('river-map'),
  readingLamp('reading-lamp'),
  mailCrane('mail-crane'),
  willowPavilion('willow-pavilion'),
  riverKite('river-kite'),
  lotusEgret('lotus-egret'),
  returningBoat('returning-boat'),
  riversideTram('riverside-tram'),
  approvalGate.calendar('approval-gate'),
  clarificationNote.calendar('clarification-note'),
  sealedDelivery.calendar('sealed-delivery'),
  overdueReturn.calendar('overdue-return'),
  todayLight.calendar('today-light'),
  weekSails.calendar('week-sails'),
  unscheduledPage.calendar('unscheduled-page'),
  trailSteps.calendar('trail-steps'),
  firstLight.calendar('first-light'),
  threeSails.calendar('three-sails'),
  moonCloud.calendar('moon-cloud'),
  pineSnow.calendar('pine-snow');

  const PageScene(this.file) : height = 72;
  const PageScene.calendar(this.file) : height = 40;
  final String file;
  final double height;
  String get asset => 'assets/illustrations/$file.svg';
}

/// 原画宽度为 160，按画幅保留高度。加载与换色不移动标题和点击区。
class PageIllustration extends StatelessWidget {
  static const titleWidth = 58.0;
  static const calendarWidth = 72.0;

  const PageIllustration(
    this.scene, {
    super.key,
    this.width = 64,
    this.paper,
    this.ink,
    this.sun,
    this.highlight,
  });

  final PageScene scene;
  final double width;
  final Color? paper;
  final Color? ink;
  final Color? sun;
  final Color? highlight;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    // 用户选用的封面只给图形内部的纸色着色，画布透明。
    final artPaper = paper ?? colors.surfaceBase;
    final artInk =
        ink ??
        _contrastTone(
          colors.textPrimary,
          artPaper,
          colors.surfaceLowest,
          colors.inverseSurface,
          minimum: _minimumArtInkContrast,
        );
    final artSun =
        sun ??
        _contrastTone(
          colors.primary,
          artPaper,
          colors.surfaceLowest,
          colors.inverseSurface,
          minimum: _minimumArtSunContrast,
        );
    final palette = _IllustrationColors(
      artInk,
      artPaper,
      artSun,
      highlight ?? Color.lerp(artPaper, artSun, .36)!,
    );
    final body = SizedBox(
      width: width,
      height: width * scene.height / 160,
      child: SvgPicture.asset(
        scene.asset,
        colorMapper: palette,
        excludeFromSemantics: true,
        errorBuilder: (context, error, trace) => Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: width * .22,
                height: AppSpacing.dividerWidth,
                child: ColoredBox(color: colors.dividerLine),
              ),
              Container(
                width: width * .11,
                height: width * .11,
                margin: EdgeInsets.symmetric(horizontal: width * .07),
                decoration: BoxDecoration(
                  color: colors.primary,
                  shape: BoxShape.circle,
                ),
              ),
              SizedBox(
                width: width * .22,
                height: AppSpacing.dividerWidth,
                child: ColoredBox(color: colors.dividerLine),
              ),
            ],
          ),
        ),
      ),
    );
    return IgnorePointer(child: ExcludeSemantics(child: body));
  }
}

const double _minimumArtInkContrast = 4.5;
const double _minimumArtSunContrast = 3.0;

Color _contrastTone(
  Color original,
  Color background,
  Color lightTarget,
  Color darkTarget, {
  required double minimum,
}) {
  if (_contrastRatio(original, background) >= minimum) return original;
  final Color target = background.computeLuminance() >= .5
      ? _furthestFrom(background, lightTarget, darkTarget)
      : _furthestFrom(background, darkTarget, lightTarget);
  var low = 0.0;
  var high = 1.0;
  for (var i = 0; i < 12; i++) {
    final middle = (low + high) / 2;
    if (_contrastRatio(Color.lerp(original, target, middle)!, background) >=
        minimum) {
      high = middle;
    } else {
      low = middle;
    }
  }
  return Color.lerp(original, target, high)!;
}

double _contrastRatio(Color a, Color b) {
  final double left = a.computeLuminance();
  final double right = b.computeLuminance();
  final double lighter = left > right ? left : right;
  final double darker = left > right ? right : left;
  return (lighter + .05) / (darker + .05);
}

Color _furthestFrom(Color background, Color first, Color second) {
  return _contrastRatio(first, background) >= _contrastRatio(second, background)
      ? first
      : second;
}

/// SVG 的四种原色分别标识墨、纸、印色与浅印色。按值比较使同色页面复用解析结果。
@immutable
class _IllustrationColors extends ColorMapper {
  const _IllustrationColors(this.ink, this.paper, this.primary, this.soft);
  final Color ink;
  final Color paper;
  final Color primary;
  final Color soft;

  @override
  Color substitute(
    String? id,
    String elementName,
    String attributeName,
    Color color,
  ) {
    return switch (color.toARGB32()) {
      0xff272321 => ink,
      0xfffaf8f5 => paper,
      0xffb04b30 => primary,
      0xffe8c4ad => soft,
      _ => color,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is _IllustrationColors &&
      other.ink == ink &&
      other.paper == paper &&
      other.primary == primary &&
      other.soft == soft;

  @override
  int get hashCode => Object.hash(ink, paper, primary, soft);
}
