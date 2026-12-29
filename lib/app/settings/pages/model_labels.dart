/// 「大脑与模型」页上的读文案：当前模型属于哪条渠道、哪个地区、什么强度、
/// 能不能看图。
///
/// 单独成文件是为了让这些判断只写一处：页面只负责摆放，文案与判定都在这里，
/// 改动时不必在长文件里找散落的字符串。
///
/// 三条不变量：
/// 1. 地区前缀原样保留，不按裸名合并；
/// 2. 看图能力三态如实说，不替上游下结论；
/// 3. 没存强度就说「由模型决定」，不编一个默认值。
library;

import '../../../core/config/router_model_config.dart';
import '../../../core/config/upstream_model_discovery.dart';

/// 渠道显示名：能对上渠道就用渠道名，否则一律「自己填的」。
String modelSourceLabel(
  RouterModelConfig? config,
  String? channelName,
) {
  if (config == null) return '还没选';
  if (channelName != null) return channelName;
  return '自己填的';
}

/// 渠道 + 地区：`Trae 池 · cn` / `WB · 未标地区`。
String modelChannelAndRegion(
  RouterModelConfig? config,
  String? channelName,
) {
  if (config == null) return '还没有选择模型';
  final String region = regionPrefixOf(config.defaultModelId) ?? '未标地区';
  return '${modelSourceLabel(config, channelName)} · $region';
}

/// 模型标识里的地区前缀；不像前缀就返回 null。
String? regionPrefixOf(String modelId) {
  final int colon = modelId.indexOf(':');
  if (colon <= 0 || colon == modelId.length - 1) return null;
  final String head = modelId.substring(0, colon);
  if (!RegExp(r'^[a-z][a-z0-9_-]{0,15}$').hasMatch(head)) return null;
  return head;
}

/// 看图能力：三态如实说，不替上游下结论。
String modelVisionLabel(RouterModelConfig? config) {
  if (config == null) return '还没选模型';
  return switch (config.imageInput) {
    ImageInputSupport.declared => '能看图',
    ImageInputSupport.unsupported => '只能读文字',
    ImageInputSupport.unknown => '看图能力未知',
  };
}

/// 强度：没存就说由模型决定。
String modelEffortLabel(RouterModelConfig? config) {
  if (config == null) return '还没选模型';
  final String? effort = config.reasoningEffort;
  if (effort == null || effort.isEmpty) return '由模型决定';
  return '强度 $effort';
}