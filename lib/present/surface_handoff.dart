/// 表面交接门（契约 `07` §7.3.4 的 H1–H4；验收 S5）。
///
/// ## 四条观感判据（§7.3.4 表原文）
///
/// | # | 判据 | 为什么 |
/// |---|---|---|
/// | **H1** | **目标表面先就绪，源表面再消失**。跨窗口以「目标首帧可呈现」为就绪判据，不得先消失再等目标加载 | 反序把路由/窗口启动延迟暴露成「伙伴凭空消失一段时间」，比位移方案更差 |
/// | **H2** | **任一时刻可见伙伴形象数 ≤ 1** | 两段式靠顺序成立；并置即双伙伴同框，违反验收 S5 |
/// | **H3** | 出现动画从**目标位置附近**开始，不从屏幕外飞入 | 出现即「落地」；飞入等于把位移语汇偷偷带回来 |
/// | **H4** | 同一帧快照、同一槽位、同一尺寸基准贯穿两半段 | 交接瞬间身份断档，违反 ID1/ID2 |
///
/// ## H1 的可核查形式（§7.3.4 原文）
///
/// > 就绪信号是「**目标表面首帧已提交**」，不是「路由已发出」或「Activity 已启动」。
/// > 超时则**源表面不消失**、按 §7.3.6 分支 1 回落，不得靠「先消失等一下」掩盖。
///
/// 这句话把三件事分开了：
/// - `requested`（路由已发出）—— **不算就绪**；
/// - `started`（Activity 已启动）—— **不算就绪**；
/// - `firstFrameCommitted`（首帧已提交）—— **这才是就绪**。
///
/// 本文件的核心就是把这三态做成**不可混淆的类型**：
/// [SurfaceHandoff] 只接受 `firstFrameCommitted` 作为放行条件。
library;

/// 目标表面的就绪阶段（**三态不可混淆**，§7.3.4 H1 的可核查形式）。
enum SurfaceReadiness {
  /// 路由已发出。**不算就绪。**
  requested('requested'),

  /// Activity 已启动 / view 已创建。**仍不算就绪。**
  started('started'),

  /// **首帧已提交**——唯一被认可的就绪信号。
  ///
  /// Flutter 侧用 `addPostFrameCallback` 判定；
  /// 原生侧用 view 已 attach 判定（§7.3.4 原文）。
  firstFrameCommitted('firstFrameCommitted');

  const SurfaceReadiness(this.wire);

  final String wire;

  /// 是否算「就绪」。
  ///
  /// **只有 [firstFrameCommitted] 为真。** 这条是 H1 的整个判据本体：
  /// 若 `requested` 或 `started` 也算就绪，H1 就退化成「先消失再等」。
  bool get countsAsReady => this == firstFrameCommitted;
}

/// 交接演出的两个半段（SPEC §5.1.4 的 manifest 键名）。
///
/// `exit` = 源表面消失（`handoff/exit.webp`，`sourceAction: vanish`）；
/// `enter` = 目标表面出现（`handoff/enter.webp`，`sourceAction: appear`）。
///
/// **为什么定义在这里而不是 `lib/ui/partner/seat_handoff_playback.dart`**：
/// [SurfaceHandoff] 要暴露「当前在演哪半段」给上层查，而 `present/` 不得
/// 反向 import `ui/`（依赖方向）。把相位定义在状态机这一侧，播放器 import 它，
/// 方向才保持 `ui/ → present/`。
enum HandoffPhase {
  /// 源表面消失。
  exit('exit'),

  /// 目标表面出现。
  enter('enter');

  const HandoffPhase(this.wire);

  /// manifest 里的键名，也是 `LoadedPack.handoffPathFor` 的入参。
  final String wire;
}

/// 一次交接的结局。
enum HandoffOutcome {
  /// 目标就绪 → 源可以消失（正常两段式）。
  sourceMayDisappear,

  /// 还没就绪 → **源必须保持可见**（H1：不得先消失）。
  sourceMustStay,

  /// 超时 → 源不消失，按 §7.3.6 分支 1 回落。
  timedOutFallback,
}

/// 一次交接的状态机（H1 + H2）。
///
/// 用法（两段式）：
/// 1. 用户触发交接 → [beginHandoff]（此时**源仍在**）；
/// 2. 目标表面上报就绪阶段 → [reportReadiness]；
/// 3. 只有 [firstFrameCommitted] 之后 [maySourceDisappear] 才为真；
/// 4. 源消失 → [completeHandoff]。
class SurfaceHandoff {
  SurfaceHandoff({required this.sourceSurface, required this.targetSurface});

  /// 源表面名（`overlay` / `lightweight` / `full-page`）。
  final String sourceSurface;

  /// 目标表面名。
  final String targetSurface;

  SurfaceReadiness _readiness = SurfaceReadiness.requested;
  bool _sourceGone = false;
  bool _completed = false;
  HandoffPhase? _handoffPhase;

  /// 当前就绪阶段。
  SurfaceReadiness get readiness => _readiness;

  /// 当前在演哪半段交接动画（`null` = 没在演）。
  ///
  /// **只读观察口**：本类不据此做任何判定，H1–H4 全部不看这个字段。
  /// 它服务两类读取方——上层查「交接窗口是否开着」（SPEC §5.2.4 的
  /// `playExtra` 丢弃判据），与设备取证时的日志对账。
  ///
  /// **为什么播放器回写而不是本类自己推进**：相位是「演出进行到哪」，
  /// 由实际播放者（`SeatHandoffPlayback`）才知道；放这里只是让两个表面
  /// 共用同一个读点，避免各存一份相位而出现「浮窗以为在 exit、席位以为在
  /// enter」。因此只有 [setHandoffPhase] 能改它。
  HandoffPhase? get handoffPhase => _handoffPhase;

  /// 供 `SeatHandoffPlayback` 回写相位（内部 setter）。
  ///
  /// **不动任何判定**：不重置 `_readiness`，不碰 `_sourceGone` / `_completed`，
  /// 不触发 [maySourceDisappear]。写错相位最多让日志难读，不会让源提前消失。
  void setHandoffPhase(HandoffPhase? phase) {
    _handoffPhase = phase;
  }

  /// 源表面是否已经消失。
  bool get sourceGone => _sourceGone;

  /// 交接是否已完成（源已消失且目标已就绪）。
  bool get isCompleted => _completed;

  /// 目标是否就绪（**只有首帧已提交才算**）。
  bool get targetReady => _readiness.countsAsReady;

  /// 开始交接。**源表面此刻必须还在。**
  void beginHandoff() {
    _readiness = SurfaceReadiness.requested;
    _sourceGone = false;
    _completed = false;
  }

  /// 目标表面上报就绪阶段。
  ///
  /// **阶段只能前进不能回退**：把 `firstFrameCommitted` 之后的回退当成
  /// 一次新的交接会让 H1 的判据失效（源可能已经消失，目标却退回未就绪）。
  void reportReadiness(SurfaceReadiness stage) {
    if (stage.index > _readiness.index) {
      _readiness = stage;
    }
  }

  /// 源表面现在可以消失吗（H1）。
  ///
  /// 三条与：目标已就绪、源还没消失、交接未完成。
  bool get maySourceDisappear =>
      targetReady && !_sourceGone && !_completed;

  /// 源表面消失。
  ///
  /// **在目标未就绪时调用本方法会返回 false 且不改变状态**——
  /// 这是 H1 在类型层面的执行：调用方无法「先消失再等」。
  bool completeHandoff() {
    if (!maySourceDisappear) return false;
    _sourceGone = true;
    _completed = true;
    return true;
  }

  /// 超时回落（§7.3.6 分支 1）。
  ///
  /// **超时不是「那就消失吧」**：源不消失，改走回落通知。
  /// 返回的结局明确说「源必须保持可见」。
  HandoffOutcome timeoutFallback() {
    if (targetReady) {
      // 刚好在超时边界上就绪：正常走完。
      return HandoffOutcome.sourceMayDisappear;
    }
    // **源不消失**。
    return HandoffOutcome.timedOutFallback;
  }

  /// 当前可见的伙伴形象数（H2）。
  ///
  /// 交接进行中且源还没消失时，**目标是「将要可见」但源仍可见**——
  /// 若此刻目标也已经可见，那就是双伙伴同框。
  ///
  /// 所以本方法要求调用方传入「目标此刻是否真的可见」，
  /// 而不是由交接状态机自己猜。
  int visibleFigures({required bool targetVisibleNow}) {
    int count = 0;
    if (!_sourceGone) count++;
    if (targetVisibleNow) count++;
    return count;
  }

  /// H2 是否成立（可见形象 ≤ 1）。
  bool checkNoDuplicate({required bool targetVisibleNow}) =>
      visibleFigures(targetVisibleNow: targetVisibleNow) <= 1;

  Map<String, Object?> toJson() => <String, Object?>{
    'source': sourceSurface,
    'target': targetSurface,
    'readiness': _readiness.wire,
    'sourceGone': _sourceGone,
    'completed': _completed,
    'maySourceDisappear': maySourceDisappear,
  };
}

/// 交接的动画语汇（H3、H4；§7.3.4）。
///
/// **[修订 2026-11-02] 位移改瞬移**：
///
/// > 宠物原地起跳坠出，轻量层顶部居中席位弹出落下；
/// > 关闭时席位起跳坠出，宠物回到原位弹出落下。
/// > **不做**宠物沿路径滑到顶部居中的连续移动。
///
/// H3 要求「出现动画从目标位置附近开始，不从屏幕外飞入」。
/// 这条的可执行形式是：**出场位移的起点必须是目标位置本身**
/// （`offsetBegin = 0`），不是屏幕外坐标。
class HandoffAnimation {
  const HandoffAnimation({
    required this.exitKind,
    required this.enterKind,
    required this.offsetBegin,
    required this.offsetEnd,
  });

  /// 源表面退出方式：`jump-out`（起跳坠出）。
  final String exitKind;

  /// 目标表面进入方式：`pop-in`（弹出落下）。
  final String enterKind;

  /// 入场位移起点（**必须为 0**：从目标位置开始，不从屏幕外飞入）。
  final double offsetBegin;

  /// 入场位移终点（0 表示落定）。
  final double offsetEnd;

  /// 标准的两段式动画（§7.3.4 修订后的形态）。
  static const HandoffAnimation standard = HandoffAnimation(
    exitKind: 'jump-out',
    enterKind: 'pop-in',
    offsetBegin: 0,
    offsetEnd: 0,
  );

  /// 是否满足 H3（不从屏幕外飞入）。
  bool get satisfiesH3 => offsetBegin == 0;

  /// 是否满足「位移改瞬移」（不做沿路径滑动）。
  bool get isTeleportNotSlide => exitKind == 'jump-out' && enterKind == 'pop-in';
}

/// 交接的身份一致性（H4）。
///
/// > 同一帧快照、同一槽位、同一尺寸基准贯穿两半段。
///
/// 三个字段各自比对：任一不同即「交接瞬间身份断档」。
class HandoffIdentity {
  const HandoffIdentity({
    required this.generation,
    required this.slot,
    required this.sizeBasis,
  });

  /// 快照代际（ID1：同一快照）。
  final int generation;

  /// 槽位（ID2：跨表面状态一致）。
  final String slot;

  /// 尺寸基准（H4：同一尺寸基准）。
  final int sizeBasis;

  /// 与另一半段是否同一身份（H4）。
  bool matches(HandoffIdentity other) =>
      generation == other.generation &&
      slot == other.slot &&
      sizeBasis == other.sizeBasis;

  /// 不一致的字段（逐项列出，便于诊断）。
  List<String> mismatches(HandoffIdentity other) => <String>[
    if (generation != other.generation) 'generation',
    if (slot != other.slot) 'slot',
    if (sizeBasis != other.sizeBasis) 'sizeBasis',
  ];

  Map<String, Object?> toJson() => <String, Object?>{
    'generation': generation,
    'slot': slot,
    'sizeBasis': sizeBasis,
  };
}
