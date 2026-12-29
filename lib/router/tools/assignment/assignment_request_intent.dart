part of 'assignment_request_flow.dart';

/// 意图串 → 设计语义（契约 `02` §2.8；兼容 schema、wire 与历史驼峰三套写法）。
///
/// **旧值 `context_update` / `contextOnly` / `context-update` 一律按 `next_step` 处理**
/// （2026-12-11 裁定）：它们曾是「补上下文不打扰」，在运行中会被硬降级成排队，
/// 让纠正等整轮。现在没有第三种意图，也没有任何降级路径——历史调用与历史行
/// 落到同一条「插进它正在做的工作」。
RequestIntent? parseAssignmentIntent(String intent) {
  final String key = intent.trim();
  return switch (key) {
    'nextTurn' || 'next_turn' || 'next-turn' => RequestIntent.nextTurn,
    'intervene' ||
    'next_step' ||
    'next-step' ||
    'contextOnly' ||
    'context_update' ||
    'context-update' => RequestIntent.nextStep,
    _ => RequestIntent.tryParse(key),
  };
}
