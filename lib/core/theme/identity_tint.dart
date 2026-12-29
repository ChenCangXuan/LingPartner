import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// 内容身份色：来自业务数据、不是视觉决策的那一类颜色。
///
/// 设计令牌回答的是「这个面、这段文字该多深」，由设计决定；身份色回答的是
/// 「这条任务属于哪个清单」「这个分桶是哪一档」，由用户数据与业务分类决定。
/// 同一条任务在列表、日历、详情里必须是同一个颜色（内容语义），所以它不能
/// 由组件按令牌自选，只能由调用点把业务取到的色传进来。
///
/// 这个类型存在的唯一目的，是把上面这一种情况与「随手传一个颜色画样式」
/// 区分开：视觉参数禁用裸 `Color`（契约 08 §8.12），需要传内容色时必须写成
/// [IdentityTint]，调用点在代码里看得见这是一次身份传递而不是一次样式决定。
@immutable
class IdentityTint {
  const IdentityTint(this.color);

  /// 已解析好的业务色（清单色 / 分组色 / 分类色）。
  final Color color;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is IdentityTint &&
          runtimeType == other.runtimeType &&
          color == other.color;

  @override
  int get hashCode => color.hashCode;

  @override
  String toString() => 'IdentityTint($color)';
}
