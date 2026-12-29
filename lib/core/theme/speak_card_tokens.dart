/// 阅读用在场气泡：只消费当前调色板。角色决定内容与动效，不决定配色。
library;

import 'dart:ui';

import 'app_spacing.dart';
import 'geometry_scale.dart';
import 'palette/oklch.dart';
import 'partner_token_colors.dart';
import 'partner_typography.dart';

abstract final class SpeakCardTheme {
  /// Android 前台服务可先于引擎启动；不随调色板变化的部分静态镜像，
  /// 由 speak_card_theme_test 逐项核对，避免每帧重发尺寸。
  static const Map<String, double> metrics = {
    'CARD_RADIUS_DP': kShapeOverlay,
    'CARD_STROKE_DP': AppSpacing.hairline,
    'PAD_X_DP': AppSpacing.lg + AppSpacing.half,
    'PAD_X_NARROW_DP': AppSpacing.lg,
    'NOTCH_DEPTH_DP': AppSpacing.xxl - AppSpacing.half,
    'NOTCH_FLOOR_DP': AppSpacing.space12 * 2 + AppSpacing.half,
    'NOTCH_RISE_DP': AppSpacing.space12,
    'NAME_TEXT_SP': PartnerTypography.bodyMedium,
    'EYEBROW_TEXT_SP': PartnerTypography.caption,
    'HEADER_GAP_DP': AppSpacing.sm,
    'BODY_TOP_GAP_DP': AppSpacing.md,
    'BODY_TEXT_SP': PartnerTypography.bodyLarge,
    'WAKE_BODY_TEXT_SP': PartnerTypography.titleLarge,
    'PARAGRAPH_GAP_DP': AppSpacing.s2_5,
    'QUOTE_PAD_X_DP': AppSpacing.md,
    'QUOTE_TEXT_SP': PartnerTypography.bodyMedium,
    'QUOTE_TEXT_INSET_DP': AppSpacing.xxl,
    'QUOTE_PAD_Y_DP': AppSpacing.s2_5,
    'QUOTE_RADIUS_DP': kShapeCard + kShapeNestingStep,
    'QUOTE_GAP_DP': AppSpacing.md,
    'CHIP_TEXT_SP': PartnerTypography.bodyMedium,
    'ACTION_VISUAL_HEIGHT_DP': AppSpacing.dateFieldRowHeight,
    'ACTION_TOUCH_HEIGHT_DP': AppSpacing.space12,
    'ACTION_RADIUS_DP': kShapeCard + kShapeNestingStep,
    'ACTION_GAP_DP': AppSpacing.buttonGap,
    'ACTION_TEXT_SP': PartnerTypography.bodyMedium,
    'ACTION_TOP_GAP_DP': AppSpacing.md,
    'CARD_BOTTOM_DP': AppSpacing.md,
    'NOTCH_RISE_WAKE_DP': AppSpacing.space12,
    'NOTCH_RISE_NARROW_DP': AppSpacing.xxl,
    'NOTCH_RISE_LANDSCAPE_DP': AppSpacing.xxl,
    'LEAD_TEXT_SP': PartnerTypography.titleLarge,
    'WAKE_FACT_TEXT_SP': PartnerTypography.button,
    'QUOTE_MARK_DP': AppSpacing.md,
    'ACTION_PAD_Y_DP': AppSpacing.s1_5,
    'ACTION_EDGE_DP': AppSpacing.xs,
  };

  static Color _solid(Color fg, Color bg) =>
      Color(Color.alphaBlend(fg, bg).toARGB32());

  static Color _mix(Color base, Color tone, double strength) =>
      Color(Color.lerp(base, tone, strength)!.toARGB32());

  /// 以最终像素（含透明叠底、8 位取整）为准，不用色名推测对比度。
  static Color _read(Color value, Color bg) {
    final fg = _solid(value, bg);
    if (Oklch.contrastRatio(fg, bg) >= 4.5) return fg;
    final corrected = Oklch.clampToContrast(
      base: Oklch.fromColor(fg), background: bg, minRatio: 4.55,
    );
    if (corrected != null) {
      final ink = Color(Oklch.toColor(corrected).toARGB32());
      if (Oklch.contrastRatio(ink, bg) >= 4.5) return ink;
    }
    // 极端自定义中间灰可能需要反转文字亮度。两极都取原色的无彩极限。
    final ink = Oklch.fromColor(fg);
    final low = Oklch.toColor(OklchColor(0, 0, ink.h));
    final high = Oklch.toColor(OklchColor(1, 0, ink.h));
    return Oklch.contrastRatio(low, bg) >= 4.5 ? low : high;
  }

  static Color _quote(Color paper, Color sunken, Color ink) {
    // 引文只下一档。保留当前纸面的冷暖；浅色和深色共用一条层次规则。
    final tone = Oklch.contrastRatio(paper, sunken) >= 1.10 ? sunken : ink;
    if (Oklch.contrastRatio(paper, tone) <= 1.18) return tone;
    var low = 0.0;
    var high = 1.0;
    for (var i = 0; i < 9; i++) {
      final mid = (low + high) / 2;
      if (Oklch.contrastRatio(paper, _mix(paper, tone, mid)) < 1.12) {
        low = mid;
      } else {
        high = mid;
      }
    }
    return _mix(paper, tone, high);
  }

  static Map<String, Color> palette(PartnerTokenColors t) {
    final paper = _solid(t.surfaceCard, t.surfaceBase.withValues(alpha: 1));
    final ink = _read(t.textPrimary, paper);
    final secondary = _solid(t.textSecondary, paper);
    final sunken = _solid(t.surfaceSunken, paper);
    final quote = _quote(paper, sunken, ink);
    final quoteInk = _read(_mix(secondary, ink, .18), quote);
    final primary = _solid(t.pillFilterSelectedBg, paper);
    final ghost = _solid(t.pillFilterBg, paper);
    return {
      'speakPaper': paper,
      'speakBorder': _solid(t.borderHairline, paper),
      'speakInk': ink,
      'speakMeta': _read(_mix(secondary, paper, .12), paper),
      'speakRule': _solid(t.dividerSubtle, paper),
      'speakQuote': quote,
      'speakRail': _mix(quote, quoteInk, .51),
      'speakQuoteInk': quoteInk,
      'speakTime': _read(t.primary, paper),
      'speakPrimary': primary,
      'speakOnPrimary': _read(t.pillFilterSelectedFg, primary),
      'speakSecondary': ghost,
      'speakOnSecondary': _read(ink, ghost),
      'speakCode': Oklch.contrastRatio(ink, sunken) >= 4.5 &&
              Oklch.contrastRatio(quoteInk, sunken) >= 4.5
          ? sunken
          : const Color(0x00000000),
    };
  }
}
