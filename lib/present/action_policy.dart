/// 动作可用性判据：**唯一**的「这条动作能不能上屏」判定处（批 IDLE-LAND；设计 §4）。
///
/// ## 为什么单独成文件
///
/// 拒绝规则一旦散在候选表、抽取器、语义池、协调器各判一次，分叉是**安静的**：
/// 某条动作在 A 处被放过、在 B 处被拦下，用户看到的是「偶尔跑一下」或
/// 「戳一下没反应」，日志里什么都不会说。所以判据只有这一份实现，
/// 五条取用路径（候选表过滤 / 语义池抽取 / 点名 / 语义线索 / 抽取器入口）
/// 全部调它（设计 §4.5 的 A–E）。
///
/// ## 移动类：或关系，宁误杀不放过（设计 §4.3）
///
/// 两条判据是**或**关系，不是与：
///
/// 1. 包内字段 `category == '移动'`——包作者写下的语义事实；
/// 2. 动作 id 前缀 `act_move_`——工程侧的命名约定。
///
/// 为什么是或：两条来源都可能缺。仓内包（`assets/pets/dafeiyu-core`）的
/// `extraAnimations` 条目没有 `category` 字段，只有前缀能拦；外部包可能
/// 换了命名但保留了语义字段。任一条成立就拒绝，最坏后果是漏掉一条本来
/// 可播的移动动作（用户看到的是「少一条」），而放过一条的后果是角色在
/// 席位上凭空跑动（用户看到的是「坏了」）。
///
/// **禁止的三件事**（设计 §4.3 明确否决）：
/// - 不用 `label` 子串匹配——`act_daily_brush_teeth`（刷牙）、
///   `act_play_swing`（荡秋千）的 label 里都可能出现「移动」类的字眼；
/// - 不用 `category` 模糊匹配（`contains('动')` 会命中「小动作」「情绪反应」）；
/// - 不只按 `loop` 排除——六槽、`act_dance_*`、`act_play_rocking_horse`
///   都是循环，排除循环会连带杀掉一半正常动作。
///
/// ## 不排除的边界（设计 §4.4）
///
/// `act_play_swing` / `act_play_rocking_horse` / `act_drag_suspend` /
/// `act_play_animals_orbit` / `act_turn_360` **不排除**。分界线是
/// 「角色相对呈现区域是否发生位移」：秋千与摇摇马是原地上下，转圈是原地转向，
/// 它们不改变角色在席位上的位置。
library;

/// 拒绝原因闭集（设计 §4.7：按原因分组计数，仅调试可见）。
enum RejectReason {
  /// 移动类（包字段或 id 前缀命中）。
  mobile('mobile'),

  /// 解析不出非空动画路径（缺文件 / 缺 ANMF / 空串）。
  noPath('no-path'),

  /// 交接动画（`appear` / `vanish`），只由表面切换驱动。
  handoff('handoff'),

  /// 手势类（`poke-left` / `poke-right` / `tickle`），走定向通道。
  gesture('gesture');

  const RejectReason(this.wire);

  /// 稳定 wire 值（诊断与门禁按它筛，不按 `name`）。
  final String wire;
}

/// 移动类判据：**两条来源的或**（设计 §4.3）。
///
/// [category] 为包内 `category` 字段原值（缺失传 null）。
/// 只做精确相等，不做子串匹配——理由见文件头。
bool isMobileAction(String actionId, {String? category}) {
  if (category != null && category.trim() == '移动') return true;
  return actionId.startsWith('act_move_');
}

/// 拒绝原因；`null` = 可播（设计 §4.5 的五步，顺序即判据）。
///
/// 五步：
/// 1. id 为空 → `noPath`（空名不可能有素材）；
/// 2. 移动类 → `mobile`（最先拦，因为它最贵：跑起来的角色最刺眼）；
/// 3. 交接动画 → `handoff`；
/// 4. 手势 → `gesture`；
/// 5. 解析不出非空动画路径 → `noPath`；
/// 其余可播。
///
/// 顺序把 `mobile` 放在 `noPath` 之前是刻意的：一条既移动又缺文件的动作
/// 记成 `noPath` 会让「移动类被拒了几条」这个读数偏小（设计 §4.7 的可发现性）。
RejectReason? rejectReasonOf(
  String actionId, {
  String? category,
  String? assetPath,
  bool isHandoff = false,
  bool isGesture = false,
}) {
  if (actionId.isEmpty) return RejectReason.noPath;
  if (isMobileAction(actionId, category: category)) return RejectReason.mobile;
  if (isHandoff) return RejectReason.handoff;
  if (isGesture) return RejectReason.gesture;
  if (assetPath == null || assetPath.trim().isEmpty) return RejectReason.noPath;
  return null;
}

/// 是否可上屏（[rejectReasonOf] 的布尔形式）。
bool isActionPlayable(
  String actionId, {
  String? category,
  String? assetPath,
  bool isHandoff = false,
  bool isGesture = false,
}) =>
    rejectReasonOf(
      actionId,
      category: category,
      assetPath: assetPath,
      isHandoff: isHandoff,
      isGesture: isGesture,
    ) ==
    null;
