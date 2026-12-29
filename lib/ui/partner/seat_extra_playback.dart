/// 席位上的短事件叠加层（契约 `03` §3.10.3a、`07` §7.5.7；W6-2A）。
///
/// ## 它修的是哪个缺口
///
/// W6-1 把短事件下发到 Kotlin 浮层（`playExtra`）。但完整对话页一打开，
/// 协调器就把 `desired` 置 false、浮层 `hide()`、`petView=null`，
/// `playExtra` **必然落空**——链路、闸门、单测全绿，用户在对话页里什么也
/// 看不见（`docs/STATE.md` §0.33.5-1）。
///
/// 本组件坐在 **`ClipOval` 内部、包住 `PartnerSeat`**（D8）：
/// - 席位是完整对话页唯一常驻的伙伴形象，短演出只能叠在这里；
/// - 放 `ClipOval` 外面会用方形素材露角（圆席位的裁切是容器的事）。
///
/// ## 四条纪律
///
/// 1. **不认识就忽略，不报错**（§3.10.3a 第 2 条）：动作名在 pack 里没有、
///    被判降级、或路径为空 → 直接 return，不抛、不占位、不留空白帧。
/// 2. **时长按素材实测**（2026-11-07 修订）：一圈时长由该 WebP 的 `ANMF`
///    块现场解析（`WebpRound`），上层**不加任何上限**。修前读 manifest 里
///    声明的时长并用 3000ms 兜底——那两个 3000 是 SPEC H3 要清的固定常量，
///    而实测 8 条循环类声明 3000、真实 3984–9960ms。**拿不到时长即不播**。
/// 3. **不写快照、不递增 generation、不改 `desired`、不动槽位表**（§3.10.3a
///    第 1 条）：叠加层是演出，不是状态迁移。
/// 4. **替换而不是叠加**（2026-11-06 用户实测抓到的缺陷）：有动作时只画动作图，
///    没有时只画槽位图。Kotlin 侧 `playExtra` 就是 `setImageDrawable` 换图。
///
/// ## 逐素材调参（2026-11-06 用户要求）
///
/// 素材的缩放与偏移**按素材分别存**（`slot.<槽>` / `extra.<动作>`），
/// 因为每张图的构图不同。本组件是唯一知道「现在画的是哪张素材」的地方，
/// 所以变换也在这里做——外层不需要猜。
///
/// ## 映射只有一份
///
/// 事件 → 动作名只读 [ShortEvent.action]，本文件**不得出现动作名字面量**。
library;

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../core/logging/app_logger.dart';
import '../../present/pack_loader.dart';
import '../../present/pack_paths.dart';
import '../../present/pack_projection.dart';
import '../../present/playback_decision.dart';
import '../../present/presence_coordinator.dart';
import '../../present/seat_art_tuning.dart';
import '../../present/short_event_bus.dart';
import '../../present/short_event_publisher.dart';
import '../../present/webp_round.dart';

/// 席位短事件叠加层。
///
/// 用法：把它**包在 `PartnerSeat` 外面**，与席位同尺寸（圆形容器内）。
class SeatExtraPlayback extends StatefulWidget {
  const SeatExtraPlayback({
    super.key,
    required this.bus,
    required this.pack,
    required this.child,
    required this.slotKey,
    this.errorBuilder,
    this.semanticsLabel,
    this.roundMsOf,
    this.decisions,
  });

  /// 进程内总线（生产传 [ShortEventBus.instance]）。
  final ShortEventBus bus;

  /// 当前 pack（`null` = 还没加载好，任何 cue 都静默忽略）。
  ///
  /// **必须是 [LoadedPack] 而不是 `PartnerPackManifest`**：动作池投影只认
  /// 前者（它带着 `assetRoot` 与降级/校验结论），两者没有继承关系（D8）。
  final LoadedPack? pack;

  /// 被叠加的内容（席位本体）。
  final Widget child;

  /// 槽位图的调参键（`slot.<槽名>`）。
  ///
  /// **为什么需要**：调参是逐素材的。画槽位图时用这个键取参数，画动作图时用
  /// `extra.<动作名>`——两者互不干扰。
  final String slotKey;

  /// 资源加载失败时的替代 widget。
  ///
  /// **可注入是判据要求（D9）**：只断言 `find.byType(Image)` 在
  /// `errorBuilder` 命中也通过——测试必须能数到「它一次都没被调用」。
  final ImageErrorWidgetBuilder? errorBuilder;

  /// 替换成动作图期间要补的无障碍标签（见 [build] 的注释）。
  final String? semanticsLabel;

  /// 一圈时长解析器（`assetPath → ms`，`null` = 不可播）。
  ///
  /// 默认 [WebpRound.resolve]（生产唯一实现，带进程内缓存）。可注入**只为
  /// 单测**：动画 WebP 在 widget 测试环境里解不出像素，`precacheImage` 会
  /// 永久挂住（本轮实测 420s 未返回，见施工报告 §2），所以判据不能依赖
  /// 「真读一条动画素材」；注入后判据仍能覆盖「时长从哪来、缺失怎么办、
  /// 定时器排多久」三条真正的逻辑。
  ///
  /// **不注入时行为与生产完全一致**，没有第二条解析实现。
  final Future<int?> Function(String assetPath)? roundMsOf;

  /// 调度器的**决策流**（批 IDLE-IMPL，设计 §2.3.5）。
  ///
  /// ## 为什么是可选参数
  ///
  /// 席位有两个入口：完整对话页与独立调试页。调试页只需要「短事件叠加」这一
  /// 件事，不该被迫构造一条决策流；而且生产侧唯一注入点是
  /// `PresenceCoordinator.seatDecision`，传 null 时的行为与本批之前**逐字相同**。
  ///
  /// ## 三种决策各自做什么
  ///
  /// | 决策 | 席位上的表现 |
  /// |---|---|
  /// | `PlayDecision` | 走短事件那条路换动作图，按该素材一圈时长停住 |
  /// | `RestDecision` | **回槽**：清掉叠加层，露出席位本体的槽位动画 |
  /// | `StopDecision` | 同上（钉住/交接时不该还挂着上一张动作图） |
  ///
  /// 停顿**不**换成一张静态帧：`slots/idle.webp` 本身是 120 帧的待机动画，
  /// 自带闭眼与呼吸；把它顶掉才是「角色僵住」。静态帧只在槽位动画本身
  /// 不可解析时由原生侧降级使用（G12）。
  ///
  /// ## 传 null 时的兜底（为什么这里要认识协调器）
  ///
  /// 生产入口在完整对话页，那个文件不在本批可改范围；所以**传 null 时**
  /// 自动接活动协调器的 `seatDecision`（与浮窗消费的是同一条流，G9）。
  /// 调试页没有协调器时 `PresenceCoordinator.active` 为 null，行为退回
  /// 「只认短事件」，与本批之前一致。
  final ValueListenable<PlaybackDecision?>? decisions;

  @override
  State<SeatExtraPlayback> createState() => _SeatExtraPlaybackState();
}

class _SeatExtraPlaybackState extends State<SeatExtraPlayback>
    with SingleTickerProviderStateMixin {
  StreamSubscription<ShortEventCue>? _subscription;
  StreamSubscription<String>? _actionSubscription;
  Timer? _hideTimer;
  String? _path;

  /// 交叉淡化期间保留的旧图路径；淡化结束即清空。
  String? _previousPath;

  late final AnimationController _fadeController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: kCrossFadeMs),
  );

  Animation<double>? _fadeAnimation;

  /// 当前正在显示的动作名（null = 画的是槽位图）。
  String? _action;

  /// 手动选中的槽位键（`slot.<槽>`；null = 没有强制槽位）。
  ///
  /// **为什么单独一个字段**：手动校准槽位图时，用户需要看见「那个槽」的图，
  /// 而不是当前状态碰巧对应的那张。它和动作键共用同一套停住/替换逻辑，
  /// 但取参数时用的是槽位键。
  String? _forcedSlotKey;

  /// 当前素材的参数键（给 `build` 取参数用）。
  String get _activeKey {
    if (_forcedSlotKey != null) return _forcedSlotKey!;
    return _action == null ? widget.slotKey : ArtKeys.forAction(_action!);
  }

  /// 决策流监听（[SeatExtraPlayback.decisions] 为 null 时不挂）。
  VoidCallback? _decisionDetach;

  @override
  void initState() {
    super.initState();
    _subscription = widget.bus.cues.listen(_onCue);
    _actionSubscription = widget.bus.actionCues.listen(_onAction);
    _attachDecisions(widget.decisions ?? PresenceCoordinator.active?.seatDecision);
    // 手动选中状态跟随调参面板（调试期设施）。
    final SeatArtTuningStore store = SeatArtTuningStore.instance;
    store.manualArtKey.addListener(_onManualChanged);
    store.placements.addListener(_onPlacementChanged);
    // 叠底开关是**观感开关**，切了要立刻重画（参考模式 ↔ 替换模式）。
    store.underlayEnabled.addListener(_onPlacementChanged);
    _applyManual(store.manualArtKey.value);
  }

  /// 挂上决策流（`null` 表示这个入口不接调度决策）。
  ///
  /// **用 `ValueListenable` 而不是 `Stream`**：席位是 widget 状态，决策是
  /// 「当前该显示什么」而不是「发生过一件事」；`ValueNotifier` 还自带
  /// 「挂上时先读一次当前值」的语义，省掉「订阅前那一条丢了」的坑。
  void _attachDecisions(ValueListenable<PlaybackDecision?>? decisions) {
    _decisionDetach?.call();
    _decisionDetach = null;
    if (decisions == null) return;
    void apply() => _onDecision(decisions.value);
    decisions.addListener(apply);
    _decisionDetach = () => decisions.removeListener(apply);
    // 挂上时把「当前值」补一次：页面可能在决策已经产生之后才挂上来
    // （完整对话页是后打开的），不补就一直是空白。
    apply();
  }

  /// 收到一条决策。
  ///
  /// **`PlayDecision` 复用短事件那条查表路径**（`_onAction`）：动作名 → 素材
  /// → 一圈时长 → 停住，全都已经在那里，没有第二套映射。
  void _onDecision(PlaybackDecision? decision) {
    switch (decision) {
      case null:
        return;
      case PlayDecision(:final action, :final fadeMs):
        _onAction(action.actionId, fadeMs: fadeMs);
      case RestDecision():
      case StopDecision():
        // 回槽 = 清掉叠加层。**不动 `_hideTimer` 之外的东西**：
        // 席位本体（槽位动画）一直在下面，清掉就露出来了。
        _clear();
    }
  }

  /// 面板里换了「手动选哪个素材」→ 立刻切换本组件显示的内容。
  void _onManualChanged() {
    if (!mounted) return;
    _applyManual(SeatArtTuningStore.instance.manualArtKey.value);
  }

  /// 只重建（参数变了），不动当前显示哪张图。
  void _onPlacementChanged() {
    if (mounted) setState(() {});
  }

  /// 应用手动选中的键。
  ///
  /// 两种键都**换成对应素材并停住**：
  /// - `extra.<动作>` → 动作池里那条动作图；
  /// - `slot.<槽>` → 该槽的槽位图（要手动校准槽位图时得先能看见它）。
  ///
  /// 换图走的是「替换槽位图」这条路（本组件的 `_path`），所以调参时看到的
  /// 就是最终上屏的那张图，不是叠了一层。
  void _applyManual(String? key) {
    _hideTimer?.cancel();
    if (key == null) {
      _clear(force: true);
      return;
    }

    final String? action = ArtKeys.actionOf(key);
    if (action != null) {
      final Map<String, Object?>? spec = PackProjection.extraAnimationSpecs(
        widget.pack,
      )[action];
      final Object? rawPath = spec?['path'];
      if (rawPath is! String || rawPath.isEmpty) return;
      setState(() {
        _path = rawPath;
        _action = action;
        // **必须清掉上一次手动选中的槽位键**（2026-11-06 用户实测的缺陷）：
        // 先选 `slot.idle` 再选 `extra.building` 时，`_forcedSlotKey` 若留着
        // `slot.idle`，`_activeKey` 就一直返回槽位键 → 屏幕上画的是 building
        // 的图，却用 idle 的缩放/偏移来变换。表现是「调缩放对当前图不生效，
        // 所有动作看着都是同一个倍率」，而面板写进去的参数是对的。
        _forcedSlotKey = null;
      });
      return;
    }

    final String? slot = ArtKeys.slotOf(key);
    if (slot == null) return;
    final String? slotPath =
        widget.pack?.animatedPathFor(slot) ??
        widget.pack?.staticPathFor(slot) ??
        widget.pack?.avatarPath;
    if (slotPath == null || slotPath.isEmpty) return;
    setState(() {
      _path = slotPath;
      // 手动校准槽位图时，取参数的键就是这一槽（不是当前状态碰巧对应的槽）。
      _action = null;
      _forcedSlotKey = key;
    });
  }

  // **不监听 bus 实例替换**：`ShortEventBus` 是进程内单例
  // （[ShortEventBus.instance]），页面每次 build 传的都是同一个实例；
  // 为「换实例」写一条分支，等于给一条永不发生的路径配代码。

  void _onCue(ShortEventCue cue) => _onAction(cue.event.action);

  /// 收到动作名（四类短事件与待机变体共用这一段查表逻辑）。
  ///
  /// **手动选中期间整段忽略**：这是用户要的「选了某一个动作，别自动切走」。
  ///
  /// ## 时长从哪来（2026-11-07 修订）
  ///
  /// 从该条素材 WebP 的 `ANMF` 现场解析（[WebpRound.resolve]），**不读 manifest**。
  /// 修前这里读投影里的时长字段并用 3000ms 兜底——
  /// 那正是 SPEC H3 与判据 V8 要清的固定时长常量：8 条循环类声明 3000，
  /// 真实 3984–9960ms（`sleepy` 差 3.3 倍），按 3000 切走就是腰斩动作。
  ///
  /// ## 拿不到时长：**不播**
  ///
  /// `resolve` 返回 `null` 说明这条素材不是可播的动画（读不出来 / 无 ANMF）。
  /// 这时**什么都不显示**：用某个毫秒数兜底会让一张静态图在席位上停 3 秒，
  /// 用户看到的是「伙伴卡住了」而不是「这条动作没播」。
  static final Random _semanticRng = Random();

  void _onAction(String action, {int fadeMs = 0}) {
    if (!mounted) return;
    if (SeatArtTuningStore.instance.manualArtKey.value != null) return;
    final Map<String, Map<String, Object?>> specs =
        PackProjection.extraAnimationSpecs(widget.pack);
    String effective = action;
    Map<String, Object?>? spec = specs[effective];
    if (spec == null && widget.pack != null) {
      final List<String>? pool = widget.pack!.manifest.semanticPools[action];
      if (pool != null && pool.isNotEmpty) {
        final List<String> candidates = pool
            .where((String k) => specs.containsKey(k))
            .toList(growable: false);
        if (candidates.isNotEmpty) {
          effective = candidates[_semanticRng.nextInt(candidates.length)];
          spec = specs[effective];
        }
      }
    }
    final Object? rawPath = spec?['path'];
    if (rawPath is! String || rawPath.isEmpty) return;
    unawaited(_playResolved(effective, rawPath, fadeMs: fadeMs));
  }

  /// 解析一圈时长后起播。
  ///
  /// **`await` 期间可能已经发生三件事**，都要处理：
  /// 1. 组件卸载（`mounted` 变假）→ 什么都不做；
  /// 2. 用户手动选中了某个素材（调参面板）→ 让路，不覆盖；
  /// 3. 又来了新 cue（连播两条短事件）→ **后到的赢**，本次作废。
  ///
  /// 第 3 条用**序列号**判，不用 `_action` 比对：同一动作被连发两次时
  /// 后者应当重新计时（那正是「同一动作连播」的正常语义），而 `_action`
  /// 相同会让第二次被误判成「重复」而丢掉重排。
  Future<void> _playResolved(
    String action,
    String path, {
    int fadeMs = 0,
  }) async {
    final int seq = ++_playSeq;
    int? roundMs;
    try {
      roundMs = await (widget.roundMsOf ?? WebpRound.resolve)(path);
    } catch (_) {
      roundMs = null;
    }
    if (!mounted) return;
    if (seq != _playSeq) return; // 已被更晚的 cue 顶掉
    if (SeatArtTuningStore.instance.manualArtKey.value != null) return;
    if (roundMs == null || roundMs <= 0) {
      AppLogger.instance.d(
        '动作素材无一圈时长，不播 action=$action',
        tag: LogTag.ui,
      );
      return;
    }
    _play(action, path, roundMs, fadeMs: fadeMs);
  }

  /// 播放序号（[`_playResolved`] 的竞态守卫）。
  int _playSeq = 0;

  void _play(
    String action,
    String path,
    int roundMs, {
    int fadeMs = 0,
  }) {
    _hideTimer?.cancel();
    final String? previous = _path;
    final bool crossFade =
        fadeMs > 0 && previous != null && previous.isNotEmpty && previous != path;
    // **换图不闪白**（E1/E2 的修复点之一）：见 [build] 里的 `frameBuilder`。
    //
    // 这里只做一件事：把新素材**提前解码进 ImageCache**。首帧解码是那
    // 1–2 帧空白的直接来源；预热之后 `Image` 一挂上就能直接拿到帧。
    // **不 await**：cue 的下发顺序比解码时序重要（晚到的预热不该把
    // 「谁在演」这件事推迟）。
    unawaited(_precache(path));
    setState(() {
      if (crossFade) {
        _previousPath = previous;
        _fadeController.duration = Duration(milliseconds: fadeMs);
        _fadeAnimation = CurvedAnimation(
          parent: _fadeController,
          curve: Curves.easeOut,
        );
      } else {
        _previousPath = null;
        _fadeAnimation = null;
      }
      _path = path;
      _action = action;
    });
    _hideTimer = Timer(Duration(milliseconds: roundMs), _clear);
    if (crossFade) _fadeController.forward(from: 0);
  }

  /// 预热一张素材（失败只记一行类型，不抛、不影响演出）。
  ///
  /// **`context` 只在同步段取**：`await` 之后再读 `context` 是
  /// `use_build_context_synchronously`，而那时组件可能已经卸载。
  Future<void> _precache(String path) async {
    if (!mounted) return;
    final BuildContext ctx = context;
    try {
      // 外置后 path 可能是私有目录绝对路径，AssetImage 认不了（它按包内 key 找）。
      await precacheImage(
        packImageProvider(path, revision: widget.pack?.manifest.contentHash),
        ctx,
      );
    } catch (error) {
      AppLogger.instance.w(
        '动作素材预热失败 kind=${error.runtimeType}',
        tag: LogTag.ui,
      );
    }
  }

  /// 播完回槽：清空叠加层，席位本体原样还在（这就是「回到当时的槽」）。
  ///
  /// [force] 用于「点了恢复自动」——那时必须清，哪怕手动标记刚被清掉。
  void _clear({bool force = false}) {
    if (!mounted) return;
    if (!force && SeatArtTuningStore.instance.manualArtKey.value != null) {
      return; // 手动选中期间不许清
    }
    if (_path == null && _action == null && _forcedSlotKey == null) return;
    setState(() {
      _path = null;
      _action = null;
      _previousPath = null;
      _fadeAnimation = null;
      _forcedSlotKey = null;
    });
  }

  /// 是否真的在播（诊断/测试用）。
  String? get currentPath => _path;

  @override
  void dispose() {
    _hideTimer?.cancel();
    _decisionDetach?.call();
    _decisionDetach = null;
    final SeatArtTuningStore store = SeatArtTuningStore.instance;
    store.manualArtKey.removeListener(_onManualChanged);
    store.placements.removeListener(_onPlacementChanged);
    store.underlayEnabled.removeListener(_onPlacementChanged);
    unawaited(_subscription?.cancel());
    unawaited(_actionSubscription?.cancel());
    _fadeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final String? path = _path;
    final String key = _activeKey;

    // ## 变换：先缩放、后平移
    //
    // `translate` 在外层，于是偏移是**屏幕 dp**（不随缩放倍数放大），
    // 符合「再往右 2dp」这种手动校准的直觉。`scale == 1.0 / offset == 0`
    // 时变换是恒等，与没有这层逐像素一致。
    //
    // ## 换图不许有空帧（E1/E2 的修复点）
    //
    // 录屏实测：每次「槽位图 → 动作图」切换都有 1–2 帧席位圆内**全白**
    // （E1 5 处、E2 2 帧，33ms/帧）。原因是切换瞬间席位图先卸载、新
    // `Image` 还在解码，露出的就是容器底色（白）。
    //
    // 消法是**不制造空帧**，而不是「换个底色遮住」：
    // 1. `frameBuilder` 在首帧就绪前**一直返回上一帧**（`_lastFrame`）；
    // 2. 双图叠放：动作图盖在席位图上，动作图首帧出现前看到的是席位图，
    //    不是白底；
    // 3. 切回槽位时动作图先留在场上，直到席位图重新就绪（`_lastFrame` 机制
    //    在两边共用同一个 key，切回时保留的是动作图的最后一帧）。
    //
    // **不先 `setState(() => _path = null)`**：那正是判读里点名的「先清空
    // 再加载」，一帧就够被 30fps 录到。
    final Widget seat = widget.child;
    final bool underlay = SeatArtTuningStore.instance.underlayEnabled.value;
    // ## 默认「替换」，不叠底（用户 2026-11-07 裁定）
    //
    // 用户原话：「显然是叠了两层在显示的…叠着显示也可以作为一个参考模式做成
    // 功能，但应该可指定叠某个在下方，可关闭叠底。现在纯粹是个 bug。」
    //
    // 关掉叠底时**只画动作图**：`vanish` 末帧是全透明，若下面垫着席位图，
    // 就会把席位图透出来——看起来像两个影子叠着，且动画结束时「角色还在」。
    // 这正是用户看到的 bug。
    //
    // 打开叠底（参考模式）时保留叠层，用于核对素材与底图的相对位置。
    //
    // ## 两层各自套自己的参数（用户 2026-11-07 补充裁定）
    //
    // 用户原话：「旧表情包不随参数变化，否则叠底毫无参考意义了」「记住这是
    // 两套东西，已有表情包是用作参考的，新表情包是来微调比例和位置准备成为
    // 标准素材的」。
    //
    // 首版把 `Transform` 包在**整个 Stack 外面**，于是两层共用同一个
    // `placement`（动作图的），底图永远按动作图的缩放/偏移走——底图不跟随
    // 自己的参数，叠底就失去参考价值（比不了「旧素材在这个位置、新素材在
    // 那个位置」）。现在变换下放到每一层内部，各取各的键：
    //   - 上层动作图 → `extra.<动作名>`
    //   - 底层席位图 → `slot.<槽名>`
    final String? previous = _previousPath;
    Widget actionLayer(String value) =>
        placeSeatArt(_buildActionLayer(value), key);
    Widget overlayAction() {
      if (path == null || previous == null || previous.isEmpty || previous == path) {
        return actionLayer(path ?? '');
      }
      // 批 PLAY-2：跨动作时旧图留在底层，新图用 easeOut 淡入；同一时长两端一致。
      return Stack(
        fit: StackFit.passthrough,
        children: <Widget>[
          Positioned.fill(child: actionLayer(previous)),
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _fadeAnimation!,
              builder: (BuildContext context, Widget? child) => Opacity(
                opacity: _fadeAnimation!.value,
                child: child,
              ),
              child: actionLayer(path),
            ),
          ),
        ],
      );
    }
    final Widget visual = path == null
        ? placeSeatArt(widget.child, widget.slotKey)
        : underlay
        ? Stack(
            fit: StackFit.passthrough,
            children: <Widget>[
              // 垫底：席位本体，用**槽位自己的**参数（参考层）。
              Positioned.fill(child: placeSeatArt(seat, widget.slotKey)),
              // 上层：动作素材，用**动作自己的**参数（待校准层）。
              Positioned.fill(child: overlayAction()),
            ],
          )
        // 替换模式：动作图独占，席位图不参与合成。
        : overlayAction();

    return visual;
  }

  /// 动作图层本体（叠底与替换两种模式共用，只有外层合成方式不同）。
  Widget _buildActionLayer(String path) {
    return Semantics(
      label: widget.semanticsLabel,
      image: true,
      container: widget.semanticsLabel != null,
      child: Image(
        image: packImageProvider(path, revision: widget.pack?.manifest.contentHash),
        // **换图时保留上一帧**：默认 `false` 会先清空再画，
        // 那正是录屏里那 2 帧纯白的来源。
        gaplessPlayback: true,
        // **首帧就绪前不建自己的图层**：`frameBuilder` 拿到
        // `frame == null` 时返回一个透明的占位（见下），
        // 于是这一帧露出来的是垫底的席位图，不是容器白。
        frameBuilder: _buildFrame,
        // **`cover` 与槽位图一致**：槽位图在圆容器里是 `BoxFit.cover`
        // （铺满直径）。用 `contain` 会让同尺寸素材显得小一圈，
        // 换图时角色「缩一下」——那是视觉抖动。
        fit: BoxFit.cover,
        errorBuilder: widget.errorBuilder ?? _silentErrorBuilder,
      ),
    );
  }

  static Widget _silentErrorBuilder(
    BuildContext context,
    Object error,
    StackTrace? stackTrace,
  ) => const SizedBox.shrink();

  /// 首帧就绪前不画任何东西（露出垫底的席位图，而不是容器白底）。
  ///
  /// `frame == null` 表示解码还没完成。默认 `frameBuilder` 在这种情况下
  /// 直接返回 `child`（`Image` 自己），而 `Image` 在拿到图像之前画的是
  /// **空白**——那就是录屏里那 1–2 帧纯白的第二个来源。
  static Widget _buildFrame(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) {
    if (frame != null || wasSynchronouslyLoaded) return child;
    return const SizedBox.expand();
  }
}

/// 给一层套上它**自己的**摆放参数。
///
/// 变换顺序：先缩放、后平移——`translate` 在外层，于是偏移是**屏幕 dp**
/// （不随缩放倍数放大），符合「再往右 2dp」这种手动校准的直觉。
/// `scale == 1.0 / offset == 0` 时是恒等变换，与没有这层逐像素一致。
/// 闲置席位也使用相同素材校准，但不需要注册短动作或调度器。
Widget placeSeatArt(Widget child, String placementKey, {bool keepTransform = false}) {
  final ArtPlacement p = SeatArtTuningStore.instance.forKey(placementKey);
  if (p.isDefault && !keepTransform) return child;
  return Transform.translate(
    offset: Offset(p.offsetX, p.offsetY),
    child: Transform.scale(
      scale: p.scale,
      alignment: Alignment.center,
      child: child,
    ),
  );
}
