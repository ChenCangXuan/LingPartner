/// 动作调度器：唯一动作决策点（SPEC §2.1–§2.3、§2.7–§2.8；批 IDLE-IMPL）。
///
/// ## 它回答四件事
///
/// 1. 播哪条（SceneCatalog 给候选 → ActionPicker 抽一条）；
/// 2. 什么时候换（_onBoundary 是唯一的常规切换点，SPEC H2）；
/// 3. 播完停多久（IdleRhythmPolicy；本文件持有唯一的 _restTimer）；
/// 4. 从哪个表面出（ActiveAction.surface，§2.7）。
///
/// 它不读素材、不算时长、不拼文案（SPEC H3 / H4），也不直接调
/// playExtra / showSlot（那是 ActionSink 的事，§2.5）。
///
/// ## 状态机（批 IDLE-LAND 后的四态）
///
/// 画面任意时刻**只由一方持有**（不变式 I-1）。四个状态：
///
/// | 状态 | 谁在持有画面 | 进它的条件 |
/// |---|---|---|
/// | `breathing` | 待机槽循环动画（L1 呼吸） | 默认态；节目播完；覆盖结束 |
/// | `playing` | 一条 L2 小节目或 L3 表演 | 纯静期满**且**本轮抽样命中 |
/// | `covered` | 某个覆盖键的演出（忙态 / 情绪 / 呈现态） | 覆盖到达 |
/// | `coverBreath` | 待机槽（覆盖仍有效，但强制回一段呼吸） | 覆盖连续持有到上限 |
///
/// 九条边（设计 §3.10，[IdleLayerState] 的 [_allowedTransitions] 逐条登记）：
/// breathing→playing / breathing→covered / playing→breathing /
/// playing→covered / covered→breathing / covered→covered /
/// covered→coverBreath / coverBreath→covered / coverBreath→breathing。
///
/// **I-2：playing 只能由 breathing 进入**——覆盖结束后必须至少经过一段
/// 呼吸才可能再演节目。这条不是洁癖：覆盖常常是「用户等着审批」，覆盖一
/// 结束就接着演节目，观感是「她一直在自己玩」。
///
/// ## 呼吸到点不再等于「必播」
///
/// 批 IDLE-IMPL 的语义是「停顿到点就抽一条播」。本批改成「呼吸到点只是
/// **获得一次抽取资格**」：纯静期没满就继续呼吸；满了再按每小时次数折算的
/// 概率抽一次；没抽中就继续呼吸，且**不清零纯静期**。所以「到点必播」这个
/// 旧行为在新语义下根本不可能出现——这正是 G2 要锁的东西。
///
/// boundary():
///   ① 有 pendingEmotion → 播它并清空
///   ② 否则读此刻最新 scene：
///        落到待机层（无覆盖键）→ enterBreathing()（清零纯静期）
///        仍是覆盖键 → 重开同一动作 / 换一条（covered→covered）
///   （`!_rhythmOn` 时走旧语义：loop 重开或 pick，见 _legacyBoundary）
///
/// enterRest() / enterBreathing():
///   发 RestDecision（时长由 IdleRhythmPolicy 抽）→ 排 _restTimer
///   _restTimer 到点 → 纯静期 += 本段时长 → 未满继续呼吸 / 满了抽一次
///
/// ## 「停」不是「冻结」（2026-11-23 主控当面修正设计稿 §2.3.5）
///
/// 停顿期画面回到 idle（或 drowsy）槽的循环动画继续播：那一圈 120 帧 /
/// 9999ms 自带闭眼、单眼眨、眯眼与呼吸。要停的是「不再从
/// manifest.scenePools.idle 抽吃喝玩乐的大动作」，不是「换成一帧 PNG」。
///
/// ## 两个「覆盖写」字段（SPEC H1：零队列）
///
/// 只有 _pendingEmotion 与 _latest 两个输入缓冲，都是后到者赢。没有 Queue：
/// 排队会让「播完那刻」的决策基于几步之前的事实，而 SPEC G5 要求那一刻
/// 只取最新。停顿也不是队列——同一时刻最多一个 _restTimer，重排就是覆盖。
///
/// ## 没有固定时长常量（SPEC H3）
///
/// 一条动作的一圈时长只来自 ActionDurationCache（生产包 WebpRound，
/// 单测注入 50ms）。停顿系数与上下界集中在 IdleRhythmConfig（产品观感参数，
/// 不是动作时长的兜底）。本文件里不存在任何毫秒兜底常量：拿不到时长就不播
/// ——猜一个 round 一定错。
///
/// ## 这个文件为什么不持有文案（SPEC H4）
///
/// 文案由 StatusCopy 产出，走另一条时钟（§3.4）。调度器一旦持有文字，
/// 「文字实时、动作滞后」就会退化成「文字跟着动作跳」。所以它只认
/// SceneId、focusWorkerId 这类稳定码，正文一个字都不碰。
library;

import 'dart:async';
import 'dart:math';

import 'activity_signal.dart';
import 'active_action.dart';
import 'action_picker.dart';
import 'cover_priority.dart';
import 'idle_rhythm.dart';
import 'pack_validator.dart';
import 'playback_decision.dart';
import 'presentation_state.dart';
import 'scene_catalog.dart';
import 'seat_art_tuning.dart';
import 'switch_classifier.dart';
import 'webp_round.dart';

/// 待机节奏总开关（设计 §2.6.1 第 2 步引入、第 5 步翻真）。
///
/// 保留成常量而不是删掉：它是 A/B 的唯一入口——关掉它，调度器回到
/// 「同情景无限续播」的旧行为，可用于对照「是不是节奏改动导致画面变怪」。
/// 单测逐条显式注入 idleRhythmEnabled 替身，不依赖这个默认值。
const bool kIdleRhythmEnabled = true;

/// 非紧急重大切换的「让它播完」窗口（批 PLAY-2）。
///
/// 与情绪容差 [ActionScheduler.emotionFinishGrace] 并列，不合并：前者是 SPEC §5.3
/// 唯一容差，后者是本批裁定；合并会让单测无法分别验两侧边界。
const Duration kMajorFinishGrace = Duration(milliseconds: 1500);

/// 一条动作的一圈时长来源（SPEC §2.6 的注入面）。
///
/// 为什么是接口而不是直接调 WebpRound：
///
/// | 场景 | 需要 |
/// |---|---|
/// | 生产 | 读 asset bundle 里的 WebP 字节，解 ANMF 帧时长之和 |
/// | 单测 | 同步可复现的假值（50ms），否则一个 round 要等真实 3984ms |
/// | 未来换包 / 换解析器 | 不动调度器一行 |
///
/// 入参是资源路径而不是动作名：WebpRound 的进程内缓存以完整路径为键
/// （两个 pack 的同名动作帧数可能不同），换动作名做键会让两条素材撞在
/// 同一个缓存项上。
abstract interface class ActionDurationCache {
  /// 解析该资源的一圈时长（毫秒）。null = 不是可播动画（缺文件 / 无 ANMF）。
  Future<int?> roundMsOf(String assetPath);
}

/// 生产实现：包一层 WebpRound（全工程唯一的 ANMF 读取实现）。
class WebpRoundDurationCache implements ActionDurationCache {
  const WebpRoundDurationCache();

  @override
  Future<int?> roundMsOf(String assetPath) => WebpRound.resolve(assetPath);
}

/// 待机时间轴的四个状态（设计 §3.10）。
///
/// 画面任意时刻**只由一方持有**（不变式 I-1），所以状态不是标签而是所有权：
/// 进了 `playing` 就意味着呼吸槽动画已经退场，进了 `covered` 就意味着三层
/// 整体作废（不是暂停）。
///
/// 迁移表 [allowedTransitions] 是**唯一真源**：调度器每次换状态都要过
/// [_transition]，表里没有的边直接断言失败。G1 就是拿它当尺子——测试驱动
/// 真实事件序列，逐对相邻状态比对这张表，多一条边即红。
enum IdleLayerState {
  /// 呼吸（L1）：待机槽循环动画常驻，是地板不是节目。
  breathing('breathing'),

  /// 演节目（L2 小节目或 L3 表演）：一条动作独占画面。
  playing('playing'),

  /// 被覆盖：忙态 / 情绪 / 呈现态持有画面，三层整体作废。
  covered('covered'),

  /// 覆盖呼吸窗：覆盖仍有效，但强制回一段呼吸把长任务切开。
  coverBreath('cover-breath');

  const IdleLayerState(this.wire);

  /// 日志与断言用的稳定名（不是用户可见文案）。
  final String wire;

  /// 九条边（设计 §3.10 逐条登记）。
  ///
  /// | 从 | 到 | 触发 |
  /// |---|---|---|
  /// | breathing | playing | 纯静期满且抽样命中 |
  /// | breathing | covered | 覆盖到达 |
  /// | playing | breathing | 节目播完 |
  /// | playing | covered | 覆盖到达（丢弃节目，不续播） |
  /// | covered | breathing | 本键失效且无其它有效覆盖 |
  /// | covered | covered | 本键失效但另有有效覆盖（换键） |
  /// | covered | coverBreath | 连续持有到上限 |
  /// | coverBreath | covered | 窗结束且本键仍有效 |
  /// | coverBreath | breathing | 窗结束且本键已失效 |
  ///
  /// **没有 breathing→coverBreath**：呼吸窗只在「已经在被覆盖」时才存在，
  /// 否则它和一次普通呼吸没有区别，多一条边只会让状态机难以断言。
  /// **没有 coverBreath→playing**（I-3）：覆盖期间不演节目，窗结束也一样。
  static const Map<IdleLayerState, Set<IdleLayerState>> allowedTransitions =
      <IdleLayerState, Set<IdleLayerState>>{
    IdleLayerState.breathing: <IdleLayerState>{
      IdleLayerState.playing,
      IdleLayerState.covered,
    },
    IdleLayerState.playing: <IdleLayerState>{
      IdleLayerState.breathing,
      IdleLayerState.covered,
    },
    IdleLayerState.covered: <IdleLayerState>{
      IdleLayerState.breathing,
      IdleLayerState.covered,
      IdleLayerState.coverBreath,
    },
    IdleLayerState.coverBreath: <IdleLayerState>{
      IdleLayerState.covered,
      IdleLayerState.breathing,
    },
  };

  /// 这条边是否被允许（G1 的尺子）。
  bool canGoTo(IdleLayerState next) =>
      allowedTransitions[this]!.contains(next);
}

/// 动作调度器。**全工程只有这一个地方决定「播哪条、停多久」。**
class ActionScheduler {
  ActionScheduler({
    required this.clock,
    required this.readScene,
    required this.picker,
    required this.catalog,
    required this.durations,
    required this.tuning,
    required this.assetPathOf,
    this.classify = SwitchClassifier.classify,
    this.surfaceOf,
    this.emotionFinishGrace = const Duration(milliseconds: 300),
    this.emotionCoverMaxMs = 6000,
    this.idleRhythmEnabled,
    IdleRhythmPolicy? rhythm,
    this.idleDepth,
    this.quietMode,
    this.slotOfScene,
    this.animatedPathOf,
    this.staticPathOf,
    this.trace,
    IdleLayerConfig? layerConfig,
    Random? layerRandom,
  }) : _layerConfig = layerConfig ?? const IdleLayerConfig(),
       _layerRandom = layerRandom ?? Random(),
       _rhythm = rhythm ?? IdleRhythmPolicy.forDate(clock()),
       _latest = AggregatedActivity.initial {
    tuning.manualArtKey.addListener(_onManualKeyChanged);
    // 构造时若面板已经钉住某条素材，直接进入钉住态——
    // 否则「先钉住、后创建调度器」会让第一条自动动作盖掉手动选择。
    _manualPinned = tuning.manualArtKey.value != null;
  }

  /// 时钟。边界与剩余时长的断言要能推进时间（不能等真实 3984ms）。
  final DateTime Function() clock;

  /// 播完那刻采「最新」情景，**不缓存**（SPEC G5）。
  final AggregatedActivity Function() readScene;

  final ActionPicker picker;
  final SceneCatalog catalog;
  final ActionDurationCache durations;

  /// 调参面板的手动选中（§2.8）。**只读它的 manualArtKey**。
  final SeatArtTuningStore tuning;

  /// 动作 id → 动画资源完整路径。
  ///
  /// 调度器不做 IO，但 ActionDurationCache 的入参是**路径**（WebpRound
  /// 的缓存键必须含 pack 根）。所以这一步必须发生在调度器与时长源之间。
  /// 生产传 (id) => ActionPath.of(pack, id)。
  final String? Function(String actionId) assetPathOf;

  /// 切换分级函数。默认走 121 格表；单测可注入替身单独验打断分支。
  final SwitchClassifierFn classify;

  /// 情绪动作剩余不足这个值时，重大切换允许它播完（SPEC §5.3 唯一容差）。
  ///
  /// **构造参数，不是字面量**：把它写成常量会让「容差」变成第二个可调真源，
  /// 而单测需要把它设成 0 或整圈来验两侧边界。
  final Duration emotionFinishGrace;

  /// `CoverKey.emotion` 单次情绪覆盖的最长驻留超时（默认 6000ms），
  /// 到期或播完一圈后自动释放回呼吸/idle，杜绝情绪覆盖卡死循环。
  final int emotionCoverMaxMs;

  Timer? _emotionTimeoutTimer;

  /// 当前演出发生在哪个表面（`seat` / `overlay`），由 `rebindSurface` 改写。
  ///
  /// 可空表示「用默认值 seat」；单测不传即为默认。
  final String Function()? surfaceOf;

  // ── 待机节奏（批 IDLE-IMPL） ────────────────────────────────────────

  /// 节奏总开关（`null` = 用 [kIdleRhythmEnabled]）。
  final bool Function()? idleRhythmEnabled;

  /// 当前「闲了多久」档位（[IdleDepth]，设计 §2.2.2 的 depth 乘子）。
  ///
  /// **由外部注入而不是本类自己算**：档位的起点是「上次真实用户交互」，
  /// 那件事只有 `ActivityAggregator` 知道（它的 `_lastActivityAt` 只被
  /// `userGesture` / `emotionRequested` 这类**真人动作**推进，1Hz 的
  /// `idleTick` 只推进时钟）。调度器自己记一个「上次播动作的时刻」会得到
  /// 完全不同的量：越安静越久反而越浅，与设计正好相反。
  ///
  /// 注入之后 G8 可以在单测里直接给三档，不必等十分钟。
  final IdleDepth Function()? idleDepth;

  /// 用户是否开了「安静模式」（[IdleRhythmConfig.quietMultiplier]）。
  ///
  /// 与 [idleDepth] 分开注入而不是合成一个 settings 闭包：两者的**来源**
  /// 不同（一个是时钟推出来的事实，一个是用户拨的开关），来源不同的东西
  /// 合成一个读点后，单测想单独验「只开安静模式」也得伪造时钟。
  final bool Function()? quietMode;

  /// 情景 → 槽位 wire（停顿期回哪个槽）。默认 idle/drowsy 都回 `idle`。
  final String Function(SceneId scene)? slotOfScene;

  /// 槽位 wire → 该槽动画路径（`null` = 不可解析，原生侧降级）。
  final String? Function(String slotWire)? animatedPathOf;

  /// 槽位 wire → 该槽静态帧路径（降级用）。
  final String? Function(String slotWire)? staticPathOf;

  /// 三层参数（批 IDLE-LAND）。默认值即设计初值，单测按需注入。
  ///
  /// **不进设置界面**（设计 §5.1 第 4 条）：它不是用户偏好，是节奏结构的一部分；
  /// 一旦可拨，用户就能把「小节目偶发」调成「到点必播」，等于把这个批次的
  /// 结论又变成一个开关。
  final IdleLayerConfig _layerConfig;

  /// 分层随机源（决定「这一轮要不要演、演哪条」）。
  ///
  /// 与节奏随机源 [_rhythm]、动作随机源 `ActionPicker` 三者**必须独立**：
  /// 共用会让「这次停多久」与「这次演不演」相关联，改一个默认值就把另一个
  /// 的分布也带偏（设计 §2.8）。生产由 `layerSeedFor(本地日期)` 播种。
  final Random _layerRandom;

  final IdleRhythmPolicy _rhythm;

  // ── 状态（输入缓冲全部覆盖写，无集合，无队列） ──────────────────────

  final StreamController<PlaybackDecision> _active =
      StreamController<PlaybackDecision>.broadcast();

  /// 当前在播的动作。null = 没有（启动瞬间、停顿中、手动钉住、被打断）。
  ActiveAction? _current;

  /// 一圈结束的定时器。**唯一**能触发常规切换的东西。
  Timer? _roundTimer;

  /// 停顿计时器。**唯一**的停顿来源（设计 §2.3.1：呈现层不得各自排表）。
  Timer? _restTimer;

  /// 是否处在停顿中（诊断与门禁用）。
  bool _inRest = false;

  /// 上一次停顿的时长（诊断用）。
  int _lastRestMs = 0;

  /// 停顿累计次数（诊断与门禁用）。
  int _restCount = 0;

  /// 首次进入的「先静后动」是否已经发过（设计 §2.2.6 / G7）。
  bool _introDone = false;

  /// 上一条**自主动作**的 id（avoid 的来源，设计 §2.2.4）。
  ///
  /// **情绪 / 手势 / 短事件插播不写它**：插播结束后仍以自主动作的最后一条
  /// 为 avoid，否则「用户戳了一下」会让下一轮的避让目标变成手势动作。
  String? _lastPlayedActionId;

  /// 最近一条动作的一圈时长（停顿公式的 roundMs 输入）。
  int _lastRoundMs = 0;

  /// 待播情绪（覆盖写，最多一条）。非空时下一个 boundary 优先播它。
  String? _pendingEmotion;

  /// 最新聚合值（覆盖写）。**不参与打断判定**——打断看 _current.sceneId。
  AggregatedActivity _latest;

  /// 最近一次被延后的 major 场景（诊断与现场日志用）。
  AggregatedActivity? _deferredMajor;

  /// 手动钉住期间不产生任何新动作（§2.8）。
  bool _manualPinned = false;

  /// 当前表面（seat / overlay）。surfaceOf 给了就以它为准。
  String _surface = 'seat';

  /// 上一次被 MAJ-5 强制的呈现态（同一态不重复打断）。
  PresentationState? _lastForcedPresentation;

  /// 已解析的一圈时长（动作名 → ms）。只由 ActionDurationCache 填充。
  ///
  /// **不是调度状态**：它是「同一条素材不必重复解 ANMF」的缓存。清掉它只
  /// 影响性能，不影响任何决策——所以它不违反「两个可变状态字段」这条纪律。
  final Map<String, int> _roundMs = <String, int>{};

  /// 解析中的请求（同一动作并发解析只发一次）。
  ///
  /// 同上：**并发去重表，不是动作队列**。每一项在解析完成的同一帧被移除，
  /// 不存在「攒着等下次播」的语义（SPEC H1）。
  final Map<String, Future<int?>> _inflight = <String, Future<int?>>{};

  /// 播放请求序号：异步解析回来时用来判断「是否已被更晚的请求顶掉」。
  int _playSeq = 0;

  // ── 三层状态与六个计时量（设计 §3.9 / §3.10） ────────────────────────

  /// 当前持有画面的状态（四态之一）。
  IdleLayerState _layerState = IdleLayerState.breathing;

  /// 连续只有呼吸的时长（ms）。L2/L3 起播、覆盖到达、回落时清零。
  int _breathStreakMs = 0;

  /// 覆盖键 → 该键已连续持有画面的时长（ms）。
  ///
  /// 按键而不是单个值：`working` 让位给 `waitingApproval` 再让回来时，
  /// 长任务降级的计时不该被中间那次让位重置（设计 §3.5「重入不重置」）。
  final Map<CoverKey, int> _coverPresentedMs = <CoverKey, int>{};

  /// 覆盖键 → 该键开始持有画面的时刻。
  final Map<CoverKey, DateTime> _coverSinceAt = <CoverKey, DateTime>{};

  /// 覆盖键 → 该键最近一次**换动作**的时刻（设计 §3.9 的 lastCoverSwitchAt）。
  ///
  /// 只服务最小停留防抖，**不参与** [_coverPresentedMs] 的计时：同键换一条
  /// 演出不等于重新开始持有画面。两者混用会让「池里有多条候选 + 事件每秒
  /// 都来」把覆盖计时反复压回一个 tick，长任务降级（I-4）永远不触发。
  final Map<CoverKey, DateTime> _lastCoverSwitchAt = <CoverKey, DateTime>{};

  /// 覆盖呼吸窗结束的时刻（null = 不在呼吸窗内）。
  DateTime? _coverBreathUntil;

  /// 最近一次 L2/L3 播完的时刻（诊断用，不参与判定）。
  DateTime? _lastShowEndAt;

  /// 当前覆盖键（null = 无覆盖，画面归三层）。
  CoverKey? _coverKey;

  /// 有效覆盖集合（覆盖写，后到者赢；低优先级键只登记不夺画面）。
  final Set<CoverKey> _activeCovers = <CoverKey>{};

  /// 覆盖键 → 该键要演的动作（只有 emotion / 点名类需要显式给）。
  final Map<CoverKey, String> _coverActionOverride = <CoverKey, String>{};

  /// 本轮抽样抽中的动作（[_sampleLayer] 的出口，null = 没抽中）。
  String? _lastSampledActionId;

  /// 最近的状态迁移轨迹（诊断与 G1 断言用，只留尾部若干条）。
  final List<String> _layerTrail = <String>[];

  /// 上一次节目（L2/L3）结束的时刻（诊断与断言用，不归零只覆盖）。
  DateTime? get lastShowEndAt => _lastShowEndAt;

  /// 当前是否被覆盖（诊断用）。
  bool get isCovered => _coverKey != null;

  /// 当前覆盖键的 wire（诊断用；无覆盖为 null）。
  String? get coverKeyWire => _coverKey?.wire;

  /// 当前层状态名（诊断与门禁用）。
  String get layerStateWire => _layerState.wire;

  /// 连续呼吸时长（G3 断言用）。
  int get breathStreakMs => _breathStreakMs;

  /// 某覆盖键已呈现的时长（G8 断言用）。
  int coverPresentedMsOf(CoverKey key) => _coverPresentedMs[key] ?? 0;

  /// 唯一出口。每条都是「该播哪条」或「该停多久」的完整决策。
  Stream<PlaybackDecision> get active => _active.stream;

  /// 当前动作（诊断与订阅方对齐用）。
  ActiveAction? get current => _current;

  /// 仅供诊断与取证：最近一次「让当前动作播完再切」的非紧急 major。
  String? get deferredMajor => _deferredMajor?.sceneId.wire;

  /// 可选诊断出口；不写日志的纯调度器无需传。
  final void Function(String event)? trace;

  /// 当前一圈的定时器是否仍在（G-P4 取证：延后 major 时不得被取消）。
  bool get debugRoundTimerActive => _roundTimer?.isActive ?? false;

  int get debugRoundRemainingMs {
    final ActiveAction? cur = _current;
    return cur == null ? 0 : cur.remainingMsAt(clock());
  }

  /// 当前是否被手动钉住（诊断用）。
  bool get isPinned => _manualPinned;

  /// 当前表面名（诊断用）。
  String get surface => _surfaceNow();

  /// 是否在停顿中（诊断与 G10 用）。
  bool get isResting => _inRest;

  /// 停顿计时器（诊断与 G10 用：**只读**，不许从外部 cancel）。
  Timer? get debugRestTimer => _restTimer;

  /// 上一次停顿时长（诊断用）。
  int get lastRestMs => _lastRestMs;

  /// 停顿累计次数（G1 / G3 的事件计数对账用）。
  int get restCount => _restCount;

  /// 上一条自主动作（G4 的 avoid 断言用）。
  String? get lastPlayedActionId => _lastPlayedActionId;

  bool get _rhythmOn => idleRhythmEnabled?.call() ?? kIdleRhythmEnabled;

  /// 本次停顿用的设置快照。
  ///
  /// 安静模式在**每次停顿**时读一次（不是构造时读一次）：用户拨开关后
  /// 下一次停顿就该变长，不需要重启应用、也不需要重建调度器。
  IdleRhythmSettings get _settings => IdleRhythmSettings(
    depth: idleDepth?.call() ?? IdleDepth.fresh,
    quiet: quietMode?.call() ?? false,
  );

  /// 只有这两档情景适用停顿（设计 §2.2.5 / G5）：其余情景都是「有活干」，
  /// 停一下等于告诉用户「伙伴卡住了」。
  static bool _restEligible(SceneId scene) =>
      scene == SceneId.idle || scene == SceneId.drowsy;
  // ── 入口 1：情景聚合 ────────────────────────────────────────────────

  /// 情景聚合入口（常规与旁路走**同一个**入口，SPEC §1.3.4）。
  void onActivityAggregated(AggregatedActivity next) {
    _latest = next; // 永远覆盖，后到者赢
    if (_manualPinned) return; // §2.8：钉住期间不动

    // 三层待机管辖：先给覆盖层一次机会（覆盖 13 键 vs 呼吸/节目），
    // 再由下面的旧路径处理「待机类情景之间的切换」。
    if (_rhythmOn) {
      _tickCover(clock());
      if (_routeCover(next)) return;
    }

    final ActiveAction? cur = _current;
    if (cur == null) {
      // 停顿中收到聚合：**待机类只更新 _latest**，停顿照常走完（设计 §2.3.3
      // 第一行）；场景已离开待机类则与 major 同——取消停顿、立即播新场景。
      if (_inRest) {
        if (_restEligible(next.sceneId)) return;
        _cancelRest();
        _playScene(next, reason: 'scene');
        return;
      }
      _playScene(next, reason: 'scene');
      return;
    }
    switch (classify(cur.sceneId, next.sceneId)) {
      case SwitchLevel.major:
        _interrupt(next);
      case SwitchLevel.normal:
        // 只更新 _latest，画面与停顿都不动（SPEC §5.2 第二行 + G10）。
        break;
    }
  }

  // ── 入口 2：情绪 ────────────────────────────────────────────────────

  /// 情绪到达（模型 [[emo:]] 与手势共用这条通道，§3.1.4）。
  ///
  /// **不打断在播的动作**：只记一条待播（覆盖写）。但**停顿中立即播**
  /// （设计 §2.3.3）：停顿没有「在演的那条」可等，等下去等于吞掉情绪。
  void onEmotion(String actionId) {
    if (_manualPinned) return;
    // 交接动画与不存在的 id 永不走情绪通道（SPEC H7）；
    // preferred 正是「在可播集合里才返回」的那道门。
    if (catalog.preferred(actionId) == null) return;

    // 三层待机管辖：情绪是覆盖键（优先级 40）。覆盖期情绪不夺画面，
    // 但会被登记进有效集合——覆盖结束后它还有机会被回落到。
    if (_rhythmOn) {
      _enterCover(CoverKey.emotion, actionId: actionId);
      return;
    }

    if (_current == null) {
      // 停顿中（或启动瞬间）：先取消停顿，再播情绪，播完不补停顿。
      _cancelRest();
      _play(actionId, reason: 'emotion', layerKind: LayerKind.performance);
      return;
    }
    _pendingEmotion = actionId;
  }

  // ── 入口 3：呈现态（只用于 MAJ-5） ──────────────────────────────────

  /// 呈现态变化（SPEC §2.3.6）。**只有三个态会强制打断**：
  /// blocked / waking / unavailable。
  ///
  /// 其余态只清「上次强制态」的记号——否则 blocked → idle → blocked
  /// 的第二次 blocked 会被误判成「同一态重复」而不再打断。
  void onPresentationState(PresentationState next) {
    if (_manualPinned) return;
    const Set<PresentationState> forcing = <PresentationState>{
      PresentationState.blocked,
      PresentationState.waking,
      PresentationState.unavailable,
    };
    if (!forcing.contains(next)) {
      _lastForcedPresentation = null;
      return;
    }
    if (_lastForcedPresentation == next) return;
    _lastForcedPresentation = next;

    // 三层待机管辖：呈现态强制也是覆盖键（unavailable 95 / waking 50 /
    // blocked 走 error 键的画面）。
    if (_rhythmOn) {
      final CoverKey? key = _coverKeyForPresentation(next);
      if (key != null) {
        final String? forced = next == PresentationState.waking
            ? catalog.preferred('waking')
            : null;
        _enterCover(key, actionId: forced);
        return;
      }
    }

    // 停顿与在播动作都要让位（设计 §2.3.3：与 major 同）。
    _cancelRest();
    _roundTimer?.cancel();
    _roundTimer = null;
    _current = null;
    _deferredMajor = null;

    final String? id = switch (next) {
      // pack 确有 waking 动作（9960ms / 120 帧）；取不到退回 idle 候选。
      PresentationState.waking =>
        catalog.preferred('waking') ?? picker.pick(scene: SceneId.idle),
      _ => picker.pick(scene: SceneId.error),
    };
    if (id != null) _play(id, reason: 'presentation');
  }

  // ── 重大打断 ────────────────────────────────────────────────────────

  /// 重大切换：默认取消 timer → 立即 pick。
  ///
  /// 批 PLAY-2：当前动作剩余不足 [kMajorFinishGrace] 且新情景非紧急时，
  /// 不动 timer / 不清 _current，让本圈走到 boundary 再按最新情景切换。
  void _interrupt(AggregatedActivity next) {
    final ActiveAction? cur = _current;

    // SPEC §5.3 的唯一容差：情绪动作剩不到 emotionFinishGrace 时允许播完。
    // 情绪动作通常 3984ms，剩不到 300ms 就切等于腰斩最后一小段，而用户
    // 已经在看结尾；切掉比稍等更突兀。此时**不改 timer**——让它自然走到
    // boundary，那时读最新值就会切到新情景。
    if (cur != null &&
        cur.reason == 'emotion' &&
        cur.remainingMsAt(clock()) < emotionFinishGrace.inMilliseconds) {
      return;
    }

    // 先确认「该情景确实有候选」再清空当前动作——否则会出现
    // 「清完了才发现没得播」的无动作静默（审批挂着的整段时间都不演）。
    if (!picker.hasCandidates(next.sceneId)) return;

    // 非紧急 major 且本圈只剩一小段：让它播完，boundary 再读最新情景切。
    // 紧急态（等待审批/等待提问/报错）必须立刻切，窗口再短也不等。
    if (cur != null &&
        !_isUrgentScene(cur.sceneId) &&
        !_isUrgentScene(next.sceneId) &&
        cur.remainingMsAt(clock()) < kMajorFinishGrace.inMilliseconds) {
      _deferredMajor = next;
      trace?.call(
        'event=deferMajor next=${next.sceneId.wire} '
        'remain=${cur.remainingMsAt(clock())}',
      );
      return;
    }
    _deferredMajor = null;

    // major 级变化一律取消停顿，且**不产生 RestDecision**（设计 §2.3.3 / G10）。
    _cancelRest();
    _roundTimer?.cancel();
    _roundTimer = null;
    _current = null;
    _playScene(next, reason: 'scene'); // 内部 pick 一次，只抽一次
  }

  /// 紧急情景闭集：等待审批 / 等待提问 / 报错。
  ///
  /// 与 SceneId.awaitsUser 同一口径；这里显式写出便于单测覆盖三态。
  static bool _isUrgentScene(SceneId scene) => scene == SceneId.waitingApproval ||
      scene == SceneId.waitingQuestion ||
      scene == SceneId.error;

  // ── 覆盖仲裁（设计 §3.3 / §3.5 / §3.7） ──────────────────────────────

  /// 情景 → 覆盖键。待机类（idle / drowsy / unknown）**不是覆盖键**：
  /// 它们归三层流程；把呼吸也当覆盖，等于把地板当家具。
  static CoverKey? _coverKeyFor(SceneId scene) => switch (scene) {
        SceneId.error => CoverKey.error,
        SceneId.waitingApproval => CoverKey.waitingApproval,
        SceneId.waitingQuestion => CoverKey.waitingQuestion,
        SceneId.listening => CoverKey.listening,
        SceneId.thinking => CoverKey.thinking,
        SceneId.replying => CoverKey.replying,
        SceneId.working => CoverKey.working,
        SceneId.completed => CoverKey.completed,
        SceneId.idle || SceneId.drowsy || SceneId.unknown => null,
      };

  /// 呈现态强制 → 覆盖键（MAJ-5 的三态）。
  ///
  /// blocked 走 error 键的画面，与旧口径一致：等审批时她要演的是
  /// 「我卡住了」，不是另一套动画。
  static CoverKey? _coverKeyForPresentation(PresentationState state) =>
      switch (state) {
        PresentationState.unavailable => CoverKey.unavailable,
        PresentationState.waking => CoverKey.waking,
        PresentationState.blocked => CoverKey.error,
        _ => null,
      };

  /// 覆盖键 → 演哪个情景的候选。
  static SceneId _sceneOfCover(CoverKey key) => switch (key) {
        CoverKey.error => SceneId.error,
        CoverKey.waitingApproval => SceneId.waitingApproval,
        CoverKey.waitingQuestion => SceneId.waitingQuestion,
        CoverKey.listening => SceneId.listening,
        CoverKey.thinking => SceneId.thinking,
        CoverKey.replying => SceneId.replying,
        CoverKey.working => SceneId.working,
        CoverKey.completed => SceneId.completed,
        CoverKey.unavailable || CoverKey.waking => SceneId.error,
        CoverKey.emotion || CoverKey.gesture || CoverKey.handoff => SceneId.idle,
      };

  /// 覆盖进入 / 刷新（唯一入口，设计 §3.5）。
  ///
  /// 三条规则合在这里：
  /// 1. 新键优先级**高于**当前持有者才夺画面；低或相等只登记进有效集合
  ///    （同级先到者持有，唯一同级对是等待审批 / 等待提问）；
  /// 2. 同键重触发**不重播**，只刷新内容，且同样受最小停留约束；
  /// 3. **重入不重置 coverPresentedMs**——否则「每隔几秒来一次事件」就能
  ///    把长任务降级永久绕过（设计 §3.5 最后一条）。
  void _enterCover(CoverKey key, {String? actionId, AggregatedActivity? scene}) {
    if (_manualPinned) return;
    if (scene != null) _latest = scene;
    _activeCovers.add(key);
    if (actionId != null) _coverActionOverride[key] = actionId;

    final DateTime now = clock();
    _coverPresentedMs.putIfAbsent(key, () => 0);
    _coverSinceAt.putIfAbsent(key, () => now);

    final CoverKey? held = _coverKey;
    if (key == CoverKey.emotion) {
      _armEmotionTimeout();
    }
    if (held != null) {
      final int heldRank = CoverPriority.priorityOf(held);
      final int newRank = CoverPriority.priorityOf(key);
      if (newRank <= heldRank) {
        // 不夺画面。同键重触发才刷新内容；别的键只登记。
        if (held == key) _refreshCoverAction(key);
        return;
      }
    }
    _takeCover(key, now: now);
  }

  /// 换到（或首次进入）某覆盖键的演出。
  void _takeCover(CoverKey key, {required DateTime now}) {
    _coverKey = key;
    _coverBreathUntil = null;
    _transition(IdleLayerState.covered);

    // 三层整体作废，不是暂停（设计 §3.6.1）：不重抽、不补播、不留进度。
    _roundTimer?.cancel();
    _roundTimer = null;
    _restTimer?.cancel();
    _restTimer = null;
    _inRest = false;
    _current = null;
    _clearPendingEmotion();
    _breathStreakMs = 0;
    // 计时锚点用 putIfAbsent：让位给更高优先级键后再让回来，不该把这一键的
    // 连续持有计时重置（设计 §3.5「重入不重置」）。
    _coverSinceAt.putIfAbsent(key, () => now);
    _playCover(key);
  }

  /// 该覆盖键现在该演什么。
  ///
  /// 先看点名动作（情绪这类由事件带 id 的），再按情景抽一条。
  /// **候选为空不清空画面**（设计 §4.6）：什么都不发，上一帧继续留着。
  void _playCover(CoverKey key) {
    final String? override = _coverActionOverride[key];
    final String? id = override ??
        picker.pick(scene: _sceneOfCover(key), avoid: _lastCoverAction);
    if (id == null) return;
    _lastCoverAction = id;
    _play(id, reason: 'cover', layerKind: LayerKind.performance);
  }

  /// 同键重触发：过了最小停留才换一条，否则什么都不做（不重播）。
  void _refreshCoverAction(CoverKey key) {
    // 覆盖呼吸窗内一律不换动作（设计 §3.7）：窗内画面归呼吸所有，
    // 这里一旦换动作就会走 [_start] → [_cancelRest]，把刚插进来的那段
    // 呼吸连定时器一起掐掉，[_coverBreathUntil] 却还挂着——状态机从此
    // 卡在 coverBreath，长任务降级只能触发一次。多候选池下 800ms 防抖
    // 一到就必然踩中，正是这条的真实触发条件。
    if (_layerState == IdleLayerState.coverBreath) return;
    final DateTime? lastSwitch = _lastCoverSwitchAt[key] ?? _coverSinceAt[key];
    final int dwellMs =
        lastSwitch == null ? 0 : clock().difference(lastSwitch).inMilliseconds;
    if (dwellMs < _layerConfig.coverMinDwellMs) return;
    final String? id =
        picker.pick(scene: _sceneOfCover(key), avoid: _lastCoverAction);
    if (id == null || id == _lastCoverAction) return;
    _lastCoverAction = id;
    // 只挪防抖锚点；[_coverSinceAt] 保持不动，覆盖计时照常累积。
    _lastCoverSwitchAt[key] = clock();
    _play(id, reason: 'cover', layerKind: LayerKind.performance);
  }

  void _armEmotionTimeout() {
    _emotionTimeoutTimer?.cancel();
    if (emotionCoverMaxMs <= 0) return;
    _emotionTimeoutTimer = Timer(
      Duration(milliseconds: emotionCoverMaxMs),
      () {
        _emotionTimeoutTimer = null;
        if (_activeCovers.contains(CoverKey.emotion)) {
          _releaseCover(CoverKey.emotion);
        }
      },
    );
  }

  /// 回合结束或中止时强制释放瞬态回合覆盖键（emotion / thinking / replying），
  /// 无其它更高优先级覆盖（如 working / waitingApproval / error）时立刻归位呼吸 idle。
  void releaseTurnCovers() {
    _emotionTimeoutTimer?.cancel();
    _emotionTimeoutTimer = null;
    _clearPendingEmotion();
    const List<CoverKey> transient = <CoverKey>[
      CoverKey.emotion,
      CoverKey.thinking,
      CoverKey.replying,
    ];
    for (final CoverKey key in transient) {
      _sceneCoverKeys.remove(key);
      if (_activeCovers.contains(key) || _coverKey == key) {
        _releaseCover(key);
      }
    }
  }

  /// 撤掉一个覆盖键；若它正持有画面，按 §3.6 回落。
  ///
  /// 回落目标只有两个：**有效集合里优先级最高的那个键**，或**呼吸**。
  /// 永不回被打断的那条节目（设计 §3.6 规则一），也不续播（规则二）。
  void _releaseCover(CoverKey key) {
    if (_sceneCoverKeys.contains(key)) return; // 情景仍在声称这个键
    if (key == CoverKey.emotion) {
      _emotionTimeoutTimer?.cancel();
      _emotionTimeoutTimer = null;
    }
    _activeCovers.remove(key);
    _coverActionOverride.remove(key);
    if (_coverKey != key) return;

    _coverPresentedMs.remove(key);
    _coverSinceAt.remove(key);
    _lastCoverSwitchAt.remove(key);
    _coverBreathUntil = null;
    _coverKey = null;
    _lastCoverAction = null;

    final CoverKey? next = CoverPriority.resolve(_activeCovers);
    if (next != null) {
      _takeCover(next, now: clock());
      return;
    }
    // 覆盖结束回落呼吸：纯静期**清零重计**（设计 §3.6 规则三）。
    _breathStreakMs = 0;
    _enterBreathing(kind: _restKindFor(_latest.sceneId), roundMs: 0);
  }

  /// 情景聚合入口的覆盖分支。返回 true 表示「这条聚合值已由覆盖层处理」。
  ///
  /// 顺序是**先登记新键、再撤旧键**。反过来（先撤后取）在换键时会让撤键那一刻
  /// 新键还没进有效集合，[CoverPriority.resolve] 只能回 null，于是换键先落回
  /// L1 呼吸、多发一段 RestDecision，界面表现为忙态切换时闪一下待机槽动画；
  /// 设计 §3.10 里「本键失效但另有有效覆盖 → Covered(另一键)」这条边也就永远
  /// 走不到。先登记后撤销，换键直接走 covered → covered，不多发决策。
  bool _routeCover(AggregatedActivity next) {
    final CoverKey? key = _coverKeyFor(next.sceneId);
    if (key != null) {
      _sceneCoverKeys.add(key);
      _enterCover(key, scene: next);
    }
    final Set<CoverKey> stale =
        _sceneCoverKeys.where((CoverKey k) => k != key).toSet();
    for (final CoverKey k in stale) {
      _sceneCoverKeys.remove(k);
      _releaseCover(k);
    }
    return key != null;
  }

  /// 覆盖计时与长任务降级（设计 §3.7 / §3.9）。
  ///
  /// 计时由聚合事件驱动（生产 1Hz），不用额外的周期定时器：多一个 Timer
  /// 就多一处「测试里必须显式停掉」的悬挂源，而聚合事件本来就每秒都来。
  void _tickCover(DateTime now) {
    // 情绪覆盖超时兜底（兼顾确定性假时钟测试）：超过 emotionCoverMaxMs 自动释放。
    if (_activeCovers.contains(CoverKey.emotion)) {
      final DateTime? emoSince = _coverSinceAt[CoverKey.emotion];
      if (emoSince != null &&
          emotionCoverMaxMs > 0 &&
          now.difference(emoSince).inMilliseconds >= emotionCoverMaxMs) {
        _releaseCover(CoverKey.emotion);
      }
    }
    final CoverKey? key = _coverKey;
    if (key == null) return;
    final DateTime? since = _coverSinceAt[key];
    if (since == null) return;
    _coverPresentedMs[key] = now.difference(since).inMilliseconds;
    if (_layerState == IdleLayerState.coverBreath) return;
    if (_coverPresentedMs[key]! < _layerConfig.coverageMaxContinuousMs) return;

    // 连续持有到上限：插一段呼吸把长任务切开（I-4：覆盖时长有界）。
    _transition(IdleLayerState.coverBreath);
    _coverBreathUntil =
        now.add(Duration(milliseconds: _layerConfig.coverageBreathMs));
    _enterBreathing(
      kind: _restKindFor(_latest.sceneId),
      roundMs: 0,
      coverBreath: true,
      fixedDurationMs: _layerConfig.coverageBreathMs,
    );
  }

  /// 覆盖呼吸窗结束（设计 §3.7 后半）。
  void _onCoverBreathWindowEnd() {
    _coverBreathUntil = null;
    final CoverKey? key = _coverKey;
    if (key == null) {
      _transition(IdleLayerState.breathing);
      _breathStreakMs = 0;
      _enterBreathing(kind: _restKindFor(_latest.sceneId), roundMs: 0);
      return;
    }
    // 本键仍有效：恢复覆盖演出，且 coverPresentedMs 从这一刻重新算。
    _coverPresentedMs[key] = 0;
    _coverSinceAt[key] = clock();
    _transition(IdleLayerState.covered);
    _playCover(key);
  }

  // ── 三层抽取（设计 §2.4–§2.8） ──────────────────────────────────────

  /// 抽一次「这一轮要不要演、演哪条」。
  ///
  /// 一段呼吸**只消费一次** [_layerRandom]：先按本段时长折算两条概率，
  /// 再用一次 nextDouble 做区间分区（u < p2 归 L2，u < p2 + p3 归 L3）。
  /// 写成两次 nextDouble 会让两条概率不再互斥、频率翻倍——这正是 G16
  /// 的第一条红线。
  ///
  /// 概率必须用**本段** segmentMs，不能用累积的 [_breathStreakMs]：
  /// 用累积值等于每段都按「整段已等时长」下注，期望命中被压到远超设计值。
  LayerKind? _sampleLayer() {
    _lastSampledActionId = null;
    final int segmentMs = _lastRestMs;
    final double p2 =
        _layerConfig.chanceFor(_layerConfig.microChancePerHour, segmentMs);
    final double p3 = _layerConfig.chanceFor(
      _layerConfig.performanceChancePerHour,
      segmentMs,
    );
    if (p2 <= 0 && p3 <= 0) return null;

    final double u = _layerRandom.nextDouble();
    if (u < p2) {
      final String? id = _pickFromTier(kIdleTierInterlude);
      if (id != null) {
        _lastSampledActionId = id;
        return LayerKind.micro;
      }
      // L2 候选为空：继续看 L3（设计 §4.6），不是直接放弃。
    }
    if (u < p2 + p3) {
      final String? id = _pickFromTier(kIdleTierShow);
      if (id != null) {
        _lastSampledActionId = id;
        return LayerKind.performance;
      }
    }
    return null;
  }

  /// 从某一层的候选里抽一条，**尽量**避开刚播过的那条。
  ///
  /// 「避开」是偏好不是禁令：该层只有一条候选时允许重复播它，否则单候选的包
  /// 会永远抽不中——那就从「偶发小节目」退化成「永不演」。
  String? _pickFromTier(String tier) {
    final List<String> all = catalog.layerCandidateIds(tier);
    if (all.isEmpty) return null;
    final List<String> pool = all
        .where((String id) => id != _lastPlayedActionId)
        .toList(growable: false);
    final List<String> from = pool.isEmpty ? all : pool;
    return from[_layerRandom.nextInt(from.length)];
  }

  /// 起播一条层节目（L2 / L3）。纯静期在此清零（设计 §3.9）。
  void _playLayer(String id, LayerKind kind) {
    _lastSampledActionId = null;
    _breathStreakMs = 0;
    _play(id, reason: 'layer', layerKind: kind);
  }

  /// 状态迁移唯一入口（G1 的尺子）。
  ///
  /// 表里没有的边在 debug 下直接断言失败：**不允许「悄悄多走一条边」**，
  /// 因为多出来的边几乎总是「两个状态同时持有画面」的另一种写法。
  void _transition(IdleLayerState next) {
    final IdleLayerState from = _layerState;
    if (from == next) {
      // covered→covered（换键）是九条边之一：留痕，但不重复断言。
      if (next == IdleLayerState.covered) _recordTrail(from, next);
      return;
    }
    assert(from.canGoTo(next), '非法迁移 ${from.wire} -> ${next.wire}');
    _recordTrail(from, next);
    _layerState = next;
  }

  /// 丢弃待播情绪（覆盖进入 / 边界用）。
  ///
  /// **单点**：只有这一个方法能清它，别处一律调它。这样「情绪通路只有一条」
  /// 这件事在源码上是可数的——清零语句分散到各处，就再也说不清
  /// 「是不是偷偷加了第二条排队通路」。
  void _clearPendingEmotion() {
    _pendingEmotion = null;
  }

  void _recordTrail(IdleLayerState from, IdleLayerState to) {
    _layerTrail.add('${from.wire}>${to.wire}');
    if (_layerTrail.length > 64) _layerTrail.removeAt(0);
  }

  /// 最近的状态迁移轨迹（G1 断言用）。
  List<String> get layerTrail => List<String>.unmodifiable(_layerTrail);

  /// 当前仍被情景声称的覆盖键（回落时用来判断「是不是真的没人要画面了」）。
  final Set<CoverKey> _sceneCoverKeys = <CoverKey>{};

  /// 上一次覆盖演的动作（同键刷新时的 avoid）。
  String? _lastCoverAction;

  // ── 边界（唯一的常规切换点，SPEC H2） ───────────────────────────────

  void _onBoundary() {
    _roundTimer = null;
    _deferredMajor = null;
    final ActiveAction? finished = _current;
    if (finished == null) return;

    // ① 覆盖期边界：情绪覆盖播完一圈即自动释放归位；其余持续覆盖键有效时续播。
    if (_layerState == IdleLayerState.covered ||
        _layerState == IdleLayerState.coverBreath) {
      final CoverKey? key = _coverKey;
      if (key == CoverKey.emotion) {
        _releaseCover(CoverKey.emotion);
        return;
      }
      if (key != null && _activeCovers.contains(key)) {
        _playCover(key);
        return;
      }
      _releaseCover(key ?? CoverKey.handoff);
      return;
    }

    // ② 情绪优先。
    final String? emotion = _pendingEmotion;
    if (emotion != null) {
      _clearPendingEmotion();
      _play(emotion, reason: 'emotion', layerKind: LayerKind.performance);
      return;
    }

    // ③ 读此刻最新情景（不是播完时那个旧值）。
    final AggregatedActivity latest = readScene();
    _latest = latest;
    if (_manualPinned) return; // 边界落在钉住期间：不换

    if (latest.sceneId != finished.sceneId) {
      _playScene(latest, reason: 'scene', fadeMs: kCrossFadeMs);
      return;
    }

    // ④ 同情景且是待机类且开关开 → 回呼吸。
    //    这里**不抽**节目：节目只在呼吸到点后抽（§2.3）。
    if (_rhythmOn && _restEligible(latest.sceneId)) {
      _lastShowEndAt = clock();
      _transition(IdleLayerState.breathing);
      _enterBreathing(
        kind: _restKindFor(latest.sceneId),
        roundMs: finished.roundMs,
      );
      return;
    }

    // ⑤ 非待机类：沿用旧语义（loop 重开 / 换一条）。
    if (catalog.isLooping(finished.actionId) &&
        !(catalog.hasRichScenePools &&
            catalog.candidatesOf(latest.sceneId).length > 1)) {
      _play(
        finished.actionId,
        reason: finished.reason,
        layerKind: LayerKind.performance,
      );
    } else {
      _playScene(
        latest,
        reason: 'scene',
        avoid: finished.actionId,
        fadeMs: kCrossFadeMs,
      );
    }
  }

  // ── 呼吸（设计 §2.2 / §2.3；批 IDLE-LAND 起「停顿」叫「呼吸」） ─────

  /// 进入一段呼吸：发 RestDecision 并排唯一的 _restTimer。
  ///
  /// [coverBreath] 为真时这是**覆盖呼吸窗**（设计 §3.7）：覆盖键仍有效，
  /// 只是把长任务切开。窗内不抽 L2/L3，也不计入纯静期——它由覆盖计时器
  /// 驱动，不由三层流程驱动。
  ///
  /// [fixedDurationMs] 只给覆盖呼吸窗用（时长必须是 `coverageBreathMs`，
  /// 不是节奏公式抽出来的）；其余调用一律让 [IdleRhythmPolicy] 抽。
  void _enterBreathing({
    required IdleRestKind kind,
    required int roundMs,
    bool resetStreak = false,
    bool coverBreath = false,
    int? fixedDurationMs,
  }) {
    _roundTimer?.cancel();
    _roundTimer = null;
    _current = null;
    if (resetStreak) _breathStreakMs = 0;
    if (!coverBreath) _transition(IdleLayerState.breathing);

    final String slot = _slotOf(
      kind == IdleRestKind.drowsy ? SceneId.drowsy : SceneId.idle,
    );
    final int durationMs =
        fixedDurationMs ??
        _rhythm.nextRestMs(kind: kind, roundMs: roundMs, settings: _settings);

    _inRest = true;
    _lastRestMs = durationMs;
    _restCount++;
    _restTimer?.cancel();
    _restTimer = Timer(Duration(milliseconds: durationMs), _onRestElapsed);
    if (!_active.isClosed) {
      _active.add(
        RestDecision(
          durationMs: durationMs,
          slotWire: slot,
          slotAnimatedPath: animatedPathOf?.call(slot),
          stillAssetPath: staticPathOf?.call(slot),
          kind: kind,
          coverBreath: coverBreath,
          fadeMs: kCrossFadeMs,
        ),
      );
    }
  }

  /// 旧名保留（单测与调用点读它更顺），语义等同 [_enterBreathing]。
  void _enterRest({required IdleRestKind kind, required int roundMs}) =>
      _enterBreathing(kind: kind, roundMs: roundMs);

  /// 呼吸到点：**获得一次抽取资格**，不是「必须播一条」。
  ///
  /// 批 IDLE-LAND 的核心语义变更（设计 §2.3）：到点先看纯静期满没满；没满
  /// 继续呼吸且**不清零**（所以「到点必播」在新语义下不可能出现）；满了再
  /// 按每小时次数折算的概率抽一次，没抽中同样继续呼吸。
  void _onRestElapsed() {
    _restTimer = null;
    _inRest = false;
    if (_manualPinned) return;
    if (_active.isClosed) return;

    final AggregatedActivity latest = readScene();
    _latest = latest;

    // 覆盖呼吸窗结束：交回覆盖计时器（不是三层流程）。
    if (_coverBreathUntil != null) {
      _onCoverBreathWindowEnd();
      return;
    }

    // 节奏开关关掉 → 旧语义（到点就播），只用于 A/B 对照。
    if (!_rhythmOn) {
      _playScene(
        latest,
        reason: 'scene',
        avoid: _lastPlayedActionId,
        fadeMs: kCrossFadeMs,
      );
      return;
    }

    // 情景已离开待机类（有活干了）：立刻播新情景，不补呼吸。
    if (!_restEligible(latest.sceneId)) {
      _playScene(latest, reason: 'scene', fadeMs: kCrossFadeMs);
      return;
    }

    // 纯静期：把刚结束的这一段呼吸累加进去（设计 §3.9）。
    _breathStreakMs += _lastRestMs;
    final int need = _layerConfig.quietNeedMs(_lastRestMs);
    if (_breathStreakMs < need) {
      _enterBreathing(kind: _restKindFor(latest.sceneId), roundMs: 0);
      return;
    }

    final LayerKind? kind = _sampleLayer();
    if (kind == null) {
      // 没抽中 / 候选为空：继续呼吸，且**不清零**纯静期。
      _enterBreathing(kind: _restKindFor(latest.sceneId), roundMs: 0);
      return;
    }
    final String? id = _lastSampledActionId;
    if (id == null) {
      _enterBreathing(kind: _restKindFor(latest.sceneId), roundMs: 0);
      return;
    }
    _playLayer(id, kind);
  }

  IdleRestKind _restKindFor(SceneId scene) => scene == SceneId.drowsy
      ? IdleRestKind.drowsy
      : IdleRestKind.idle;

  /// 取消停顿（统一入口）。**不补播、不计剩余**（设计 §2.3.4 零队列）。
  void _cancelRest() {
    _restTimer?.cancel();
    _restTimer = null;
    _inRest = false;
  }

  /// 用户手势 / 点击打断停顿（设计 §2.3.4 / G14）。
  ///
  /// 手势动作**不走调度器**（席位走 ShortEventBus 的 actionCues、浮窗走拖拽
  /// 分支），所以这里做两件事：
  /// 1. 取消当前停顿，让手势画面一帧内就能上屏；
  /// 2. 起一段**静默等待**（不产生任何决策）——手势演完自然回槽，而
  ///    「下一轮自主动作什么时候来」仍由本类决定。静默是必须的：此时若发
  ///    RestDecision，浮窗的 showSlot 会把手势的 drawable 顶掉。
  ///
  /// 静默等待不产生决策，因此 G1「相邻两条 PlayDecision 之间恰好一条
  /// RestDecision」不受影响（被取消的那条已经发过）。
  ///
  /// ## 静默长度为什么是「一整个 rest」而不是固定几百毫秒
  ///
  /// 固定一个短值会让手势刚演完就立刻接上一条自主动作（观感是「戳一下
  /// 反而更闹」）；用一次完整停顿则与正常节奏同源——用户戳完，她安静一会儿
  /// 再动，这正是「动一动、停一停」。
  ///
  /// **但它是 [IdleRestKind.idle] 而不是当前场景的档**：手势只发生在待机类，
  /// 且此刻 _current 为 null（没有在播的动作可当 roundMs 输入），所以用
  /// [_lastRoundMs] 这个「最近一条动作的一圈」当基准，抽不到时退回 0
  /// （公式自带下界，0 得到 idleMinMs）。
  void cancelRestForInteraction() {
    if (_restTimer == null) return;
    _cancelRest();
    final int durationMs = _rhythm.nextRestMs(
      kind: IdleRestKind.idle,
      roundMs: _lastRoundMs,
      settings: _settings,
    );
    _lastRestMs = durationMs;
    _restTimer = Timer(Duration(milliseconds: durationMs), _onRestElapsed);
  }

  String _slotOf(SceneId scene) =>
      slotOfScene?.call(scene) ??
      (scene == SceneId.drowsy ? 'drowsy' : 'idle');

  // ── 跨表面（§2.7） ──────────────────────────────────────────────────

  /// 换表面：**不重置 startedAt，不重排 timer**。
  ///
  /// 只派生一个新值（withSurface）并 emit 一次。目标表面收到同一个
  /// actionId 后自己从头解码播放——两个后端都没有 seek 能力，所以
  /// 「接着播」在实现上不存在（Kotlin 只有 start/stop，Flutter 的
  /// Image.asset 同样无 seek）。
  void rebindSurface(String surface) {
    _surface = surface;
    final ActiveAction? cur = _current;
    if (cur == null) return;
    final ActiveAction rebound = cur.withSurface(surface);
    _current = rebound;
    // **不动 _roundTimer**：它按 startedAt + roundMs 排，与表面无关。
    if (!_active.isClosed) _active.add(PlayDecision(rebound));
  }

  // ── 手动钉住（§2.8） ────────────────────────────────────────────────

  void _onManualKeyChanged() =>
      onManualSelectionChanged(tuning.manualArtKey.value);

  /// 调参面板的手动选中变化。
  ///
  /// 钉住 = 停表（不再产生 boundary，也就不会换动作）+ emit StopDecision
  /// （明确告知订阅方「现在由手动接管」）。解除 = 立刻按最新聚合重新起播。
  void onManualSelectionChanged(String? manualKey) {
    final bool pinned = manualKey != null;
    if (pinned == _manualPinned) return;
    _manualPinned = pinned;

    if (pinned) {
      _roundTimer?.cancel(); // 停表：不再产生 boundary
      _roundTimer = null;
      // 停顿也要停：钉住期间不许有任何由调度器决定的画面（G11）。
      _cancelRest();
      if (!_active.isClosed) _active.add(const StopDecision('pinned'));
      return;
    }

    final AggregatedActivity latest = readScene(); // 钉住期间可能切了好几次情景
    _latest = latest;
    _playScene(latest, reason: 'manual');
  }

  // ── 起播 ────────────────────────────────────────────────────────────

  void _playScene(
    AggregatedActivity scene, {
    required String reason,
    String? avoid,
    int fadeMs = 0,
  }) {
    // 首次进入：**先静后动**（设计 §2.2.6 / G7）。
    // 只在「第一次由调度器自主决定播什么」时发生一次，之后不再插入。
    if (reason == 'scene' &&
        !_introDone &&
        _rhythmOn &&
        _restEligible(scene.sceneId)) {
      _introDone = true;
      _enterRest(kind: IdleRestKind.intro, roundMs: 0);
      return;
    }
    final String? id = picker.pick(scene: scene.sceneId, avoid: avoid);
    if (id == null) return; // 该情景没有可播动作 → 保持现状（不报错）
    _play(id, reason: reason, fadeMs: fadeMs);
  }

  void _play(
    String actionId, {
    required String reason,
    LayerKind layerKind = LayerKind.performance,
    int fadeMs = 0,
  }) {
    final int? known = _roundMs[actionId];
    if (known != null) {
      _start(actionId, known, reason: reason, layerKind: layerKind, fadeMs: fadeMs);
      return;
    }
    unawaited(
      _resolveThenPlay(actionId, reason, layerKind: layerKind, fadeMs: fadeMs),
    );
  }

  /// 时长已解析：**同步**起播（定时器与 _current 在同一帧内一致）。
  void _start(
    String actionId,
    int roundMs, {
    required String reason,
    LayerKind layerKind = LayerKind.performance,
    int fadeMs = 0,
  }) {
    _playSeq++; // 顶掉所有还在飞的解析请求
    _roundTimer?.cancel();
    _cancelRest();
    _introDone = true;
    _lastRoundMs = roundMs;
    // 只有自主动作写 avoid 基准；情绪 / 呈现态 / 手势插播不写（§2.2.4）。
    // 层节目（L2/L3）也算自主：它的 avoid 基准就是「上一条演过的」，
    // 这样同一条不会连着演两遍（设计 §2.6）。
    if (reason == 'scene' || reason == 'manual' || reason == 'layer') {
      _lastPlayedActionId = actionId;
    }
    // 层节目起播 = 九条边的第一条（breathing → playing，设计 §3.10）。
    // 只在 `reason == 'layer'` 时走：覆盖动作也带 performance 层，但它由
    // [_takeCover] 先迁到 covered，不能再迁一次；情绪 / 呈现态 / 情景切换
    // 都是覆盖或旧语义路径，不属于三层。
    if (reason == 'layer') _transition(IdleLayerState.playing);
    _current = ActiveAction(
      actionId: actionId,
      roundMs: roundMs,
      startedAt: clock(),
      sceneId: _latest.sceneId,
      surface: _surfaceNow(),
      reason: reason,
    );
    _roundTimer = Timer(Duration(milliseconds: roundMs), _onBoundary);
    if (!_active.isClosed) {
      _active.add(
        PlayDecision(_current!, layerKind: layerKind, fadeMs: fadeMs),
      );
    }
  }

  Future<void> _resolveThenPlay(
    String actionId,
    String reason, {
    LayerKind layerKind = LayerKind.performance,
    int fadeMs = 0,
  }) async {
    final int seq = ++_playSeq;
    final int? ms = await _roundMsOf(actionId);
    if (seq != _playSeq) return; // 已被更晚的请求顶掉
    if (ms == null || ms <= 0) return; // 不可播：保持现状，不猜时长
    _start(actionId, ms, reason: reason, layerKind: layerKind, fadeMs: fadeMs);
  }

  Future<int?> _roundMsOf(String actionId) {
    final int? cached = _roundMs[actionId];
    if (cached != null) return Future<int?>.value(cached);
    final Future<int?>? inflight = _inflight[actionId];
    if (inflight != null) return inflight;

    final String? path = assetPathOf(actionId);
    if (path == null || path.isEmpty) return Future<int?>.value(null);

    final Future<int?> request = durations.roundMsOf(path).then((int? ms) {
      if (ms != null && ms > 0) _roundMs[actionId] = ms;
      return ms;
    });
    _inflight[actionId] = request;
    unawaited(request.whenComplete(() => _inflight.remove(actionId)));
    return request;
  }

  /// 预解析全部可播动作的一圈时长。
  ///
  /// **生产在 pack 加载成功后调一次**（PresenceCoordinator.start 的位置）。
  /// 不调也不会死——第一次要播某条时会懒解析——但那样第一次出现动作会晚
  /// 一个 I/O，且「有没有动作」取决于磁盘速度。预解析把这件事变成启动期
  /// 一次性成本。
  Future<void> preloadDurations({Iterable<String>? actionIds}) async {
    final Iterable<String> ids = actionIds ?? catalog.playableIds;
    await Future.wait(<Future<int?>>[
      for (final String id in ids) _roundMsOf(id),
    ]);
  }

  String _surfaceNow() => surfaceOf?.call() ?? _surface;

  /// 关闭：停表、解监听、关流。**幂等**。
  Future<void> dispose() async {
    tuning.manualArtKey.removeListener(_onManualKeyChanged);
    _roundTimer?.cancel();
    _roundTimer = null;
    _emotionTimeoutTimer?.cancel();
    _emotionTimeoutTimer = null;
    _cancelRest();
    _current = null;
    if (!_active.isClosed) await _active.close();
  }
}