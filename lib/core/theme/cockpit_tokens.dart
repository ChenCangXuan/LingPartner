/// DSHPartner 2.0 对话准备态、在途事项横条、引用胶囊与掌控看板设计令牌。
///
/// 集中收容 `2.0` 新增 UI 几何与动效参数（位于 `lib/core/theme/` 令牌层），
/// 供后续对话层与掌控看板视图零字面量引用，满足 `check_design_tokens.py` 纪律。
library;

import 'package:flutter/material.dart';

import 'app_radius.dart';
import 'app_spacing.dart';
import 'partner_chat_metrics.dart';
import 'partner_token_colors.dart';

/// 准备态三点呼吸占位气泡（`PartnerPreparingBubble`）的几何与动效令牌。
abstract final class PartnerPreparingBubbleTokens {
  /// 占位胶囊宽度（dp）。
  static const double width = 68;

  /// 占位胶囊高度（dp）。
  static const double height = 38;

  /// 占位胶囊圆角（与常规助手气泡保持一致）。
  static const double radius = PartnerChatMetrics.bubbleRadius;

  /// 占位胶囊细描边宽度（dp）。
  static const double borderWidth = AppSpacing.hairline;

  /// 呼吸圆点个数。
  static const int dotCount = 3;

  /// 单个呼吸圆点直径（dp）。
  static const double dotDiameter = 6.5;

  /// 相邻圆点之间的水平间距（dp）。
  static const double dotSpacing = AppSpacing.s1_5;

  /// 正弦上下起伏振幅（dp）。
  static const double bounceAmplitude = 3.5;

  /// 单次呼吸周期（毫秒）。
  static const int cycleDurationMs = 1100;

  /// 单次呼吸周期时长对象。
  static const Duration cycleDuration = Duration(milliseconds: cycleDurationMs);

  /// 相邻圆点之间的相位差（毫秒）。
  static const int phaseOffsetMs = 180;

  /// 相邻圆点之间的相位差时长对象。
  static const Duration phaseOffset = Duration(milliseconds: phaseOffsetMs);

  /// 呼吸圆点最小透明度。
  static const double minOpacity = 0.28;

  /// 呼吸圆点最大透明度。
  static const double maxOpacity = 0.92;

  /// 首字到达时从占位胶囊展开为流式气泡的过渡时长。
  static const Duration morphDuration = Duration(milliseconds: 220);
}

/// 在运会话清单面板（`PartnerActiveSessionPanel`）的几何令牌。
abstract final class ActiveSessionPanelTokens {
  /// 面板宽度上限（dp）。实际宽度取它与「屏宽 - [sideInset]」的较小者。
  static const double maxWidth = 320;

  /// 面板左右留白总和（dp）：贴左展开时左侧占一半，右侧留另一半。
  static const double sideInset = 32;

  /// 面板最大高度占屏比。
  static const double maxHeightFraction = 0.62;

  /// 面板圆角（浮层族 24dp 超椭圆，与全站弹层与底部面板同源）。
  static const double radius = 24;

  /// 四色状态点直径（dp）。
  static const double statusDotSize = 6;

  /// 运行态径向渐变光晕外径（dp）：6dp 实心核心向外自然柔光衰减至 0。
  static const double runningHaloDiameter = 16;

  /// 会话行最小高度（dp）。
  static const double rowMinHeight = 52;

  /// 已读态装饰元素（状态点、胶囊）的不透明度。
  ///
  /// 已读不再整卡/整行降透明度：那会把标题与正文压到 2.x:1。改为只压装饰元素，
  /// 四种语义色在浅色与深色卡底上的对比度仍不低于 3:1；文字改走
  /// [ReadStateColors] 的降一档配色，主动作按钮保持主色可点。
  static const double readStateTintOpacity = 0.85;

  /// 顶栏左槽角标直径（dp）。
  static const double badgeDotSize = 6;

  /// 面板内元素间距（dp）。
  static const double gap = AppSpacing.sm;

  /// 面板描边宽度（dp）。
  static const double borderWidth = AppSpacing.hairline;
}
/// 事项引用胶囊（输入框上方与气泡内引用头）的几何令牌。
abstract final class ContextAnchorChipTokens {
  /// 左侧主题强调竖条宽度（dp）。
  static const double accentBarWidth = 3;

  /// 左侧主题强调竖条最小高度（dp）。
  static const double accentBarHeight = 20;

  /// 左侧主题强调竖条圆角（dp）。
  static const double accentBarRadius = AppRadius.quarter;

  /// 输入框上方引用胶囊圆角（dp）。
  static const double radius = AppRadius.panelLg;

  /// 用户消息气泡内嵌引用头圆角（dp）。
  static const double inlineBubbleRadius = AppRadius.panel;

  /// 输入框上方引用胶囊左内边距（dp）。
  static const double padLeft = AppSpacing.s2_5;

  /// 输入框上方引用胶囊右内边距（dp，为关闭钮留出贴边空间）。
  static const double padRight = AppSpacing.xs;

  /// 输入框上方引用胶囊垂直内边距（dp）。
  static const double padV = AppSpacing.s1_5;

  /// 气泡内嵌引用头水平内边距（dp）。
  static const double inlinePadH = AppSpacing.sm;

  /// 气泡内嵌引用头垂直内边距（dp）。
  static const double inlinePadV = AppSpacing.xs;

  /// 强调条、文本区与关闭钮之间的间距（dp）。
  static const double gap = AppSpacing.sm;

  /// 右侧关闭钮触控区边长（dp，对齐顶栏单钮舒适热区）。
  static const double closeTouchTarget = 44;

  /// 关闭图标绘制尺寸（dp）。
  static const double closeIconSize = 16;

  /// 胶囊边框宽度（dp）。
  static const double borderWidth = AppSpacing.hairline;
}

/// 掌控看板（Work-First 驾驶舱）区块、卡片、凭证胶囊与顶栏切换控件令牌。
abstract final class CockpitCardTokens {
  // ----------------------------------------------------------
  // 区块与卡片骨架
  // ----------------------------------------------------------

  /// 掌控看板四大注意力分区之间的纵向间距（dp）。
  static const double sectionGap = AppSpacing.lg;

  /// 分区标题与该区首张卡片之间的纵向间距（dp）。
  static const double sectionHeaderGap = AppSpacing.sm;

  /// 同分区内卡片之间的纵向间距（dp）。
  static const double cardGap = AppSpacing.s2_5;

  /// 掌控卡片圆角（dp）。
  static const double cardRadius = AppRadius.panelLg;

  /// 掌控卡片水平内边距（dp）。
  static const double cardPadH = AppSpacing.md;

  /// 掌控卡片垂直内边距（dp）。
  static const double cardPadV = AppSpacing.md;

  /// 掌控卡片边框宽度（dp）。
  static const double cardBorderWidth = AppSpacing.hairline;

  // ----------------------------------------------------------
  // 来源与状态徽标
  // ----------------------------------------------------------

  /// 徽标圆角（dp）。
  static const double badgeRadius = AppRadius.xl;

  /// 徽标高度（dp）。
  static const double badgeHeight = 22;

  /// 徽标水平内边距（dp）。
  static const double badgePadH = AppSpacing.sm;

  /// 徽标垂直内边距（dp）。
  static const double badgePadV = AppSpacing.half;

  // ----------------------------------------------------------
  // 成果凭证胶囊（Proof Chip）
  // ----------------------------------------------------------

  /// 成果凭证胶囊高度（dp）。
  static const double proofChipHeight = 28;

  /// 成果凭证胶囊圆角（dp）。
  static const double proofChipRadius = AppRadius.panel;

  /// 成果凭证胶囊水平内边距（dp）。
  static const double proofChipPadH = AppSpacing.s2_5;

  /// 成果凭证胶囊垂直内边距（dp）。
  static const double proofChipPadV = AppSpacing.xs;

  /// 凭证胶囊内部图标与文字间距，以及胶囊间排布间距（dp）。
  static const double proofChipGap = AppSpacing.s1_5;

  /// 凭证胶囊左侧图标尺寸（dp）。
  static const double proofChipIconSize = 14;

  /// 单个凭证胶囊宽度上限（避免超长路径撑破单行）。
  static const double proofChipMaxWidth = 220;

  // ----------------------------------------------------------
  // 卡片动作行（含「问伙伴」胶囊钮）
  // ----------------------------------------------------------

  /// 卡片底部操作按钮可视最小高度（dp）。
  static const double actionMinHeight = 40;

  /// 卡片操作按钮触控热区高度（dp，满足 48dp 舒适触控区要求）。
  static const double actionTouchHeight = 48;

  /// 操作按钮之间的水平间距（dp）。
  static const double actionGap = AppSpacing.sm;

  /// 操作按钮圆角（dp）。
  static const double actionRadius = AppRadius.panel;

  /// 操作按钮水平内边距（dp）。
  static const double actionPadH = AppSpacing.md;

  /// 动作条图标钮的可视边长（dp）。
  static const double actionIconSize = 36;

  /// 动作条图标钮的命中区边长（dp，满足 48dp 舒适触控区要求）。
  static const double actionTouchSize = 48;

  /// 动作条上的状态点直径（dp）。
  static const double actionStatusDotSize = 6;

  // ----------------------------------------------------------
  // 顶栏居中分段胶囊 `[ 掌控 | 清单 ]`
  // ----------------------------------------------------------

  /// 分段切换胶囊最小宽度（dp）。
  static const double modeSwitchMinWidth = 136;

  /// 分段切换胶囊最大宽度（dp，留足顶栏左右 44dp 按钮安全边距）。
  static const double modeSwitchMaxWidth = 188;

  /// 分段切换胶囊整体高度（dp，舒适居中于 56dp 顶栏）。
  static const double modeSwitchHeight = 36;

  /// 分段切换胶囊外框与选中滑块圆角（全圆角药丸形）。
  static const double modeSwitchRadius = AppRadius.full;

  /// 选中滑块相对外框的内缩边距（dp）。
  static const double modeSwitchInset = AppSpacing.s0_75;

  /// 单个分段标签水平内边距（dp）。
  static const double modeSwitchSegmentPadH = AppSpacing.md;

  /// 分段切换滑块动画时长。
  static const Duration modeSwitchDuration = Duration(milliseconds: 180);
}

/// 已读态文字配色：标题降一档到 textSecondary、正文与次级文字降一档到 textTertiary。
///
/// 实测浅色卡底 #FBF7EE 上 textSecondary 9.10:1、textTertiary 5.65:1；
/// 深色卡底 #374551 上分别 6.07:1 与 5.18:1，均高于 4.5:1。
extension ReadStateColors on PartnerTokenColors {
  /// 已读卡标题色。
  Color get readTitleColor => textSecondary;

  /// 已读卡正文与次级文字色。
  Color get readBodyColor => textTertiary;
}