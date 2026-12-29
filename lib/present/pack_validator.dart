/// pet pack 校验器（契约 `03` §3.10.2、§3.10.5；S11）。
///
/// **五类稳定错误码**（§3.10.5 原文「校验器对缺槽、缺表情、文件缺失、hash 不符和
/// 版本不升返回稳定错误码」）：
/// 1. `manifest_invalid` —— manifest 本身缺字段/类型错；
/// 2. `slot_missing` —— 缺状态槽；
/// 3. `emotion_missing` —— 缺基础表情；
/// 4. `asset_missing` —— 文件不存在；
/// 5. `hash_mismatch` —— 内容哈希不符；
/// 6. `version_not_bumped` —— hash 改了但版本没升。
///
/// 失败**按表面回退静态形象或文本，不阻塞对话**（§3.10.5 末句）。
///
/// 两条本文件特别守的纪律：
/// - **六槽是闭集，manifest 只能声明其成员，不得创造槽位**；
/// - **八个基础表情是生产下限**，新增必须增图 + 增 manifest 项 + 升 `packVersion`。
library;

import 'calendar_window.dart' show CalendarWindow;

/// 校验错误码（**稳定、可 grep**）。
enum PackErrorCode {
  /// manifest 本身不合法（缺字段、类型错、JSON 坏）。
  manifestInvalid('manifest_invalid'),

  /// 缺状态槽（六槽闭集里的某个没有资源）。
  slotMissing('slot_missing'),

  /// 缺基础表情（八表情下限里的某个没有资源）。
  emotionMissing('emotion_missing'),

  /// 文件不存在。
  assetMissing('asset_missing'),

  /// 内容哈希不符。
  hashMismatch('hash_mismatch'),

  /// hash 改了但版本没升（**构建错误**，§3.10.2 末段）。
  versionNotBumped('version_not_bumped'),

  /// 声明了闭集外的槽位（不得创造槽位）。
  slotNotInClosedSet('slot_not_in_closed_set'),

  /// 八个基础表情的 hash 全同（占位图冒充，S11 明文）。
  identicalPlaceholderAssets('identical_placeholder_assets'),

  /// 两个槽位动画的 hash 相同（两个状态播同一段动画 = 该状态没做）。
  identicalSlotAssets('identical_slot_assets'),

  /// 动作池违规（重名、缺文件、`sourceAction` 指向不存在的动作）。
  extraAnimationInvalid('extra_animation_invalid'),

  /// 动作池条目里声明了时长（`minDisplayMs` / `playMs`）。
  ///
  /// 时长唯一来源是该 WebP 的 `ANMF` 块（契约 `03` §3.10.3a 纪律 3、
  /// SPEC §7.1.5）。接受 manifest 里的时长等于接受第二个真源。
  extraDurationDeclared('extra_duration_declared'),

  /// 交接演出段违规（`handoff`）。
  ///
  /// 结构违规：keys 不是恰好 `{exit, enter}`、条目带 `loop`/时长字段、
  /// `sourceAction` 缺失或落回动作池。**文件/哈希问题仍用
  /// [assetMissing] / [hashMismatch]**，与其它资源位同一套稳定错误码。
  handoffInvalid('handoff_invalid'),

  /// 版本低于要求的最低兼容版本。
  incompatibleVersion('incompatible_version'),

  /// availability 段写了本机不认识的键名，或值形态不合法。
  ///
  /// 键名闭集是 calendar / season / weekday / hour（判定见 [CalendarWindow]）；
  /// 越界键名与非法值共用一个码——对调用方来说都是「这个包声明了本机判定
  /// 不了的应景条件」，处置相同：不阻装、不阻播，只在构建日志里点名。
  /// 拆成两个码只会让分支翻倍而结论不变
  /// （裁定见 docs/decisions/2026-11-27-W4-5四项契约裁定.md 第三条）。
  availabilityUnknownKey('availability_unknown_key');

  const PackErrorCode(this.wire);

  final String wire;
}

/// 一条校验失败。
class PackViolation {
  const PackViolation({
    required this.code,
    required this.detail,
    this.path,
    this.slot,
    this.emotionId,
  });

  final PackErrorCode code;

  /// 人读细节（**不含量产路径泄露**以外的敏感信息——这本来就是构建产物）。
  final String detail;

  /// 出问题的资源路径（相对 pack 根）。
  final String? path;

  final String? slot;
  final String? emotionId;

  Map<String, Object?> toJson() => <String, Object?>{
    'code': code.wire,
    'detail': detail,
    if (path != null) 'path': path,
    if (slot != null) 'slot': slot,
    if (emotionId != null) 'emotionId': emotionId,
  };

  @override
  String toString() => '${code.wire}: $detail';
}

/// 校验结果。
class PackValidation {
  const PackValidation({required this.violations});

  const PackValidation.ok() : violations = const <PackViolation>[];

  final List<PackViolation> violations;

  bool get ok => violations.isEmpty;

  /// 按错误码去重计数（构建日志用）。
  Map<String, int> get summary {
    final Map<String, int> out = <String, int>{};
    for (final PackViolation v in violations) {
      out[v.code.wire] = (out[v.code.wire] ?? 0) + 1;
    }
    return out;
  }

  /// 严重到「整包不可用」的错误码（其余可降级）。
  ///
  /// 按 §3.10.5：「失败按表面回退静态形象或文本，**不阻塞对话**」——
  /// 所以即便有 violation，也不该让 App 起不来。
  bool get blocksPackInstall => violations.any(
    (PackViolation v) =>
        v.code == PackErrorCode.manifestInvalid ||
        v.code == PackErrorCode.incompatibleVersion,
  );
}

/// manifest 里声明的资源。
class PackAssetDeclaration {
  const PackAssetDeclaration({
    required this.path,
    required this.sha256Hex,
    this.bytes,
    this.sourceAction,
  });

  final String path;
  final String sha256Hex;
  final int? bytes;

  /// 这个资源位是由动作池里的哪条动作派生的（契约 §3.10.5）。
  ///
  /// 「一套动作池派生全部资源位」之后，`avatar` / `static/idle` / `emoji/neutral`
  /// 三者的**字节必然相同**——那是设计要求。要判断「是不是真画了」，
  /// 必须看它们是否来自**不同的动作**，而不是看 hash 是否相同。
  /// 运行时渲染层不读这个字段，它只用于构建期与校验期的身份比对。
  final String? sourceAction;
}

/// 一个槽位的资源声明。
class PackSlotAssets {
  const PackSlotAssets({required this.animated, this.staticFrame});

  /// 透明动画 WebP（animated 档）。
  final PackAssetDeclaration animated;

  /// 该槽独立的静态关键帧。
  ///
  /// **必须是 pack 中独立声明的资源**，不在运行时现解码动画取帧（§3.10.3）。
  final PackAssetDeclaration? staticFrame;
}

/// 空闲层级四值（批 IDLE-LAND，设计 §7.7 裁定一）。
///
/// 这四个常量是**读取侧的唯一真源**：装载器按它们做白名单，写侧
/// `tools/packgen/classify.py` 产出同名字符串。两侧不得各写一份。
const String kIdleTierBreath = 'breath';
const String kIdleTierInterlude = 'interlude';
const String kIdleTierShow = 'show';
const String kIdleTierHeld = 'held';

/// 空闲层级闭集（顺序即文档顺序）。
const List<String> kIdleTiers = <String>[
  kIdleTierBreath,
  kIdleTierInterlude,
  kIdleTierShow,
  kIdleTierHeld,
];

/// 把 manifest 里的 `idleTier` 原值收敛到四值闭集；不认识的（含缺失）一律
/// [kIdleTierHeld]。
String normalizeIdleTier(Object? raw) {
  if (raw is! String) return kIdleTierHeld;
  return kIdleTiers.contains(raw) ? raw : kIdleTierHeld;
}

/// 动作池里的一条动作（契约 §3.10.3a）。
///
/// **不是状态槽**：它是叠加在当前槽之上的短演出，播完回到当时的槽。
/// 与 `stateSlots` 正交，不参与槽位判定。
///
/// **一圈时长不在这里**：本类只承载 manifest 声明的静态字段。一条动作的
/// 一圈时长由该 WebP 的 `ANMF` 块在运行期解析，唯一实现是
/// `WebpRound`（`lib/present/webp_round.dart`）。manifest 里出现
/// `minDisplayMs` / `playMs` 一律由校验器判 `extra_duration_declared`
/// （见 [PackManifest.extraAnimationRawKeys]）。
class ExtraAnimation {
  const ExtraAnimation({
    required this.id,
    required this.asset,
    required this.loop,
    this.availability = const <String, Object?>{},
    this.mobility = 'stationary',
    this.idleTier = kIdleTierHeld,
    this.category,
  });

  /// 动作名（manifest 里 `extraAnimations` 的 key）。
  final String id;

  final PackAssetDeclaration asset;

  /// 是否循环播放。
  ///
  /// `true` = 一圈接一圈；`false` = 播完一圈回当前槽。这是**行为选择**，
  /// 与时长无关——时长来自素材字节（[WebpRound]）。
  final bool loop;

  /// 时间窗可用性（由转换器写入，运行时只读）。
  ///
  /// 缺省空 Map 表示全年全天、不受时间窗约束；值原样保留
  /// （允许 List / int / String）。三字段缺失即默认
  /// （全年全天 / 可播 / 普通表演），不得因缺失拒包。
  final Map<String, Object?> availability;

  /// 移动性（由转换器写入，运行时只读）：`locomotion` / `stationary`。
  ///
  /// 缺省 `stationary`（可播）；缺失或非法值一律按缺省处理，不得因缺失拒包。
  final String mobility;

  /// 空闲层级（由转换器写入，运行时只读），四值（批 IDLE-LAND）：
  ///
  /// - `breath`：只配当呼吸素材，**不**作为任何节目被抽取；
  /// - `interlude`：待机小节目（L2），哈欠 / 伸懒腰 / 小憩这类；
  /// - `show`：表演节目（L3），涮火锅 / 跳舞 / 堆雪人这类完整演出；
  /// - `held`：**不进任何自动层**，只能被模型点名或用户点击触发。
  ///
  /// 缺省 **`held`**：缺失或非法值一律按缺省处理，不得因缺失拒包。
  /// 取缺省而不是 `show` 是有意的——任何新动作自动升格成表演，正是
  /// 「待机时一路滚播别的东西」的成因（设计 §7.7 裁定一）。
  final String idleTier;

  /// manifest 里的语义分类原值（`吃喝` / `移动` / `玩耍` …）。
  ///
  /// 缺省 null 表示**这个包根本没写这个字段**（`dafeiyu-core` 的条目只有
  /// path/sha256/loop）。移动类判据因此不能只靠它，还得靠 `act_move_` 前缀
  /// （设计 §4.3 的「或」关系）。
  final String? category;

  /// 是否为位移类动作。
  bool get isLocomotion => mobility == 'locomotion';

  /// 是否为幕间空闲动作（L2 待机小节目）。
  bool get isIdleInterlude => idleTier == kIdleTierInterlude;

  /// 是否为表演节目（L3）。
  bool get isIdleShow => idleTier == kIdleTierShow;

  /// 是否只配当呼吸素材。
  bool get isIdleBreath => idleTier == kIdleTierBreath;

  /// 是否只能被点名 / 点击，永不进自动层。
  bool get isIdleHeld => idleTier == kIdleTierHeld;
}

/// 圆形席位与行内表情共享的单角色全局固定裁切视口（`08` §8.13）。
///
/// 归一化坐标以整帧方形素材（`[0..1] x [0..1]`）为准，从待机动作基线
/// 一次性测得；同一角色包全部动作共用，杜绝逐动作跳变。
class SeatViewport {
  const SeatViewport({
    this.scale = 1.0,
    this.anchorX = 0.5,
    this.anchorY = 0.5,
  });

  final double scale;
  final double anchorX;
  final double anchorY;

  bool get isIdentity =>
      (scale - 1.0).abs() < 1e-4 &&
      (anchorX - 0.5).abs() < 1e-4 &&
      (anchorY - 0.5).abs() < 1e-4;

  static SeatViewport tryParse(Object? raw) {
    if (raw is! Map) return const SeatViewport();
    final double scale = _numOr(raw['scale'], 1.0).clamp(0.5, 4.0);
    final double anchorX = _numOr(raw['anchorX'], 0.5).clamp(0.0, 1.0);
    final double anchorY = _numOr(raw['anchorY'], 0.5).clamp(0.0, 1.0);
    return SeatViewport(scale: scale, anchorX: anchorX, anchorY: anchorY);
  }

  static double _numOr(Object? v, double fallback) =>
      v is num && v.isFinite ? v.toDouble() : fallback;

  Map<String, double> toJson() => <String, double>{
    'scale': scale,
    'anchorX': anchorX,
    'anchorY': anchorY,
  };

  @override
  bool operator ==(Object other) =>
      other is SeatViewport &&
      other.scale == scale &&
      other.anchorX == anchorX &&
      other.anchorY == anchorY;

  @override
  int get hashCode => Object.hash(scale, anchorX, anchorY);
}

/// 角色包声明的手势专用动作映射（拖拽悬空反馈 / 辅助点击反应池）。
class PackGestures {
  const PackGestures({
    this.drag,
    this.click = const <String>[],
  });

  final String? drag;
  final List<String> click;

  static PackGestures tryParse(Object? raw) {
    if (raw is! Map) return const PackGestures();
    final Object? rawDrag = raw['drag'];
    final String? drag =
        rawDrag is String && rawDrag.trim().isNotEmpty ? rawDrag.trim() : null;
    final Object? rawClick = raw['click'];
    final List<String> click = <String>[
      if (rawClick is List)
        for (final Object? item in rawClick)
          if (item is String && item.trim().isNotEmpty) item.trim(),
    ];
    return PackGestures(drag: drag, click: List<String>.unmodifiable(click));
  }
}

/// manifest（只列校验需要的字段）。
class PackManifest {
  const PackManifest({
    required this.packId,
    required this.packVersion,
    required this.contentHash,
    required this.contractVersion,
    required this.avatar,
    required this.stateSlots,
    required this.emotionIds,
    this.displayName,
    this.description,
    this.actionCount,
    this.slotAssets = const <String, PackSlotAssets>{},
    this.emotionAssets = const <String, PackAssetDeclaration>{},
    this.shortEvents = const <String, PackAssetDeclaration>{},
    this.extraAnimations = const <String, ExtraAnimation>{},
    this.extraAnimationRawKeys = const <String, Set<String>>{},
    this.handoff = const <String, PackAssetDeclaration>{},
    this.handoffRawKeys = const <String, Set<String>>{},
    this.seatViewport = const SeatViewport(),
    this.gestures = const PackGestures(),
    this.scenePools = const <String, List<String>>{},
    this.semanticPools = const <String, List<String>>{},
  });

  final String packId;
  final String packVersion;
  final String contentHash;
  final String? displayName;
  final String? description;
  final int? actionCount;

  /// 呈现契约兼容版本（与 §7.5.3 的八态闭集对齐）。
  final int contractVersion;

  final PackAssetDeclaration avatar;

  /// 声明的槽位名（**必须是六槽闭集的成员**）。
  final List<String> stateSlots;

  /// 声明的表情 id（**必须含八个基础表情**）。
  final List<String> emotionIds;

  final Map<String, PackSlotAssets> slotAssets;
  final Map<String, PackAssetDeclaration> emotionAssets;
  final Map<String, PackAssetDeclaration> shortEvents;

  /// 动作池（契约 §3.10.3a）。六槽之外的动作演出，与槽位正交。
  ///
  /// **可播集合以此 map 的 keys 为唯一准绳**——代码里不维护第二份清单。
  /// 交接演出（`exit` / `enter`）不在其中，见 [handoff]（H7）。
  final Map<String, ExtraAnimation> extraAnimations;

  /// `extraAnimations` **原文里每条出现过的键名**（`{动作名: {键名…}}`）。
  final Map<String, Set<String>> extraAnimationRawKeys;

  /// 交接演出（契约 `03` §3.10.3b，SPEC §7.1.4）。
  final Map<String, PackAssetDeclaration> handoff;

  /// `handoff` 原文里每个条目出现过的键名（判定口径同 [extraAnimationRawKeys]）。
  final Map<String, Set<String>> handoffRawKeys;

  /// 圆形席位与行内小表情共用的单角色固定基准裁切视口。
  final SeatViewport seatViewport;

  /// 角色手势专用动作映射（拖拽 / 点击反应池）。
  final PackGestures gestures;

  /// 情景 -> 动作列表映射（为空时 `SceneCatalog` 回落默认表）。
  final Map<String, List<String>> scenePools;

  /// 语义标签 -> 动作列表映射（用于随机化一对多播放）。
  final Map<String, List<String>> semanticPools;
}

/// 六槽闭集与基础表情（**唯一真源**，禁止第二份手写清单）。
///
/// 契约 §3.10.2：「`stateSlots`/`emotionIds` 的代码常量、提示词注入清单与 manifest
/// **由同一程序门禁比对，禁止维护第二份手写清单**」。所以这里既是代码常量，
/// 也是校验器读的那一份。
abstract final class PackContract {
  /// 六槽闭集（顺序即契约表顺序）。
  static const List<String> slots = <String>[
    'idle',
    'listening',
    'thinking',
    'speaking',
    'executing',
    'waiting_confirmation',
  ];

  /// 八个基础表情（生产下限）。
  static const List<String> baseEmotionIds = <String>[
    'neutral',
    'happy',
    'sad',
    'surprised',
    'thinking',
    'sleepy',
    'cheering',
    'sorry',
  ];

  /// 短事件四类。
  static const List<String> shortEvents = <String>[
    'success',
    'failure',
    'reminder',
    'greeting',
  ];

  /// 交接演出两种（契约 `03` §3.10.3b，SPEC §7.1.4）。
  ///
  /// `exit` = 从源表面消失（`sourceAction: vanish`），
  /// `enter` = 出现在目标表面（`sourceAction: appear`）。
  /// **它们不是动作池成员**——H7：「可播集合不含交接」。这里只声明**段结构**，
  /// 不声明可播动作名：可播集合由 manifest 的 `extraAnimations` keys 驱动，
  /// 代码里不维护第二份清单（SPEC §7.4.4）。
  static const List<String> handoffKinds = <String>['exit', 'enter'];

  /// 本工程支持的 manifest 契约版本。
  static const int supportedContractVersion = 1;

  /// 是否在六槽闭集内。
  static bool isKnownSlot(String slot) => slots.contains(slot);
}

/// 校验器。**纯函数**：文件存在性与内容由调用方以回调提供。
class PackValidator {
  const PackValidator({
    required this.assetExists,
    required this.assetHash,
    this.previousContentHash,
    this.previousVersion,
  });

  /// 文件是否存在。
  final bool Function(String path) assetExists;

  /// 文件的 sha256（读不到返回 null）。
  final String? Function(String path) assetHash;

  /// 上一次构建的 `contentHash`（用于判「hash 改了版本没升」）。
  final String? previousContentHash;

  /// 上一次构建的 `packVersion`。
  final String? previousVersion;

  /// 走完全部检查。
  PackValidation validate(PackManifest manifest) {
    final List<PackViolation> violations = <PackViolation>[];

    // ---- 1. manifest 基本字段 ----
    if (manifest.packId.trim().isEmpty) {
      violations.add(
        const PackViolation(
          code: PackErrorCode.manifestInvalid,
          detail: 'packId 为空',
        ),
      );
    }
    if (manifest.packVersion.trim().isEmpty) {
      violations.add(
        const PackViolation(
          code: PackErrorCode.manifestInvalid,
          detail: 'packVersion 为空',
        ),
      );
    }
    if (manifest.contentHash.trim().isEmpty) {
      violations.add(
        const PackViolation(
          code: PackErrorCode.manifestInvalid,
          detail: 'contentHash 为空',
        ),
      );
    }

    // ---- 2. 契约版本兼容 ----
    if (manifest.contractVersion != PackContract.supportedContractVersion) {
      violations.add(
        PackViolation(
          code: PackErrorCode.incompatibleVersion,
          detail:
              'contractVersion=${manifest.contractVersion}，'
              '本工程支持 ${PackContract.supportedContractVersion}',
        ),
      );
    }

    // ---- 3. 槽位闭集：不得创造槽位 ----
    for (final String slot in manifest.stateSlots) {
      if (!PackContract.isKnownSlot(slot)) {
        violations.add(
          PackViolation(
            code: PackErrorCode.slotNotInClosedSet,
            detail: 'manifest 声明了闭集外的槽位 `$slot`',
            slot: slot,
          ),
        );
      }
    }

    // ---- 4. 缺槽 ----
    for (final String slot in PackContract.slots) {
      if (!manifest.stateSlots.contains(slot)) {
        violations.add(
          PackViolation(
            code: PackErrorCode.slotMissing,
            detail: '六槽闭集里的 `$slot` 没有在 manifest 里声明',
            slot: slot,
          ),
        );
        continue;
      }
      final PackSlotAssets? assets = manifest.slotAssets[slot];
      if (assets == null) {
        violations.add(
          PackViolation(
            code: PackErrorCode.slotMissing,
            detail: '槽 `$slot` 声明了但没有任何资源',
            slot: slot,
          ),
        );
        continue;
      }
      // 动画资源必须存在且 hash 相符。
      violations.addAll(
        _checkAsset(assets.animated, slot: slot),
      );
      // 静态关键帧：**必须独立声明**（§3.10.3）。
      final PackAssetDeclaration? frame = assets.staticFrame;
      if (frame == null) {
        violations.add(
          PackViolation(
            code: PackErrorCode.assetMissing,
            detail: '槽 `$slot` 缺独立的静态关键帧（static 降级无处可读）',
            slot: slot,
          ),
        );
      } else {
        violations.addAll(_checkAsset(frame, slot: slot));
      }
    }

    // ---- 5. 缺基础表情 ----
    for (final String emotion in PackContract.baseEmotionIds) {
      if (!manifest.emotionIds.contains(emotion)) {
        violations.add(
          PackViolation(
            code: PackErrorCode.emotionMissing,
            detail: '基础表情 `$emotion` 缺失（八表情是生产下限）',
            emotionId: emotion,
          ),
        );
      }
    }
    for (final String emotion in manifest.emotionIds) {
      final PackAssetDeclaration? asset = manifest.emotionAssets[emotion];
      if (asset == null) {
        violations.add(
          PackViolation(
            code: PackErrorCode.emotionMissing,
            detail: '表情 `$emotion` 声明了但没有资源',
            emotionId: emotion,
          ),
        );
        continue;
      }
      violations.addAll(_checkAsset(asset, emotionId: emotion));
    }

    // ---- 6. 占位冒充：**按动作身份比对**，不是按 hash ----
    //
    // 【2026-11-05 修订】契约 §3.10.3 裁定「一套动作池派生全部资源位」后，
    // `avatar` / `static/idle` / `emoji/neutral` 三者的字节必然相同——那是设计要求。
    // 旧判据「八表情 hash 全同即报错」会把正确产物误杀。
    //
    // 正确判据：**来自不同动作的表情才是不同表情**。八表情共用一张图 = 占位冒充。
    // `sourceAction` 是动作身份；未声明（旧 pack）时退化为按 hash 判断，保证向后兼容。
    final Map<String, String> emotionIdentity = <String, String>{};
    int resolved = 0;
    for (final String emotion in PackContract.baseEmotionIds) {
      final PackAssetDeclaration? asset = manifest.emotionAssets[emotion];
      if (asset == null) continue;
      emotionIdentity[emotion] = asset.sourceAction ?? 'sha:${asset.sha256Hex}';
      resolved++;
    }
    if (resolved == PackContract.baseEmotionIds.length &&
        emotionIdentity.values.toSet().length == 1) {
      violations.add(
        const PackViolation(
          code: PackErrorCode.identicalPlaceholderAssets,
          detail: '八个基础表情来自同一条动作——这是占位图，不得作最终效果',
        ),
      );
    }

    // ---- 6b. 两个槽位播同一段动画（该状态没做） ----
    final Map<String, String> slotHashes = <String, String>{};
    for (final String slot in PackContract.slots) {
      final PackSlotAssets? assets = manifest.slotAssets[slot];
      if (assets == null) continue;
      final String identity =
          assets.animated.sourceAction ?? 'sha:${assets.animated.sha256Hex}';
      final String? clash = slotHashes[identity];
      if (clash != null) {
        violations.add(
          PackViolation(
            code: PackErrorCode.identicalSlotAssets,
            detail: '槽 `$clash` 与 `$slot` 来自同一条动作——两个状态播同一段动画',
            slot: slot,
          ),
        );
      } else {
        slotHashes[identity] = slot;
      }
    }

    // ---- 7. 短事件四类 ----
    for (final String event in PackContract.shortEvents) {
      final PackAssetDeclaration? asset = manifest.shortEvents[event];
      if (asset == null) {
        violations.add(
          PackViolation(
            code: PackErrorCode.assetMissing,
            detail: '短事件 `$event` 缺资源',
          ),
        );
        continue;
      }
      violations.addAll(_checkAsset(asset));
    }

    // ---- 8. 头像 ----
    violations.addAll(_checkAsset(manifest.avatar));

    // ---- 8b. 动作池（契约 §3.10.3a 门禁）----
    violations.addAll(_checkExtraAnimations(manifest));

    // ---- 8c. 交接演出（契约 §3.10.3b；可选段）----
    violations.addAll(_checkHandoff(manifest));

    // ---- 9. hash 改了但版本没升 ----
    if (previousContentHash != null &&
        previousContentHash!.isNotEmpty &&
        previousContentHash != manifest.contentHash) {
      if (previousVersion == manifest.packVersion) {
        violations.add(
          PackViolation(
            code: PackErrorCode.versionNotBumped,
            detail:
                'contentHash 改了但 packVersion 仍是 `${manifest.packVersion}`'
                '（§3.10.2：hash 改而 version 未升是构建错误）',
          ),
        );
      }
    }

    return PackValidation(violations: violations);
  }

  /// 动作池门禁（契约 §3.10.3a）。
  ///
  /// 五类违规：
  /// 1. key 与 `stateSlots`/`shortEvents` 重名（「播哪个」无从判定）；
  /// 2. key 是 `exit`/`enter`（H7：交接不进可播集合）；
  /// 3. 条目原文含 `minDisplayMs`/`playMs`（时长唯一来源是 ANMF）；
  /// 4. 文件缺失/hash 不符；
  /// 5. `sourceAction` 指向动作池里不存在的动作。
  List<PackViolation> _checkExtraAnimations(PackManifest manifest) {
    final List<PackViolation> out = <PackViolation>[];
    final Set<String> extraIds = manifest.extraAnimations.keys.toSet();
    for (final MapEntry<String, ExtraAnimation> e
        in manifest.extraAnimations.entries) {
      final String id = e.key;
      final ExtraAnimation anim = e.value;
      if (PackContract.isKnownSlot(id) ||
          PackContract.shortEvents.contains(id)) {
        out.add(
          PackViolation(
            code: PackErrorCode.extraAnimationInvalid,
            detail: '动作 `$id` 与状态槽或短事件重名（重名会让「播哪个」无从判定）',
            path: anim.asset.path,
          ),
        );
      }
      // H7：交接演出不进可播集合。它与动作池共用渲染路径，但语义上是
      // 「界面转场」而不是「角色会做的动作」（契约 `03` §3.10.3b）。
      if (PackContract.handoffKinds.contains(id)) {
        out.add(
          PackViolation(
            code: PackErrorCode.handoffInvalid,
            detail: '动作 `$id` 属于交接演出，不得出现在 extraAnimations'
                '（交接走顶层 handoff 段，H7）',
            path: anim.asset.path,
          ),
        );
      }
      // 时长字段：只看**原文键**。解析后的模型里这两个键已被丢弃，
      // 只能靠 loader 抄下来的 raw keys 判（SPEC §7.4.7）。
      final Set<String> rawKeys =
          manifest.extraAnimationRawKeys[id] ?? const <String>{};
      final List<String> durationKeys = <String>[
        for (final String k in const <String>['minDisplayMs', 'playMs'])
          if (rawKeys.contains(k)) k,
      ];
      if (durationKeys.isNotEmpty) {
        out.add(
          PackViolation(
            code: PackErrorCode.extraDurationDeclared,
            detail: '动作 `$id` 声明了 ${durationKeys.join(' / ')}'
                '——时长唯一来源是该 WebP 的 ANMF 块，manifest 不得声明'
                '（契约 `03` §3.10.3a 纪律 3）',
            path: anim.asset.path,
          ),
        );
      }
      out.addAll(_checkAvailability(id, anim));
      final String? source = anim.asset.sourceAction;
      if (source != null && source.isNotEmpty && !extraIds.contains(source)) {
        out.add(
          PackViolation(
            code: PackErrorCode.extraAnimationInvalid,
            detail: '动作 `$id` 的 sourceAction `$source` 不在动作池里',
            path: anim.asset.path,
          ),
        );
      }
      out.addAll(_checkAsset(anim.asset));
    }
    return out;
  }

  /// availability 段的键名闭集与值形态（契约裁定 W4-5 第三条）。
  ///
  /// 四条判据，全部只用键名闭集与形态，不看语义是否「合理」：
  /// 1. 键名必须落在 calendar / season / weekday / hour 里；
  /// 2. calendar 的每个值必须是 [CalendarWindow.calendarKeys] 的成员；
  /// 3. season 的每个值必须是 [CalendarWindow.seasonKeys] 的成员；
  /// 4. weekday 的每个值必须是 1..7 的整数；hour 必须是二维整数数组，
  ///    每个元素恰好两个整数、两端都落在 0..23（左闭右开，允许起大于止
  ///    表示跨零点，起止相等是空窗口但形态合法）。
  ///
  /// 违规一律报 [PackErrorCode.availabilityUnknownKey]，detail 写清动作 id、
  /// 键名与值。空 Map 零违规——缺省即合法，与其余 availability 判据一致。
  List<PackViolation> _checkAvailability(String id, ExtraAnimation anim) {
    final List<PackViolation> out = <PackViolation>[];
    for (final MapEntry<String, Object?> e in anim.availability.entries) {
      final String key = e.key;
      final Object? value = e.value;
      if (!_availabilityKeys.contains(key)) {
        out.add(
          PackViolation(
            code: PackErrorCode.availabilityUnknownKey,
            detail: '动作 `$id` 的 availability 含未知键 `$key`'
                '（闭集只有 calendar / season / weekday / hour）',
            path: anim.asset.path,
          ),
        );
        continue;
      }
      final String? problem = switch (key) {
        'calendar' => _unknownStringValues(value, CalendarWindow.calendarKeys),
        'season' => _unknownStringValues(value, CalendarWindow.seasonKeys),
        'weekday' => _badWeekdays(value),
        'hour' => _badHourWindows(value),
        _ => null,
      };
      if (problem != null) {
        out.add(
          PackViolation(
            code: PackErrorCode.availabilityUnknownKey,
            detail: '动作 `$id` 的 availability[$key] $problem',
            path: anim.asset.path,
          ),
        );
      }
    }
    return out;
  }

  /// availability 的键名闭集。
  static const Set<String> _availabilityKeys = <String>{
    'calendar',
    'season',
    'weekday',
    'hour',
  };

  /// 值是否为「字符串数组且每项都在 [allowed] 里」；否则返回问题描述。
  static String? _unknownStringValues(Object? raw, List<String> allowed) {
    if (raw is! List) {
      return '应为字符串数组，实得 ${raw.runtimeType}';
    }
    for (final Object? item in raw) {
      if (item is! String) {
        return '含非字符串元素 `${item.runtimeType}`';
      }
      if (!allowed.contains(item)) {
        return '含未知值 `$item`';
      }
    }
    return null;
  }

  /// weekday 是否为「1..7 整数数组」。
  static String? _badWeekdays(Object? raw) {
    if (raw is! List) {
      return '应为整数数组，实得 ${raw.runtimeType}';
    }
    for (final Object? item in raw) {
      if (item is! int) {
        return '含非整数元素 `${item.runtimeType}`';
      }
      if (item < 1 || item > 7) {
        return '含越界值 `$item`（1=周一 … 7=周日）';
      }
    }
    return null;
  }

  /// hour 是否为「每个元素恰好两个 0..23 整数」的二维数组。
  static String? _badHourWindows(Object? raw) {
    if (raw is! List) {
      return '应为二维整数数组，实得 ${raw.runtimeType}';
    }
    for (final Object? item in raw) {
      if (item is! List) {
        return '含非数组元素 `${item.runtimeType}`';
      }
      if (item.length != 2) {
        return '含长度 ${item.length} 的元素（每个窗口必须是 [起, 止) 两个整数）';
      }
      for (final Object? edge in item) {
        if (edge is! int) {
          return '含非整数端点 `${edge.runtimeType}`';
        }
        if (edge < 0 || edge > 23) {
          return '含越界端点 `$edge`（整点只取 0..23）';
        }
      }
    }
    return null;
  }

  /// 交接演出门禁（契约 `03` §3.10.3b、SPEC §7.1.4 / §7.4.7）。
  ///
  /// **缺省即合法**：`handoff` 为空 Map 直接通过——没有交接动画时表面直接切换，
  /// 不是错误（§7.4.7「`handoff` 段缺失 → 合法」）。
  ///
  /// 非空时三条结构判据 + 两条资产判据：
  /// - keys 必须恰为 `{exit, enter}`。**用原文键集合判**：值不是对象的键
  ///   （如 `"extra": "x"`）在解析结果里根本不存在，只查 [PackManifest.handoff]
  ///   会漏掉「多了一个键」；
  /// - 条目不得出现 `loop` / `playMs` / `minDisplayMs`：交接的语义就是播一遍，
  ///   写 `loop` 等于给出一个可以填错的值；时长同动作池，来自 ANMF；
  /// - `sourceAction` 必须非空（§3.10.5：交接两条也带 `sourceAction` 作**溯源**，
  ///   `exit ← vanish`、`enter ← appear`）。注意这里是「非空」而不是
  ///   「指向动作池」——这两个名字已不属于动作池，强制指向会把它们重新
  ///   引回身份体系（§3.10.5 的交接例外段）；
  /// - 文件存在 + hash 一致：复用 [_checkAsset]，报的还是
  ///   `asset_missing` / `hash_mismatch`（与其它资源位同一套稳定错误码）。
  List<PackViolation> _checkHandoff(PackManifest manifest) {
    final List<PackViolation> out = <PackViolation>[];
    final Map<String, PackAssetDeclaration> handoff = manifest.handoff;

    // 原文键集合优先：它能看见解析阶段被丢掉的键。
    final Set<String> declaredKinds = <String>{
      ...manifest.handoffRawKeys.keys,
      ...handoff.keys,
    };
    if (declaredKinds.isEmpty) return out; // 可选段，缺省即合法。

    final Set<String> expected = PackContract.handoffKinds.toSet();
    if (declaredKinds.length != expected.length ||
        !declaredKinds.containsAll(expected)) {
      final List<String> extra = <String>[
        for (final String k in declaredKinds)
          if (!expected.contains(k)) k,
      ]..sort();
      final List<String> missing = <String>[
        for (final String k in expected)
          if (!declaredKinds.contains(k)) k,
      ]..sort();
      out.add(
        PackViolation(
          code: PackErrorCode.handoffInvalid,
          detail: 'handoff 的 keys 必须恰为 {exit, enter}，'
              '实际 ${declaredKinds.toList()..sort()}'
              '${extra.isEmpty ? '' : '（多出 ${extra.join(', ')}）'}'
              '${missing.isEmpty ? '' : '（缺 ${missing.join(', ')}）'}',
        ),
      );
    }

    for (final String kind in PackContract.handoffKinds) {
      final PackAssetDeclaration? asset = handoff[kind];
      final Set<String> rawKeys =
          manifest.handoffRawKeys[kind] ?? const <String>{};
      if (asset == null) {
        // 上面若已因「缺键」报过一次，这里不再重复——但若原文有该键
        // 而解析失败（值不是对象 / 缺 path/sha256），必须单独报。
        // `handoffRawKeys.containsKey(kind)` 与「键集非空」是两件事：
        // 值不是对象时 loader 登记的是空键集，只为标记「这一条原文存在」。
        if (rawKeys.isNotEmpty ||
            manifest.handoffRawKeys.containsKey(kind)) {
          out.add(
            PackViolation(
              code: PackErrorCode.handoffInvalid,
              detail: '交接条目 `$kind` 无法解析（必须是带 path 与 sha256 的对象）',
            ),
          );
        }
        continue;
      }

      final List<String> forbidden = <String>[
        for (final String k in const <String>['loop', 'playMs', 'minDisplayMs'])
          if (rawKeys.contains(k)) k,
      ];
      if (forbidden.isNotEmpty) {
        out.add(
          PackViolation(
            code: PackErrorCode.handoffInvalid,
            detail: '交接条目 `$kind` 出现 ${forbidden.join(' / ')}'
                '——交接演出播一遍即止，且时长只能来自 ANMF',
            path: asset.path,
          ),
        );
      }

      final String? source = asset.sourceAction;
      if (source == null || source.trim().isEmpty) {
        out.add(
          PackViolation(
            code: PackErrorCode.handoffInvalid,
            detail: '交接条目 `$kind` 缺 sourceAction'
                '（§3.10.5：交接两条也带 sourceAction 作溯源）',
            path: asset.path,
          ),
        );
      }

      out.addAll(_checkAsset(asset));
    }
    return out;
  }

  /// 安全取 hash 前缀。
  ///
  /// **不要对 hash 直接 `substring(0, 12)`**：它可能是任意长度。
  /// 首版就是这么写的，测试用 8 字符的桩 hash 直接撞 `RangeError`——
  /// 而真实场景里「拿错了字段」（比如把 packId 当 hash 传进来）同样会崩。
  static String _short(String hash) =>
      hash.length <= 12 ? hash : '${hash.substring(0, 12)}…';

  /// 检查一个资源声明：存在性 + hash。
  List<PackViolation> _checkAsset(
    PackAssetDeclaration asset, {
    String? slot,
    String? emotionId,
  }) {
    final List<PackViolation> out = <PackViolation>[];
    if (!assetExists(asset.path)) {
      out.add(
        PackViolation(
          code: PackErrorCode.assetMissing,
          detail: '文件不存在',
          path: asset.path,
          slot: slot,
          emotionId: emotionId,
        ),
      );
      return out;
    }
    final String? actual = assetHash(asset.path);
    if (actual == null) {
      out.add(
        PackViolation(
          code: PackErrorCode.assetMissing,
          detail: '文件读不到（算不出 hash）',
          path: asset.path,
          slot: slot,
          emotionId: emotionId,
        ),
      );
      return out;
    }
    if (actual != asset.sha256Hex) {
      out.add(
        PackViolation(
          code: PackErrorCode.hashMismatch,
          detail:
              'manifest 声明 ${_short(asset.sha256Hex)}，实际 ${_short(actual)}',
          path: asset.path,
          slot: slot,
          emotionId: emotionId,
        ),
      );
    }
    return out;
  }
}

/// 校验失败后的降级决策（§3.10.5：**不阻塞对话**）。
class PackDegradation {
  const PackDegradation({
    required this.canUseAnimated,
    required this.degradedSlots,
    required this.surfaceTier,
    required this.blocksConversation,
  });

  /// 能否用动画档（整包级）。
  final bool canUseAnimated;

  /// 需要降级为静态帧的槽位。
  final Set<String> degradedSlots;

  /// 整面降级档位。
  final String surfaceTier;

  /// **恒 false**——pack 问题不阻塞对话。
  final bool blocksConversation;

  /// 由校验结果推导。
  static PackDegradation from(PackValidation validation) {
    final Set<String> degradedSlots = <String>{
      for (final PackViolation v in validation.violations)
        if (v.slot != null &&
            (v.code == PackErrorCode.assetMissing ||
                v.code == PackErrorCode.hashMismatch))
          v.slot!,
    };
    // manifest 本身坏了 → 整面降 text；否则按槽降 static。
    final bool manifestBroken = validation.violations.any(
      (PackViolation v) => v.code == PackErrorCode.manifestInvalid,
    );
    return PackDegradation(
      canUseAnimated: validation.ok,
      degradedSlots: degradedSlots,
      surfaceTier: manifestBroken ? 'text' : 'static',
      blocksConversation: false,
    );
  }
}
