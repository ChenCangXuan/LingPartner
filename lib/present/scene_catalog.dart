/// 情景 → 候选动作的**唯一**映射表（SPEC §1.3.9、§3.1）。
///
/// ## 为什么要有这一层
///
/// 「哪些动作属于哪个情景」与「哪些动作永不进池」这两件事，如果散在调度器、
/// 聚合器和渲染层里各判一次，三处必然分叉。分叉的表现是**安静的**：
/// 某条动作在 A 处被排除、在 B 处被放进候选，用户看到的是「偶尔卡一下」或
/// 「随机挑到一条语义不对的动作」，日志里什么都不会说。
///
/// 所以本文件是：**候选表 + 过滤规则的唯一实现处**。
///
/// ## 过滤规则（SPEC §1.3.9，顺序即实现顺序）
///
/// | # | 规则 | 为什么 |
/// |---|---|---|
/// | 1 | `handoffKeys`（`appear` / `vanish`）永不进池 | 它们只由表面切换驱动（SPEC H7）。把 `appear` 当可播动作会叠影，把 `vanish` 当可播会让角色凭空消失而状态仍是 `idle`（撒谎） |
/// | 2 | 不在 `stateSlots ∪ extraAnimations` 里的键不进池 | 防空名：候选表写错一个字母就是运行期空转，而空转不报错 |
/// | 3 | 手势类（`poke-left` / `poke-right` / `tickle`）不进情景池 | 走定向通道（§3.1.4）。随机到「被戳右边」等于把因果链打断 |
/// | 4 | 情景表为空（如 `unknown`）返回空列表 | 由调用方回落（保持现状），不猜 |
/// | 5 | 位移类（`mobility == 'locomotion'`）不进自动挑选池 | 位移只由显式指令驱动；自动随机到「走开」会让角色离开席位。这是纯包属性，来自 manifest |
/// | 6 | 时间窗（`availability`）按本地日历判定，空窗必须回落 | 节日/季节动作只在自己的窗口内出现；festival 槽空窗走 celebrate → warm → happy → 当天可播全集，仍空才出行内语义标签文本 |
///
/// ## 为什么 `playableIds` 来自 manifest 而不是「候选表并集」
///
/// SPEC §1.3.9 的片段用 `[..._slots, ..._table.values...]` 拼 `playableIds`，
/// 那样只得 21 条——手势、短事件、只由模型点名的动作根本不在任何情景表里。
/// 29 条的正确口径是 §3.2.1：**六槽 6 + `extraAnimations` 去掉两条交接后的 23**。
/// 所以这里以 manifest 为准（`fromManifest`），候选表只负责「哪条动作归哪个情景」。
///
/// 判据（§3.1.3 / §3.2.3，单测里有可执行版本）：
/// ```
/// 候选并集 ∪ 手势 ∪ 事件 ∪ 仅情绪点名  ==  playableIds.toSet()
/// playableIds.length == 29
/// ```
library;

import 'dart:math';

import 'action_policy.dart';
import 'action_slots.dart';
import 'activity_signal.dart';
import 'calendar_window.dart';
import 'pack_loader.dart';
import 'pack_validator.dart';

/// 手势类动作：**永不进任何情景候选池**（§3.1.4）。
///
/// 三条是**镜像关系**：`poke-left` 与 `poke-right` 的逐帧说明只差「头转向
/// 左/右」一处。若随机，用户点左半屏有 50% 概率看到角色向右看。
const Set<String> kGestureActions = <String>{'poke-left', 'poke-right', 'tickle'};

/// 短事件与唤醒：由 `ShortEventBus` 与呈现态驱动，不进情景池。
///
/// `waking` 另有 `MAJ-5` 一条通路（`catalog.preferred('waking')`），所以它必须
/// 在可播集合里，但**不在候选池里**——它不该被随机挑中。
const Set<String> kEventActions = <String>{'notification', 'waking'};

/// 只由模型 `[[emo:<id>]]` 点名到达的动作：不进情景池。
///
/// 其中 `happy` / `sad` / `sorry` / `sleepy` / `cheering` 同时是情景候选
/// （`completed` / `error` / `drowsy`），集合等式对「重复来源」是安全的：
/// 等式两边都是集合，重复不改变结果。
const Set<String> kEmotionOnlyActions = <String>{
  'smile-hearts',
  'thumbs-up',
  'surprised',
  'happy',
  'sad',
  'sorry',
  'sleepy',
  'cheering',
};

/// 交接动画的动作名（manifest `handoff.exit.sourceAction` /
/// `handoff.enter.sourceAction`）。**永不进候选池，也不在可播集合里。**
const Set<String> kHandoffActionKeys = <String>{'vanish', 'appear'};

/// 十个情景的候选表（SPEC §3.1.2 原文，顺序即 pick 的候选顺序）。
///
/// | 情景 | 候选 | 条数 |
/// |---|---|---|
/// | `idle` | `idle` `idle-look` `idle-spout` `idle-stretch` `music` | 5 |
/// | `drowsy` | `sleepy` `sleeping` | 2 |
/// | `listening` | `listening` | 1 |
/// | `thinking` | `thinking` | 1 |
/// | `replying` | `speaking` | 1 |
/// | `working` | `executing` `building` `carrying` `compacting` `conducting` | 5 |
/// | `waitingApproval` | `waiting_confirmation` | 1 |
/// | `waitingQuestion` | `waiting_confirmation` | 1 |
/// | `completed` | `cheering` `happy` | 2 |
/// | `error` | `error` `sad` `sorry` | 3 |
///
/// `unknown` **不在表里**：它是聚合器初值，只在启动瞬间出现（§3.2.1）。
///
/// 22 个槽位引用覆盖 21 条不同动作（`waiting_confirmation` 被两个等待态共用）。
/// 为什么每条情景只有这些：§3.1.2 的「为什么是这几条」列给了逐条理由，
/// 核心口径是「**不许为凑数把语义不对的动作塞进来**」——
/// 例如 `listening` 只有一条，因为把 `idle-look` 放进去会变成
/// 「一边听一边东张西望」，语义相反。
const Map<SceneId, List<String>> kSceneCandidates = <SceneId, List<String>>{
  SceneId.idle: <String>['idle', 'idle-look', 'idle-spout', 'idle-stretch', 'music'],
  SceneId.drowsy: <String>['sleepy', 'sleeping'],
  SceneId.listening: <String>['listening'],
  SceneId.thinking: <String>['thinking'],
  SceneId.replying: <String>['speaking'],
  SceneId.working: <String>[
    'executing',
    'building',
    'carrying',
    'compacting',
    'conducting',
  ],
  SceneId.waitingApproval: <String>['waiting_confirmation'],
  SceneId.waitingQuestion: <String>['waiting_confirmation'],
  SceneId.completed: <String>['cheering', 'happy'],
  SceneId.error: <String>['error', 'sad', 'sorry'],
};

/// 情景 → 候选动作的映射与过滤（唯一定义处）。
class SceneCatalog {
  /// 直接构造（单测与「显式给定表」的场合）。
  ///
  /// [slots] / [extraIds] 是 manifest 侧的**名字来源**（`stateSlots` 与
  /// `extraAnimations` 的键）。两者都为空时进入「表驱动退化模式」：
  /// 可播集合就是表里出现过的名字，规则 2 自动成立（没有外部名字可比对）。
  /// **生产路径永远走 [SceneCatalog.fromManifest]**。
  const SceneCatalog(
    this._table, {
    this.handoffKeys = kHandoffActionKeys,
    Map<String, bool> loops = const <String, bool>{},
    List<String> slots = const <String>[],
    List<String> extraIds = const <String>[],
    this.semanticPools = const <String, List<String>>{},
    this.gestureKeys = kGestureActions,
    this.locomotionIds = const <String>{},
    this.availability = const <String, Map<String, Object?>>{},
    this.hasRichScenePools = false,
    this.categories = const <String, String>{},
    this.resolvableIds = const <String>{},
    this.idleTiers = const <String, String>{},
  }) : _loops = loops,
       _slots = slots,
       _extraIds = extraIds,
       _locomotionIds = locomotionIds,
       _availability = availability,
       _categories = categories,
       _resolvableIds = resolvableIds,
       _idleTiers = idleTiers;

  /// 情景 → 动作 id 列表（有序；顺序即 pick 的候选顺序）。
  final Map<SceneId, List<String>> _table;

  /// 永不出现在候选池的键（交接动画：`appear` / `vanish`）。
  final Set<String> handoffKeys;

  /// 构造时传入的 loop 表（actionId → 是否循环）。
  final Map<String, bool> _loops;

  /// 六槽 id。
  final List<String> _slots;

  /// 动作池 id（manifest `extraAnimations` 的键，**不含交接**）。
  final List<String> _extraIds;

  /// 语义标签 -> 动作池映射（一对多随机化选播）。
  final Map<String, List<String>> semanticPools;

  /// 手势专用键集合（永不进随机情景池）。
  final Set<String> gestureKeys;

  /// 是否启用外部包多动作情景池（true 时各情景随机轮播而非钉死首条）。
  final bool hasRichScenePools;

  /// 位移类动作 id（来自 manifest 的 mobility 字段，纯包属性）。
  final Set<String> locomotionIds;

  /// 动作 id → 时间窗可用性（来自 manifest 的 availability 字段）。
  final Map<String, Map<String, Object?>> availability;

  /// 位移类动作 id 的内部视图（与 [locomotionIds] 同源）。
  final Set<String> _locomotionIds;

  /// 时间窗可用性的内部视图（与 [availability] 同源）。
  final Map<String, Map<String, Object?>> _availability;

  /// 动作 id → manifest 里的 `category`（批 IDLE-LAND 的移动类判据来源）。
  ///
  /// **真包可能整段没有这个字段**（dafeiyu-core 的条目只有 path/sha256/loop），
  /// 所以它是「有就用、没有就靠 id 前缀」的第二判据，不是唯一判据。
  final Map<String, String> categories;

  /// 能解析出非空动画路径的动作 id 集合（[isActionPlayable] 第 4 步的输入）。
  ///
  /// 生产由 `PresenceCoordinator` 用 `ActionPath.of` 求一遍传进来；空集表示
  /// 「这一层不知道路径」，此时第 4 步不否决（单测的小表都是这种情形）。
  final Set<String> resolvableIds;

  /// 动作 id → 空闲层级四值（breath / interlude / show / held）。
  ///
  /// 空表 = manifest 没声明，此时三层抽取拿不到任何候选——这是有意的：
  /// 缺省不能是「其余全部可播」（设计 §7.7 裁定一）。
  final Map<String, String> idleTiers;

  final Map<String, String> _categories;
  final Set<String> _resolvableIds;
  final Map<String, String> _idleTiers;

  /// 某条动作的 category 原值（null = manifest 没写）。
  String? categoryOf(String actionId) => _categories[actionId];

  /// 某条动作的空闲层级（null = manifest 没写 / 不在表里）。
  String? idleTierOf(String actionId) => _idleTiers[actionId];

  /// 这条动作此刻能不能播（[isActionPlayable] 的唯一入参装配点）。
  ///
  /// 第 4 步（能否解析出路径）只在 [resolvableIds] 非空时生效：空集代表
  /// 「这一层没接路径来源」，而不是「一条都解析不出来」。
  bool isPlayable(String actionId) {
    final bool pathKnown = _resolvableIds.isNotEmpty;
    return isActionPlayable(
      actionId,
      category: _categories[actionId],
      assetPath: pathKnown
          ? (_resolvableIds.contains(actionId) ? actionId : null)
          : 'path-source-unknown',
      isHandoff: handoffKeys.contains(actionId),
      isGesture: gestureKeys.contains(actionId),
    );
  }

  /// 从语义池（优先）或直接可播动作中挑选动作 id（一对多随机且避开上次刚播条目）。
  ///
  /// [now] 为空时取一次系统时间；本类不缓存「今天」，同一时刻多次调用结果稳定。
  /// 语义键先归一到槽位；候选来自本体键 + 归一到同一槽的别名键。
  /// 过滤顺序：可播 → 禁播（含位移类）→ 时间窗 → avoid（去空即撤销）。
  /// festival 槽空窗时走四级回落，其余槽保持原行为（最终 preferred）。
  String? pickForSemantic(
    String semanticId,
    Random random, {
    String? avoid,
    DateTime? now,
  }) {
    final DateTime moment = now ?? DateTime.now();
    final Set<String> playable = playableIds.toSet();
    final String key = normalizeSlotId(semanticId) ?? semanticId;

    List<String> collect(String slot) {
      final List<String> out = <String>[];
      final List<String>? body = semanticPools[slot];
      if (body != null) out.addAll(body);
      for (final MapEntry<String, List<String>> e in semanticPools.entries) {
        if (e.key != slot && normalizeSlotId(e.key) == slot) out.addAll(e.value);
      }
      final List<String> kept = <String>[];
      for (final String id in out) {
        if (!playable.contains(id)) continue;
        if (_veto(id)) continue;
        // 规则 7（批 IDLE-LAND）：移动类在**所有**自动路径上不可播，
        // 语义池是其中一条（设计 §4.5 路径 B）。
        if (!isPlayable(id)) continue;
        final Map<String, Object?> window =
            _availability[id] ?? const <String, Object?>{};
        if (!CalendarWindow.matches(window, moment)) continue;
        kept.add(id);
      }
      return kept;
    }

    final List<String> candidates = collect(key);
    if (candidates.isNotEmpty) {
      final List<String> avoided = avoid == null
          ? candidates
          : candidates.where((String id) => id != avoid).toList(growable: false);
      final List<String> pool = avoided.isEmpty ? candidates : avoided;
      return pool[random.nextInt(pool.length)];
    }

    if (key == 'festival') {
      for (final String fallback in kSlotFallback['festival'] ?? const <String>[]) {
        final List<String> fb = collect(fallback);
        if (fb.isNotEmpty) return fb[random.nextInt(fb.length)];
      }
      final List<String> all = <String>[];
      for (final String id in playableIds) {
        if (_veto(id)) continue;
        if (!isPlayable(id)) continue;
        final Map<String, Object?> window =
            _availability[id] ?? const <String, Object?>{};
        if (!CalendarWindow.matches(window, moment)) continue;
        all.add(id);
      }
      if (all.isNotEmpty) return all[random.nextInt(all.length)];
    }

    return preferred(key);
  }

  /// manifest 侧的合法名字全集（`stateSlots ∪ extraAnimations`）。
  Set<String> get _knownNames =>
      _slots.isEmpty && _extraIds.isEmpty
      ? const <String>{}
      : <String>{..._slots, ..._extraIds};

  /// 某情景的候选（已剔除 handoff 键；返回不可变列表）。
  ///
  /// 过滤四条见文件头。**顺序即优先级**：`ActionPicker` 的「沿用上次」与
  /// 随机抽样都按这个顺序取。
  List<String> candidatesOf(SceneId scene) => List<String>.unmodifiable(
    _filter(_table[scene] ?? const <String>[]),
  );

  /// 该动作是否循环（来自 manifest 的 `loop` 字段）。
  ///
  /// 六槽没有 `loop` 字段：槽位动画的语义就是「持续播放」，由
  /// [SceneCatalog.fromManifest] 统一登记为 `true`。未知 id 返回 `false`
  /// ——「不知道就当一次性」，播完立刻换，不会卡在一条静止动作上。
  bool isLooping(String actionId) => _loops[actionId] ?? false;

  /// 按动作 id 取（用于「必须有动作」的确定性兜底）。
  ///
  /// 返回 null 表示该 id 不在可播集合内（例如交接动画 `appear` / `vanish`）。
  /// 调用方（MAJ-5 的 `waking`）据此决定是否退回情景候选。
  String? preferred(String actionId) {
    if (!playableIds.contains(actionId)) return null;
    // 规则 7（设计 §4.5 路径 C）：点名到达的也必须过政策过滤——
    // 「移动类不调用」是结构性排除，不因为这条是模型点名的就开绿灯。
    if (!isPlayable(actionId)) return null;
    return actionId;
  }

  /// 全部可播动作 id（六槽 6 + 动作池 23 = 29）。
  ///
  /// 顺序：六槽按 manifest 声明顺序在前，动作池按声明顺序在后。
  /// **交接键一律剔除**（它们只由表面切换驱动，SPEC H7）。
  List<String> get playableIds {
    final Set<String> seen = <String>{};
    final List<String> out = <String>[];
    for (final String id in <String>[..._slots, ..._extraIds]) {
      if (handoffKeys.contains(id)) continue;
      if (!seen.add(id)) continue;
      out.add(id);
    }
    // 退化模式（没有 manifest 侧名字）：可播集合 = 表里出现过的名字。
    if (out.isEmpty) {
      for (final List<String> ids in _table.values) {
        for (final String id in ids) {
          if (handoffKeys.contains(id)) continue;
          if (!seen.add(id)) continue;
          out.add(id);
        }
      }
    }
    return List<String>.unmodifiable(out);
  }

  /// 从 manifest 构建（生产唯一入口）。
  ///
  /// [manifest] 来自 `PackLoader.load()`。这里只读三样东西：
  /// `stateSlots`（六槽）、`extraAnimations`（动作池 + `loop`）、
  /// `handoff`（交互动画的 `sourceAction`，用来强化 [handoffKeys]）。
  ///
  /// **不读时长**：一圈时长只在 `ActionDurationCache` 里（SPEC §2.6 的
  /// 唯一真源是 ANMF），本类若也读，就又多了一个时长来源。
  factory SceneCatalog.fromManifest(PackManifest manifest) {
    final List<String> slots = <String>[...manifest.stateSlots];
    final List<String> extra = <String>[
      for (final String id in manifest.extraAnimations.keys) id,
    ];

    // 交接键：常量兜底 + manifest 声明（`handoff.exit.sourceAction`）。
    // 两条来源都进集合：`extraAnimations` 名字若哪天被误塞进 `appear`，
    // 常量这一条仍然拦得住。
    final Set<String> handoff = <String>{...kHandoffActionKeys};
    for (final PackAssetDeclaration h in manifest.handoff.values) {
      final String? src = h.sourceAction;
      if (src != null && src.isNotEmpty) handoff.add(src);
    }

    final Map<String, bool> loops = <String, bool>{
      // 六槽：持续播放（槽位语义），登记为循环。
      for (final String slot in slots) slot: true,
      for (final MapEntry<String, ExtraAnimation> e
          in manifest.extraAnimations.entries)
        e.key: e.value.loop,
    };

    final Set<String> gestures = <String>{
      ...kGestureActions,
      if (manifest.gestures.drag != null) manifest.gestures.drag!,
      ...manifest.gestures.click,
    };

    final Set<String> locomotion = <String>{
      for (final MapEntry<String, ExtraAnimation> e
          in manifest.extraAnimations.entries)
        if (e.value.isLocomotion) e.key,
    };
    final Map<String, Map<String, Object?>> windows =
        <String, Map<String, Object?>>{
          for (final MapEntry<String, ExtraAnimation> e
              in manifest.extraAnimations.entries)
            if (e.value.availability.isNotEmpty) e.key: e.value.availability,
        };

    // 批 IDLE-LAND 三张附表的来源：语义分类（移动类判据）、空闲层级
    // （三层白名单）、可解析路径集合（政策第 4 步）。
    final Map<String, String> categories = <String, String>{
      for (final MapEntry<String, ExtraAnimation> e
          in manifest.extraAnimations.entries)
        if (e.value.category != null) e.key: e.value.category!,
    };
    final Map<String, String> tiers = <String, String>{
      for (final MapEntry<String, ExtraAnimation> e
          in manifest.extraAnimations.entries)
        e.key: e.value.idleTier,
      // 六槽不参与三层抽取（它们是「状态」，不是「节目」）。
    };
    // 可解析路径集合必须**含六槽**：槽位动画来自 stateSlots_assets，
    // 本来就不在 extraAnimations 里。漏掉六槽会让 listening / thinking /
    // replying 这类「只有槽位动画」的情景候选变空，画面直接被清掉。
    final Set<String> resolvable = <String>{
      ...slots,
      for (final MapEntry<String, ExtraAnimation> e
          in manifest.extraAnimations.entries)
        if (e.value.asset.path.trim().isNotEmpty) e.key,
    };

    final bool richPools = manifest.scenePools.isNotEmpty;
    final Map<SceneId, List<String>> table = richPools
        ? <SceneId, List<String>>{
            for (final SceneId s in SceneId.values)
              s: manifest.scenePools[s.wire] ??
                  manifest.scenePools[s.name] ??
                  kSceneCandidates[s] ??
                  const <String>[],
          }
        : kSceneCandidates;

    return SceneCatalog(
      table,
      handoffKeys: Set<String>.unmodifiable(handoff),
      loops: Map<String, bool>.unmodifiable(loops),
      slots: List<String>.unmodifiable(slots),
      extraIds: List<String>.unmodifiable(extra),
      semanticPools: manifest.semanticPools,
      gestureKeys: Set<String>.unmodifiable(gestures),
      locomotionIds: Set<String>.unmodifiable(locomotion),
      availability: Map<String, Map<String, Object?>>.unmodifiable(windows),
      hasRichScenePools: richPools,
      categories: Map<String, String>.unmodifiable(categories),
      resolvableIds: Set<String>.unmodifiable(resolvable),
      idleTiers: Map<String, String>.unmodifiable(tiers),
    );
  }

  /// 按已加载的包取**同一份**目录（生产侧唯一入口）。
  ///
  /// ## 为什么要有这个入口
  ///
  /// [SceneCatalog.fromManifest] 每次调用都要把 manifest 的六槽、动作池、
  /// 语义池、空闲层级重新摊成若干张不可变表。生产侧一轮对话里会问很多次
  /// （调度、行内语义池、诊断日志），每次都重摊，得到的是「内容相等但身份
  /// 不同的 N 份表」——不仅白费内存，还让「换了包，池子什么时候生效」
  /// 说不清。这里只摊一次，之后按内容摘要命中同一份。
  ///
  /// ## 缓存键为什么是 `manifest.contentHash`
  ///
  /// 换包（装新版、切包）时 `contentHash` 必变；而 `packVersion` 可能不变
  /// （同版本重传）、路径更可能不变（同名覆盖）。只认 `contentHash`：它是
  /// 内容字节的摘要，素材真变必变。
  ///
  /// ## 为什么 `null` 不缓存
  ///
  /// `pack == null` 是「这一轮还没有包」（数据层未就绪、包还在加载），不是
  /// 「这个包没有目录」。把 null 记进缓存会让随后第一次成功加载依旧拿到
  /// null——那等于把启动顺序钉成真源。
  ///
  /// ## 写法约束
  ///
  /// 本方法是**块体**：`scripts/check_idle_layer_policy.py` 的 `_function_body`
  /// 是朴素切块（签名行须以 `) {` 收尾），箭头表达式体会让它取不到函数体。
  static SceneCatalog? forPack(LoadedPack? pack) {
    if (pack == null) return null;
    final String key = pack.manifest.contentHash;
    if (key.isNotEmpty) {
      final SceneCatalog? hit = _forPackCache[key];
      if (hit != null) return hit;
    }
    final SceneCatalog built = SceneCatalog.fromManifest(pack.manifest);
    if (key.isNotEmpty) {
      // 软上限：换包频率极低，但同进程反复切包不该无界增长。整表清空比 LRU
      // 简单，且重建成本只是一次 `fromManifest`。
      if (_forPackCache.length >= _forPackCacheLimit) _forPackCache.clear();
      _forPackCache[key] = built;
    }
    return built;
  }

  /// [forPack] 的目录缓存（键 = `manifest.contentHash`）。
  static final Map<String, SceneCatalog> _forPackCache =
      <String, SceneCatalog>{};

  /// [forPack] 缓存的软上限（超过即整表清空）。
  static const int _forPackCacheLimit = 4;

  /// 规则 1-3 的唯一实现处：交接键、不在 manifest 名字全集、位移类。
  bool _veto(String id) {
    if (handoffKeys.contains(id)) return true;
    final Set<String> known = _knownNames;
    if (known.isNotEmpty && !known.contains(id)) return true;
    if (_locomotionIds.contains(id)) return true;
    return false;
  }

  List<String> _filter(List<String> raw) {
    final List<String> out = <String>[];
    for (final String id in raw) {
      if (_veto(id)) continue;
      if (gestureKeys.contains(id)) continue;
      // 规则 7（设计 §4.5 路径 A）：排在原四条之后——先按既有口径剔掉
      // 交接键 / 未知名字 / 手势，再按政策剔移动类与不可解析路径。
      if (!isPlayable(id)) continue;
      out.add(id);
    }
    return out;
  }

  /// 某一空闲层级的候选（设计 §7.7 裁定一：显式白名单，不做兜底）。
  ///
  /// [tier] 是四值之一（breath / interlude / show / held）。返回的是
  /// 「manifest 声明为该档 且 政策允许播」的 id，顺序即 manifest 声明顺序。
  /// 空列表是合法结果——调用方继续呼吸，绝不清空画面。
  List<String> layerCandidateIds(String tier) {
    final List<String> out = <String>[];
    for (final String id in <String>[..._slots, ..._extraIds]) {
      if (_idleTiers[id] != tier) continue;
      if (tier == kIdleTierBreath) {
        // 呼吸档不是「可播节目」，它由槽位动画承担；这里只用于诊断。
        out.add(id);
        continue;
      }
      if (!isPlayable(id)) continue;
      out.add(id);
    }
    return List<String>.unmodifiable(out);
  }

  /// 全部动作池 id（manifest `extraAnimations` 的键，含不可播的）。
  List<String> get extraIds => List<String>.unmodifiable(_extraIds);

  /// 诊断用：情景 → 候选 **条数**（不暴露内部列表）。
  Map<SceneId, int> get candidateCounts => <SceneId, int>{
    for (final SceneId s in SceneId.values) s: candidatesOf(s).length,
  };
}
