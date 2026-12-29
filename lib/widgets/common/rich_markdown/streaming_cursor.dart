// 取材自 dsh-go@da7980270 app/lib/ui/common/streaming_cursor.dart
// 许可：AGPL-3.0（见 docs/DSH_GO_LICENSE）
// 本仓适配：去掉上游 theme/motion.dart 依赖，动效开关与时长改走 MotionHelper，尺寸与圆角走 PartnerChatMetrics，曲线改 Curves.easeInOut
// 原文件 SPDX：MIT

import 'package:flutter/material.dart';

import '../../../core/accessibility/motion_helper.dart';
import '../../../core/theme/partner_chat_metrics.dart';

/// 流式输出末尾的呼吸竖线光标。
///
/// 作为 `WidgetSpan`(`PlaceholderAlignment.middle`)嵌进正文末尾:跟着换行走,
/// 不破坏可选中性;固定宽度不随字体度量抖动;
/// 透明度 1.0 ↔ 0.25,周期 1s,比硬闪柔和,不和 token 刷新节奏打架。
///
/// [animate] 为 false 时定格在最亮的一帧(透明度 1.0)。宿主在正文还没真正
/// 开始增长时先定格,等首块增量到达再开始呼吸,免得空转的控制器一直排帧。
class StreamingCursor extends StatefulWidget {
  const StreamingCursor({
    super.key,
    this.color,
    this.width = PartnerChatMetrics.streamingCursorWidth,
    this.height = PartnerChatMetrics.streamingCursorHeight,
    this.animate = true,
  });

  /// 默认 `colorScheme.primary`。
  final Color? color;

  /// 竖线宽度。
  final double width;

  /// 建议取正文行高的 ~72%。
  final double height;

  /// 是否呼吸;false 时定格。
  final bool animate;

  @override
  State<StreamingCursor> createState() => _StreamingCursorState();
}

class _StreamingCursorState extends State<StreamingCursor> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: PartnerChatMetrics.streamingCursorBreath,
  );

  late final Animation<double> _opacity = _controller.drive(
    Tween<double>(begin: 1.0, end: 0.25).chain(CurveTween(curve: Curves.easeInOut)),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(StreamingCursor oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final bool reduced = !widget.animate || MotionHelper.shouldReduceMotion(context);
    // 减弱动效时把呼吸周期换成零时长常量，控制器直接定格，不再排帧。
    _controller.duration = reduced
        ? PartnerChatMetrics.streamingCursorReducedMotion
        : MotionHelper.effectiveDuration(context, PartnerChatMetrics.streamingCursorBreath);
    if (reduced) {
      _controller
        ..stop()
        ..value = 0;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Color color = widget.color ?? Theme.of(context).colorScheme.primary;
    return FadeTransition(
      opacity: _opacity,
      child: Container(
        width: widget.width,
        height: widget.height,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(PartnerChatMetrics.streamingCursorRadius),
        ),
      ),
    );
  }
}
