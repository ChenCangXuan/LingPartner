import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import 'min_touch_target.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 发送按钮：空闲 / 处理中两态。
///
/// 源码级迁移自参考工程的 `MoliSendButton`（`features/moli/widgets/
/// moli_send_button.dart`，76 行），只做三件事：
/// 1. 去掉业务前缀（`Moli` → `App`），它属于通用组件而不是某个模块；
/// 2. 图标从 Material `Icons.*` 换 Lucide（全仓统一图标族）；
/// 3. 令牌口径换成 `context.shape`（参考工程取 `PaletteShape.of(context)`，
///    两者同义）。
///
/// ## 为什么必须用它，不能用 `IconButton.filled`
///
/// 修前伙伴对话页的发送按钮是 Material 3 的 `IconButton.filled`：尺寸、圆角、
/// 配色全部来自 Material 默认，**不读任何 Partner 令牌**——它是全仓唯一一个
/// 没被令牌化的主按钮，也是「拼凑感」最直接的一处。用户原话：「那个发送按钮
/// 甚至连居中都没做到」。
///
/// 本组件的三个硬约束（都是令牌化的）：
/// - 视觉尺寸 34×34（几何真源 `PartnerChatMetrics.sendButtonSize`）；
/// - 圆形操作与单行输入框同心；
/// - 命中区由 [MinTouchTarget] 撑到 48，视觉小、点得到。
///
/// ## 三态：**输入框有没有字**优先于「是不是在跑」
///
/// 这是 2026-12-01 修的一条硬规则（用户原话：「输入框没输入内容时，如果正在
/// 运行，就应该是停止按钮；输入了内容，就变成发送按钮」）：
///
/// | 有输入 | 处理中 | 渲染 |
/// |---|---|---|
/// | 有 | 任意 | **发送键**（箭头、主色实底、可点）——正在跑也发得出去 |
/// | 无 | 处理中且有 [onStop] | **停止键**（方块、危险色描边、可点） |
/// | 无 | 处理中但无 [onStop] | 发送中（不可点，不标 button） |
/// | 无 | 空闲 | 不可点（sinks 底 + 三级图标） |
///
/// 修前的判据是「处理中就只能是停止键」，于是出现「界面写着『发送即排队下一句』，
/// 但点下去只会停」这种文案与控件互相打脸的情况。
class AppSendButton extends StatelessWidget {
  /// 是否处于「处理中」态。
  final bool isProcessing;

  final VoidCallback onSend;

  /// 处理中时点击 = 停止。**为 null 表示当前没有取消能力**（见类文档）。
  final VoidCallback? onStop;

  /// 视觉尺寸：几何真源统一为 34dp 温润圆石（契约 08 §8.12）。
  static const double size = PartnerChatMetrics.sendButtonSize;

  /// 输入框里是否已有可发送内容。false 且非处理中时画 sinks 底 + 三级图标，
  /// 明确告诉用户「现在没有可发的东西」；默认 true 保持既有调用点不变。
  final bool hasInput;

  const AppSendButton({
    super.key,
    required this.isProcessing,
    required this.onSend,
    this.onStop,
    this.hasInput = true,
  });

  @override
  Widget build(BuildContext context) {
    // 三态的判定顺序就是本组件的全部规则，别把 hasInput 挪到后面：
    // 「有输入」必须压过「处理中」，否则又变回「只能停、不能发」。
    final bool canSend = hasInput;
    final bool canStop = !hasInput && isProcessing && onStop != null;
    final bool busyOnly = !hasInput && isProcessing && onStop == null;
    final bool enabled = canSend || canStop;
    final tokens = context.tokenColors;
    final Color background = canSend
        ? context.colorScheme.primary
        : canStop
        ? Colors.transparent
        : busyOnly
        ? context.colorScheme.primary.withValues(alpha: 0.35)
        : tokens.surfaceSunken;
    final Color iconColor = canSend
        ? context.colorScheme.onPrimary
        : canStop
        ? SemanticColors.errorOf(context)
        : busyOnly
        ? context.colorScheme.onPrimary
        : tokens.disabledWarmFg.withValues(alpha: 0.64);
    // 裸 GestureDetector 在语义树里不可见，且 28×28 达不到触屏最小命中区：
    // 必须同时补语义与 MinTouchTarget，两者都是组件的一部分而不是附加物。
    return Semantics(
      // 空闲态（含「没输入」）读作「发送」；只有真的在跑且停不了才读作「发送中」。
      label: canStop ? '停止生成' : (busyOnly ? '发送中' : '发送'),
      // 不可点时**不标 button**：读屏软件不该把一个点了没反应的控件
      // 报成按钮。
      button: enabled,
      child: MinTouchTarget(
        child: GestureDetector(
          onTap: canSend ? onSend : (canStop ? onStop : null),
          child: AnimatedContainer(
            duration: MotionHelper.effectiveDuration(
              context,
              const Duration(
                milliseconds: PartnerChatMetrics.sendButtonMorphMs,
              ),
            ),
            curve: Curves.easeInOut,
            width: AppSendButton.size,
            height: AppSendButton.size,
            decoration: smoothDecoration(
              // 有输入 → 主色实底（发送键，正在跑也一样）；
              // 无输入且能停 → 透明底 + 危险色描边（停止键）；
              // 无输入且不能停 → 主色淡底（读作「正在忙」，不是假按钮）；
              // 无输入且空闲 → sinks 底 + 三级图标。
              color: background,
              radius: context.shape.sendPebble,
              side: canStop
                  ? BorderSide(
                      color: SemanticColors.errorOf(context),
                      width: AppSpacing.quarter,
                    )
                  : BorderSide.none,
            ),
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 150),
              switchInCurve: Curves.easeOut,
              switchOutCurve: Curves.easeIn,
              transitionBuilder: (Widget child, Animation<double> animation) {
                return ScaleTransition(scale: animation, child: child);
              },
              child: Icon(
                canStop ? AppIcons.uncheckedSquare : AppIcons.arrowUp,
                key: ValueKey<bool>(canStop),
                size: AppIconSize.sm,
                color: iconColor,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
