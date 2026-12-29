import 'app_icon_size.dart';
import 'app_spacing.dart';

/// Hub 行条目几何令牌（v3 重构收敛）。
///
/// 原 HubEntryTokens(16/10) 与 CompactHubEntryTokens(12/8) 两套密度收敛为一套：
/// 行高统一 48、左图标 20、标题 14、右值 12、chevron 16（方案 §3.1）。
/// 文字颜色与字号由组件层从 textTheme/token 取，这里只管几何。
class HubEntryTokens {
  HubEntryTokens._();

  /// 行高下限。
  ///
  /// 方案原写「高 48」，但 HubEntry 是**双行**结构（标题 14 + 副标题 12，
  /// 见 `HubEntry`），仅文字就约 34px，加 paddingV 20 后需要
  /// 54px+。48 只对单行条目成立。
  ///
  /// 裁决（2026-10-28）：保留双行信息设计，行高下限提到 56，按内容自适应。
  /// 副标题是「这个入口做什么」的说明，删掉会让设置页退回纯标题列表，
  /// 与「信息抱团」的验收标准相反。
  static const double rowHeight = 56.0;

  static const double iconSize = AppIconSize.lg;            // 20
  static const double iconContainerSize = 28.0;
  static const double paddingH = AppSpacing.lg;             // 16
  /// 行高 56 ≈ 上下 padding 各 10 + 双行内容 36。
  static const double paddingV = 10.0;
  static const double iconTextGap = AppSpacing.s2_5;        // 10
  static const double trailingGap = AppSpacing.sm;          // 8

  /// 标题字号（uiBase）。
  static const double titleFontSize = 14.0;

  /// 右值字号（uiSmall）。
  static const double trailingValueFontSize = 12.0;

  /// chevron 图标尺寸。
  static const double chevronSize = AppIconSize.sm;         // 16

  /// 行间分隔线厚度。
  ///
  /// 转发到 [AppSpacing.dividerWidth]：2026-11-11 起分隔线厚度是全站令牌，
  /// 不再是 hub 卡片私有值。保留这个同名入口，是为了让旧工程搬来的
  /// 调用点（HubSectionCard 形态）逐字可用，且两处永远同一个数。
  static const double dividerWidth = AppSpacing.dividerWidth;  // 0.5

  /// 行间分隔线左右内缩（与行水平 padding 对齐）。
  static const double dividerIndent = AppSpacing.dividerIndent;  // 16
}

/// 兼容 shim：原双密度入口统一收敛到单一密度（v3 §3.1）。
///
/// `resolve(bool compact)` 的 compact 参数不再改变几何，两套取值逐字段相等；
/// 保留签名让 4 处既有调用点（hub_entry / hub_toggle_entry / readiness_entry）
/// 零改动过渡，后续由调用点清理任务移除。
class HubTokens {
  final double iconSize;
  final double iconContainerSize;
  final double paddingH;
  final double paddingV;
  final double iconTextGap;
  final double trailingGap;

  const HubTokens({
    required this.iconSize,
    required this.iconContainerSize,
    required this.paddingH,
    required this.paddingV,
    required this.iconTextGap,
    required this.trailingGap,
  });

  static HubTokens resolve(bool compact) => const HubTokens(
        iconSize: HubEntryTokens.iconSize,
        iconContainerSize: HubEntryTokens.iconContainerSize,
        paddingH: HubEntryTokens.paddingH,
        paddingV: HubEntryTokens.paddingV,
        iconTextGap: HubEntryTokens.iconTextGap,
        trailingGap: HubEntryTokens.trailingGap,
      );
}
