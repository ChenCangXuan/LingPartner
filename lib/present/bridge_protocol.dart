/// 呈现快照的跨进程桥接（契约 `07` §7.2、§7.5.1；S1、S13）。
///
/// **唯一快照 + 单向下发**：Dart 推导 → 经持久化桥接库下发 → Kotlin 应用 → 把
/// 窗口生命周期与结果写回。`pet_state` 只保存最近一次**已应用**快照，
/// **不是独立推导源**。
///
/// 本文件只定义**协议**（消息形状、版本、校验），不含平台通道调用：
/// 通道实现（Kotlin 侧 `PartnerBridgePlugin` 与 Dart 侧 MethodChannel 封装）
/// 在各自文件里。
///
/// 三条不能破的方向纪律：
/// 1. **Kotlin 不得从自身窗口或闹钟另推槽位或 `desired` 可见性**；
/// 2. `desired`（Dart 决策）与 `actual`（窗口事件）分列，**只有 `actual` 能证明 shown**；
/// 3. 渲染器**丢弃旧 generation**。
library;

import 'package:flutter/services.dart';

import 'bubble_action_normalizer.dart';
import 'presentation_state.dart';
import 'webp_round.dart';

part 'bubble_protocol.dart';

/// 桥接协议版本。
///
/// **跨进程协议必须有版本**：Dart 与 Kotlin 各自升级时，版本不匹配要
/// fail-closed（拒绝应用）而不是「尽力解读」——后者会产生「部分字段生效」
/// 这种最难查的状态。
abstract final class PresentBridgeProtocol {
  static const int version = 1;

  /// 通道名。
  static const String channel = 'dshpartner/present';

  /// 方法名（Dart → Kotlin）。
  static const String applySnapshot = 'applySnapshot';

  /// 方法名（Dart → Kotlin）：设置 desired 可见性。
  static const String setDesiredVisible = 'setDesiredVisible';

  /// 方法名（Dart → Kotlin）：请求展开轻量层。
  static const String expandLightweight = 'expandLightweight';

  /// 方法名（Dart → Kotlin）：请求收起轻量层。
  static const String collapseLightweight = 'collapseLightweight';

  /// 方法名（Dart → Kotlin）：往轻量层的消息区追加一条伙伴气泡。
  ///
  /// **为什么需要这条**：轻量层是原生 View，Dart 算出来的回复必须有一条
  /// 下行通道才能显示。没有它，用户打完字之后原生侧永远停在用户气泡，
  /// 观感就是「伙伴不说话」——即使 Router 已经正常返回。
  static const String appendPartnerBubble = 'appendPartnerBubble';

  /// 方法名（Dart → Kotlin）：弹出增强交互悬浮气泡卡片（独立 WindowManager 浮层）。
  static const String showEnhancedBubble = 'showEnhancedBubble';

  /// 方法名（Dart → Kotlin）：主动收起增强悬浮气泡卡片。
  static const String dismissOverlayBubble = 'dismissOverlayBubble';

  /// 需要完整阅读或核对数字的前台页临时让开屏边伙伴。
  static const String setReadingSurface = 'setReadingSurface';

  /// 方法名（Dart → Kotlin，仅调试取证用）：强制切换小宠贴边与隐藏探头状态。
  static const String setOverlayDockForTest = 'setOverlayDockForTest';

  /// 方法名（Kotlin → Dart）：用户与悬浮气泡交互回执（按钮点击 / 点击正文 / 滑动关闭 / 超时）。
  static const String onBubbleInteraction = 'onBubbleInteraction';

  /// 方法名（Dart → Kotlin）：把本轮流式正文的**全量前缀**推给轻量层流式行。
  ///
  /// **增量只是过程中的可视化，不是终态真源**：终态仍由整条 [appendPartnerBubble]
  /// （或 [composerStreamFinish] 的整条定稿）交付并落库；增量不参与计费、
  /// 不参与会话历史，丢帧、重排、重复覆盖都是允许的。
  ///
  /// 载荷 `{text: String, emotions: List<String>}`：`text` 是**从本轮开头算起的
  /// 完整前缀**（不是增量片段），已由 Dart 编码成「U+FFFC 占位符 + 路径表」，
  /// 原生只按占位符顺序贴图。
  static const String composerStreamDelta = 'composerStreamDelta';

  /// 方法名（Dart → Kotlin）：本轮流式行定稿（`text` 是最终正文）。
  ///
  /// **为什么定稿也必须走桥**：原生侧已经存在一条流式行，若终态再走一次
  /// [appendPartnerBubble]，同一段话会在消息区出现两条气泡。定稿把那条行
  /// 改写成本轮终态并去掉流式标记，于是「屏上一条」与「历史一条」同源。
  static const String composerStreamFinish = 'composerStreamFinish';

  /// 方法名（Dart → Kotlin）：**整体替换**轻量层的消息区。
  ///
  /// ## 为什么必须有这条（契约 `04` §4.7.9 判据①）
  ///
  /// 轻量层的消息区是原生 View，而 [appendPartnerBubble] 只能追加。
  /// 冷启（进程被杀后重进）时原生侧没有任何历史，消息区必然是空的——
  /// 判据①「新建一段对话、重启进程、重新进入会话，之前的气泡仍在」
  /// 在这个入口上被证伪。补通道是唯一解：气泡真源在 Dart 侧的
  /// `session_history`，原生侧只负责按收到的有序数组重放。
  ///
  /// **空数组的语义是「清空消息区」，不是「什么都不做」。**
  /// 会话被切到一段没有可上屏条目的历史时，残留的旧气泡必须消失。
  ///
  /// **幂等由 Kotlin 侧保证**（先清容器再逐条重放）：重放同一份历史
  /// 不得出现双份气泡。
  static const String restoreComposerMessages = 'restoreComposerMessages';

  /// 方法名（Dart → Kotlin）：把用户提交气泡里的行内标记替换成占位符 + 路径表。
  ///
  /// **Dart 编码、原生原位替换、不新增语法解析**：原生在提交时先按原文回显
  /// 用户气泡，Dart 若发现正文里有可吸收标记，就带着原文、编码后文本与
  /// 同序路径表让原生按原文定位那条气泡并原位替换。载荷是
  /// `{raw: String, text: String, emotions: List<String>}`；Kotlin 侧只按
  /// U+FFFC 贴图，不认识任何标记语法。
  static const String replaceComposerUserEcho = 'replaceComposerUserEcho';

  /// 方法名（Dart → Kotlin）：把轻量层的伙伴状态改成「思考中/空闲」。
  static const String setComposerBusy = 'setComposerBusy';

  /// 方法名（Dart → Kotlin）：播放动作池里的一条动作（`03` §3.10.3a、`07` §7.5.7）。
  ///
  /// **Kotlin 只消费**：动作名 → 资源的映射在 Dart 侧唯一实现
  /// （`lib/present/short_event_publisher.dart`）。Kotlin 只按 `action` 从快照的
  /// `extraAnimations` 表里取路径并播放，播完回到**当时**的槽。
  ///
  /// 快照里没声明的动作名由 Kotlin 忽略并记日志（§3.10.3a 第 2 条）。
  static const String playExtra = 'playExtra';

  /// 方法名（Dart → Kotlin）：让浮窗回到某个槽的**循环动画**（批 IDLE-IMPL）。
  ///
  /// ## 为什么不是「显示一帧静态图」
  ///
  /// 2026-11-23 主控当面否定了设计稿 §2.3.5 的原方案：`slots/idle.webp`
  /// 本身是 120 帧 / 9999ms 的待机动画，自带闭眼、单眼眨、眯眼与呼吸——
  /// 它**不是贴图**。用户说的「不能纯贴图」不是缺素材，而是这段有生命感的
  /// 动画在运行时被 `manifest.scenePools.idle` 里的大动作顶掉了。
  ///
  /// 所以「停一停」的正确形态是：**画面回 idle 槽继续呼吸，只是不再换别的
  /// 动作**。本通道就是那个「回槽」指令。
  ///
  /// ## 与 [playExtra] 的边界（两者互不干扰）
  ///
  /// | 通道 | 语义 | 回槽定时器 |
  /// |---|---|---|
  /// | [playExtra] | 播一条动作，播完回当时的槽 | `scheduleExtraRestore(roundMs)` |
  /// | [showSlot] | 停在某个槽的循环动画上 | **不排任何定时器** |
  ///
  /// `showSlot` 不排回槽表，因为「回槽」对它没有意义：它本身就是槽。
  /// 下一次 `playExtra` 自然覆盖它，所以两条通道不需要协调顺序。
  ///
  /// ## 降级标记
  ///
  /// 槽动画不可解析时（素材缺失 / 没有 `animatedFrame`），Dart 侧已把
  /// `degraded` 置真并带上 `stillAssetPath`。两端打**同一个标记**
  /// （[showSlotDegradeMarker]），日志可 grep 对账。
  static const String showSlot = 'showSlot';

  /// 槽动画降级标记（Dart 与 Kotlin 用同一个字符串，日志按它 grep）。
  ///
  /// 它只用于**取证对账**：设计 §2.5.1 G12 要求「两端降级标记一致」，
  /// 而两端各写一个近似词会让那条判据永远无法用 grep 验证。
  static const String showSlotDegradeMarker = 'rest_degrade';

  /// 方法名（Dart → Kotlin）：投递一条触达通知（`07` §7.9、§7.13）。
  ///
  /// ## 为什么这条通道此前不存在，以及为什么它是「第五个零调用点」
  ///
  /// 2026-11-08 实测（`AgentTasks/2026/1108_0750_*/MainAgent_0920_触达投递真根因.md`）：
  /// 触达的**生产端已经跑通**（`outreach` 表出现 `pending` 行），但投递端
  /// 恒返回 `no-notification-channel` —— 因为 `outreach_port_impl.dart` 的
  /// `sendNotification` **硬编码返回失败**，注释写「本轮无 Kotlin 方法可用」。
  ///
  /// **那句话当时是真的，但它描述的是缺口而不是结论**：Kotlin 侧
  /// `PartnerNotificationCenter` 的 `ensureOutreachChannel` / `postOutreach` /
  /// `cancelOutreach` / `shouldPostOutreach` **全部已实现**，缺的只是
  /// 「Dart 能调到它们」这一条桥接方法。
  ///
  /// 于是功能在代码里成立、在运行时不存在——与 STATE §0.70.6 记的
  /// 「本该验能力可达却验了代码存在」同源。
  static const String postOutreach = 'postOutreach';

  /// 方法名（Dart → Kotlin）：撤回某条 item 的触达通知（`07` §7.9）。
  ///
  /// 与 [postOutreach] 配对：`dismissed` 只改待决项状态、不删行（S16 判据），
  /// 但**屏上的通知必须撤掉**——留着会让用户点一条已经处理过的提醒。
  static const String cancelOutreach = 'cancelOutreach';

  /// 方法名（Dart → Kotlin）：显示轻量层第 4 个成员「简短确认摘要」（`07` §7.4.1）。
  ///
  /// ## 为什么这条通道此前不存在
  ///
  /// `PartnerComposer` 的类注释从首版就写着「4. 简短确认摘要（由 Dart 生成）」，
  /// 但 **Kotlin 侧一条实现都没有**（`grep -i 'confirm|summary'` 零命中）。
  /// 六成员里五个有、这一个纯声明。
  ///
  /// 这种形态比「完全没写」更危险：注释说有，读者会以为齐了从而跳过核查。
  static const String showConfirmSummary = 'showConfirmSummary';

  /// 方法名（Dart → Kotlin）：隐藏确认摘要（提案已处置 / 用户离开轻量层）。
  static const String hideConfirmSummary = 'hideConfirmSummary';

  /// 方法名（Dart → Kotlin）：查询系统勿扰模式（`08` §8.10.2 闸门 2 第二个来源）。
  ///
  /// ## 为什么这条通道此前不存在
  ///
  /// 契约 §8.10.2 的免打扰闸门写着「用户设置的免打扰时段、系统勿扰模式」，
  /// 但**没写这两个事实由谁提供**。实际状态是两边都没接：
  /// `getCurrentInterruptionFilter` 在 Kotlin 侧**全仓零命中**
  /// （只在两处 Dart 注释里被提到），于是
  /// `OutreachDispatcher.runOnce(isDoNotDisturb:)` 的实参恒 `false`，
  /// 闸门恒假——用户开了系统勿扰照样被弹。
  ///
  /// 本方法只做**读**：Kotlin 侧不解释语义、不做抑制决策
  /// （抑制判据唯一落在 `OutreachArbiter.suppressFor`）。
  static const String queryDoNotDisturb = 'queryDoNotDisturb';

  /// 方法名（Kotlin → Dart）：窗口事件回报（actual 可见性）。
  static const String onWindowEvent = 'onWindowEvent';

  /// 方法名（Kotlin → Dart）：应用结果回报。
  static const String onSnapshotApplied = 'onSnapshotApplied';

  /// 方法名（Kotlin → Dart）：轻量层输入提交。
  static const String onComposerSubmit = 'onComposerSubmit';

  /// 方法名（Kotlin → Dart）：用户点击「展开完整对话」。
  static const String onRequestExpandFull = 'onRequestExpandFull';

  /// 方法名（Kotlin → Dart）：轻量层**展开完成**（窗口 show 成功之后发）。
  ///
  /// ## 这是一条既有的悬空上行
  ///
  /// Kotlin 侧 `PresentBridge.onComposerExpanded` 与
  /// `PartnerHostService.expandComposer` 早就在发它，而 Dart 侧
  /// `MethodChannelPresentBridge._onPlatformCall` 的 switch 里从来没有这个
  /// case——又一处「Kotlin 发了、Dart 静默丢弃」的零消费点。
  ///
  /// ## BLK-1 判据① 靠它触发冷启回填
  ///
  /// 判据①是「聊 3 轮 → 杀进程 → 重新唤起轻量层 → 三条气泡都在」。冷启后
  /// 原生 `PartnerComposer` 的消息区是空的，历史只在 Dart 侧的会话窗口里；
  /// 于是「轻量层被展开」就是唯一正确的触发点——**提交后再补发是错的**，
  /// 用户还没发消息时界面就是空的。
  ///
  /// **不进 [PresentBridgeWriter]**：那是下行写接口，加一个成员要波及全部
  /// 实现；上行读取口按 `queryDoNotDisturb` 的先例只开在具体类上。
  static const String onComposerExpanded = 'onComposerExpanded';

  /// 方法名（Kotlin → Dart）：轻量层**收起**。
  ///
  /// ## 为什么这批常量必须显式登记
  ///
  /// Kotlin 侧 `PresentBridge.onComposerClosed` 一直在发它，而 Dart 侧
  /// `MethodChannelPresentBridge._onPlatformCall` 的 switch 里没有 case——
  /// 事件到达即落进 default 静默丢弃。这类反向漂移与「Dart 有常量、Kotlin
  /// 没实现」是同一枚硬币的两面，两边都不会报错，只能靠两侧常量逐字对照。
  ///
  /// **本轮不新增业务语义**：分支内只记 debug 日志，等有消费者时再接。
  static const String onComposerClosed = 'onComposerClosed';

  /// 方法名（Kotlin → Dart）：请求在当前唯一对话组件中打开快聊（V1.6-W1 路线 B）。
  static const String onOpenQuickChat = 'onOpenQuickChat';

  /// 方法名（Kotlin → Dart）：外部快聊宿主已关闭。
  static const String onQuickChatClosed = 'onQuickChatClosed';

  /// 方法名（Dart → Kotlin）：关闭外部快聊透明宿主并归还聚焦。
  static const String closeQuickChat = 'closeQuickChat';

  /// 方法名（Dart → Kotlin）：从外部快聊升格进入完整对话页（携带草稿）。
  static const String expandQuickChatToFull = 'expandQuickChatToFull';

  /// 方法名（Kotlin → Dart）：轻量层草稿变化（`07` §7.3.5 草稿持久化）。
  ///
  /// **载荷里有草稿正文**：接收端一律不得把正文写进日志（`09` 证据纪律）。
  static const String onComposerDraftChanged = 'onComposerDraftChanged';

  /// 方法名（Kotlin → Dart）：导航请求被系统拒绝（`07` §7.3.6 分支 1）。
  ///
  /// Kotlin 侧的发送方法叫 `onNavigationRejected`，**wire 名是另一个**——
  /// 这正是必须逐字对照常量值、而不是照着对方函数名猜的理由。
  static const String onNavRequestRejected = 'onNavRequestRejected';

  /// 方法名（Kotlin → Dart）：锁屏卡的用户动作请求（`07` §7.8.6）。
  ///
  /// Kotlin 只发 action_request，不直写任务表；写链仍归 Dart 侧。
  static const String onWakeActionRequest = 'onWakeActionRequest';
}

/// 系统勿扰模式查询结果的 wire 值闭集（`08` §8.10.2 闸门 2）。
///
/// 与 Android `NotificationManager.INTERRUPTION_FILTER_*` 一一对应，
/// 外加一个 `unknown`。**`unknown` 不是 `all`**：前者是「读不到」，
/// 后者是「确认未开勿扰」。把读不到当成未启用，就变成静默放行——
/// 而契约纪律 2 明写「读不到时必须如实降级为未知而不是未启用」。
///
/// **为什么是顶层类而不是 `PresentBridgeProtocol` 的嵌套类**：Dart 不支持
/// 嵌套类声明，写进 `abstract final class` 里会变成静态成员而非类型。
abstract final class DoNotDisturbWire {
  /// `INTERRUPTION_FILTER_ALL`：**未开勿扰**（全部通知放行）。
  static const String all = 'all';

  /// `INTERRUPTION_FILTER_PRIORITY`：仅优先联系人/闹钟放行。
  static const String priority = 'priority';

  /// `INTERRUPTION_FILTER_NONE`：全部静音。
  static const String none = 'none';

  /// `INTERRUPTION_FILTER_ALARMS`：仅闹钟放行。
  static const String alarms = 'alarms';

  /// 读不到（无 DND 访问权 / 服务没起 / 未知常量）。
  ///
  /// **不得折叠成 [all]**：那会让「读不到」变成「确认未开勿扰」。
  static const String unknown = 'unknown';

  /// 五值闭集（供单测穷举与两侧对照）。
  static const List<String> values = <String>[
    all,
    priority,
    none,
    alarms,
    unknown,
  ];

  /// wire 值是否在闭集内。
  static bool isKnown(String value) => values.contains(value);

  /// 把 Kotlin 回来的原始值翻成 `bool?`（**唯一翻译处**）。
  ///
  /// | 入参 | 返回 | 含义 |
  /// |---|---|---|
  /// | `all` | `false` | 确认未开勿扰 |
  /// | `priority` / `none` / `alarms` | `true` | 勿扰开启 |
  /// | `unknown` / `null` / 其它任意值 | `null` | 未知 |
  ///
  /// **闭集之外的值一律 `null`**，不猜：旧版 Kotlin 可能回一个本版不认识的
  /// 字符串，把不认识的值当 `false` 就是「静默放行」。
  ///
  /// 判据本体是契约 §8.10.2 原句：「返回值不是 `INTERRUPTION_FILTER_ALL`
  /// 即为真」——所以这里写成「等于 `all` 即假，已知的三值即真，其余未知」。
  static bool? toDoNotDisturb(Object? wire) {
    if (wire is! String) return null;
    if (wire == all) return false;
    if (wire == priority || wire == none || wire == alarms) return true;
    return null;
  }
}

/// 一次下发的负载（Dart → Kotlin）。
class PresentSnapshotPayload {
  const PresentSnapshotPayload({
    required this.snapshot,
    this.nameLine,
    this.displayName,
    this.avatarAsset,
    this.packRevision,
    this.overlayStatus,
    this.slotAssetKeys = const <String, String>{},
    this.tier = 'animated',
    this.themeColors = const <String, String>{},
    this.extraAnimations = const <String, Map<String, Object?>>{},
    this.handoffAssetKeys = const <String, String>{},
    this.seatViewport,
    this.seatSizeDp,
    this.overlaySizeDp,
    this.dragAction,
  });

  final PartnerPresentationSnapshot snapshot;

  /// 名字兼状态的一句话（如「在做 X」）。
  final String? nameLine;

  /// 伙伴的**显示名**（如「大肥鱼」），空表示旧版 Dart 没发。
  ///
  /// ## 为什么名字必须下发而不是在 Kotlin 里写死
  ///
  /// 原生轻量层首版把名字与输入框占位都写成了「伙伴」，而完整对话页用的是
  /// `PartnerCopy.name`（当前「大肥鱼」）——同一个伙伴在两个面上两个名字，
  /// 用户一眼就能看出是两套实现。名字是**身份**，不是装饰文案。
  ///
  /// 与 [themeColors] 同一条纪律：Dart 侧算一次（真源是 persona 目录），
  /// Kotlin 只消费。persona 切换本身走另一条链路（`PartnerCopy.setName`），
  /// 这里只负责把「当前是谁」带到原生面。
  final String? displayName;

  /// 头像资源标识（**与席位同源**，S13/ID3）。
  final String? avatarAsset;
  final String? packRevision;
  final String? overlayStatus;

  /// 六槽各自的资源 key（Kotlin 只消费，不推导）。
  final Map<String, String> slotAssetKeys;

  /// 整面档位：`animated` / `static` / `text`。
  final String tier;

  /// 主题色（`07` §7.1.1 D1/D2；`#AARRGGBB` 字符串）。
  ///
  /// ## 为什么必须下发而不是在 Kotlin 里写常量
  ///
  /// 设计令牌是 **OKLCH 派生**的：从一套种子色按固定 L/C 偏移算出整套
  /// surface/text/tint，换配色方案时全部数值都会变。原生侧若抄一份十六进制
  /// 常量，一旦用户切调色板，原生轻量层与 Flutter 完整页就会是**两套观感**，
  /// 而且没有任何门禁能发现（D1 只扫 Dart）。
  ///
  /// 2026-11-03 实测发现的现状正是这个：`PartnerComposer.kt` 里八个手编色值
  /// （`0xFFFFFBF8` 冷白）与真实令牌（`0xFFFBF7EE` 暖米）**一个都对不上**。
  ///
  /// 键是语义名（`surface` / `bar` / `textPrimary` / …），值是可解析的颜色串。
  /// Kotlin 只消费，不推导——与 §7.2「Kotlin 是应用者不是推导者」同一条纪律。
  final Map<String, String> themeColors;

  /// 动作池（`03` §3.10.3a）：`{action: {path, loop}}`。
/// **不含时长**：一圈时长由接收侧从素材 ANMF 现场解析（见 `WebpRound`）。
  ///
  /// **与 [slotAssetKeys] 正交**：动作池不进 `stateSlots`、不参与槽位优先级，
  /// 播完回到**当时**的槽。所以缺这个字段（旧版 Dart / 没有动作池的 pack）
  /// 不影响任何槽位行为——这正是「旧载荷仍能应用槽位」的实现形态。
  ///
  /// 值用 `Map<String, Object?>` 而不是一个强类型类，理由与 `slotAssetKeys`
  /// 是 `Map<String, String>` 相同：这是**跨进程协议形状**，Kotlin 侧
  /// `parseSnapshot` 逐条宽松解析（类型不符跳过该条），两侧不需要共享类型定义。
  final Map<String, Map<String, Object?>> extraAnimations;

  /// 交接演出（`03` §3.10.3b）：`{exit: path, enter: path}`。
  ///
  /// **为什么必须走快照下发**：原生侧要播这两条素材，但它不知道 pack 在哪
  /// （包内 asset 与外置私有目录两种形态，只有 Dart 侧的 `PackLoader` 能判）。
  /// 与 [themeColors] 同一条纪律：Dart 算一次，Kotlin 只消费。
  ///
  /// **缺键即无动画**：契约允许 pack 不声明交接素材，那时原生侧按
  /// 「直接切换」处理（§3.10.3b「缺素材时」一行），不得卡住交接。
  final Map<String, String> handoffAssetKeys;

  /// 圆形席位与行内表情共享的固定归一化视口 `{scale, anchorX, anchorY}`。
  final Map<String, double>? seatViewport;

  /// 轻量层圆形席位目标直径（dp）。
  final double? seatSizeDp;

  /// 悬浮窗全身形态目标边长（dp）。
  final double? overlaySizeDp;

  /// 悬浮窗拖拽悬空时播放的动作键名（对应 `extraAnimations` 内条目）。
  final String? dragAction;

  Map<String, Object?> toJson() => <String, Object?>{
    'protocolVersion': PresentBridgeProtocol.version,
    'snapshot': snapshot.toJson(),
    'tier': tier,
    if (nameLine != null) 'nameLine': nameLine,
    if (displayName != null) 'displayName': displayName,
    if (avatarAsset != null) 'avatarAsset': avatarAsset,
    if (packRevision != null) 'packRevision': packRevision,
    if (overlayStatus != null) 'overlayStatus': overlayStatus,
    'slotAssetKeys': slotAssetKeys,
    if (themeColors.isNotEmpty) 'themeColors': themeColors,
    if (extraAnimations.isNotEmpty) 'extraAnimations': extraAnimations,
    if (handoffAssetKeys.isNotEmpty) 'handoffAssetKeys': handoffAssetKeys,
    if (seatViewport != null) 'seatViewport': seatViewport,
    if (seatSizeDp != null) 'seatSizeDp': seatSizeDp,
    if (overlaySizeDp != null) 'overlaySizeDp': overlaySizeDp,
    if (dragAction != null) 'dragAction': dragAction,
  };

  /// 解析（Kotlin 回来的回报也用同一形状校验）。
  static PresentSnapshotPayload? tryParse(Object? json) {
    if (json is! Map) return null;
    if (json['protocolVersion'] != PresentBridgeProtocol.version) return null;
    final Object? rawSnapshot = json['snapshot'];
    if (rawSnapshot is! Map) return null;

    final PresentationState? state = PresentationState.tryParse(
      rawSnapshot['state'],
    );
    if (state == null) return null;
    final Object? generation = rawSnapshot['generation'];
    final Object? derivedAt = rawSnapshot['derivedAt'];
    if (generation is! int || derivedAt is! String) return null;
    final DateTime? at = DateTime.tryParse(derivedAt);
    if (at == null) return null;

    final UnavailableReason? reason = UnavailableReason.tryParse(
      rawSnapshot['reason'],
    );
    // 与 Dart 侧 `isValid` 同一条约束。
    if ((state == PresentationState.unavailable) != (reason != null)) {
      return null;
    }

    final Map<String, String> slotKeys = <String, String>{};
    final Object? rawKeys = json['slotAssetKeys'];
    if (rawKeys is Map) {
      for (final MapEntry<Object?, Object?> e in rawKeys.entries) {
        if (e.value is String) slotKeys[e.key.toString()] = e.value! as String;
      }
    }

    final Map<String, String> themeColors = <String, String>{};
    final Object? rawColors = json['themeColors'];
    if (rawColors is Map) {
      for (final MapEntry<Object?, Object?> e in rawColors.entries) {
        if (e.value is String) {
          themeColors[e.key.toString()] = e.value! as String;
        }
      }
    }

    // 动作池（`03` §3.10.3a）。**缺省即空表**——旧载荷没有这一段，
    // 仍然要能解析出来（槽位键与动作池正交，缺它不影响槽位应用）。
    // 逐条宽松：value 不是 Map 或 path 不是 String 就跳过该条，不整体返回 null。
    //
    // **不含时长**（2026-11-07 修订）：manifest 与投影都不再携带时长字段，
    // 载荷里也不再传。一圈时长由接收侧 `WebpRound` 从素材 ANMF 现场解析——
    // 跨进程传一个「解析结果」会把第二个真源搬进 IPC 协议里。
    final Map<String, Map<String, Object?>> extraAnimations =
        <String, Map<String, Object?>>{};
    final Object? rawExtra = json['extraAnimations'];
    if (rawExtra is Map) {
      for (final MapEntry<Object?, Object?> e in rawExtra.entries) {
        final Object? value = e.value;
        if (value is! Map) continue;
        final Object? path = value['path'];
        if (path is! String || path.isEmpty) continue;
        final Object? loop = value['loop'];
        extraAnimations[e.key.toString()] = <String, Object?>{
          'path': path,
          'loop': loop == true,
        };
      }
    }

    // 交接演出表（`03` §3.10.3b）：与动作池一样逐条宽松解析，
    // 缺省即空表——旧载荷没有这一段，仍然要能解析出来。
    final Map<String, String> handoffKeys = <String, String>{};
    final Object? rawHandoff = json['handoffAssetKeys'];
    if (rawHandoff is Map) {
      for (final MapEntry<Object?, Object?> e in rawHandoff.entries) {
        final Object? value = e.value;
        if (value is! String || value.isEmpty) continue;
        handoffKeys[e.key.toString()] = value;
      }
    }

    Map<String, double>? seatViewport;
    final Object? rawVp = json['seatViewport'];
    if (rawVp is Map &&
        rawVp['scale'] is num &&
        rawVp['anchorX'] is num &&
        rawVp['anchorY'] is num) {
      seatViewport = <String, double>{
        'scale': (rawVp['scale'] as num).toDouble(),
        'anchorX': (rawVp['anchorX'] as num).toDouble(),
        'anchorY': (rawVp['anchorY'] as num).toDouble(),
      };
    }

    return PresentSnapshotPayload(
      snapshot: PartnerPresentationSnapshot(
        generation: generation,
        derivedAt: at,
        state: state,
        unavailableReason: reason,
        streaming: rawSnapshot['streaming'] == true,
        desiredVisible: rawSnapshot['desiredVisible'] != false,
        nameLine: rawSnapshot['nameLine'] as String?,
        personaKey: rawSnapshot['personaKey'] as String?,
        packId: rawSnapshot['packId'] as String?,
      ),
      nameLine: json['nameLine'] as String?,
      displayName: json['displayName'] as String?,
      avatarAsset: json['avatarAsset'] as String?,
      packRevision: json['packRevision'] is String ? json['packRevision'] as String : null,
      overlayStatus: json['overlayStatus'] is String ? json['overlayStatus'] as String : null,
      slotAssetKeys: slotKeys,
      tier: (json['tier'] as String?) ?? 'animated',
      themeColors: themeColors,
      extraAnimations: extraAnimations,
      handoffAssetKeys: handoffKeys,
      seatViewport: seatViewport,
      seatSizeDp: json['seatSizeDp'] is num
          ? (json['seatSizeDp'] as num).toDouble()
          : null,
      overlaySizeDp: json['overlaySizeDp'] is num
          ? (json['overlaySizeDp'] as num).toDouble()
          : null,
      dragAction: json['dragAction'] as String?,
    );
  }
}

/// 一次应用结果（Kotlin → Dart）。
class SnapshotAppliedReport {
  const SnapshotAppliedReport({
    required this.generation,
    required this.applied,
    this.rejectedReason,
  });

  final int generation;

  /// 是否真的应用了（旧 generation 会被丢弃，此时 applied=false）。
  final bool applied;

  /// 拒绝原因（`stale-generation` / `protocol-mismatch` / `apply-failed`）。
  final String? rejectedReason;

  Map<String, Object?> toJson() => <String, Object?>{
    'generation': generation,
    'applied': applied,
    if (rejectedReason != null) 'rejectedReason': rejectedReason,
  };

  static SnapshotAppliedReport? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? g = json['generation'];
    if (g is! int) return null;
    return SnapshotAppliedReport(
      generation: g,
      applied: json['applied'] == true,
      rejectedReason: json['rejectedReason'] as String?,
    );
  }
}

/// 一次窗口事件（Kotlin → Dart）。**`actual` 的唯一来源。**
class WindowEventReport {
  const WindowEventReport({
    required this.kind,
    required this.at,
    this.visible,
    this.surface,
    this.detail,
  });

  /// `shown` / `hidden` / `attached` / `detached` / `destroyed`。
  final String kind;

  final DateTime at;

  /// 窗口是否可见（`actual`）。
  final bool? visible;

  /// `overlay` / `lightweight` / `wake-card`。
  final String? surface;

  final Map<String, Object?>? detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'at': at.toIso8601String(),
    if (visible != null) 'visible': visible,
    if (surface != null) 'surface': surface,
    if (detail != null) 'detail': detail,
  };

  static WindowEventReport? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? kind = json['kind'];
    final Object? at = json['at'];
    if (kind is! String || at is! String) return null;
    final DateTime? parsed = DateTime.tryParse(at);
    if (parsed == null) return null;
    return WindowEventReport(
      kind: kind,
      at: parsed,
      visible: json['visible'] is bool ? json['visible'] as bool : null,
      surface: json['surface'] as String?,
      detail: json['detail'] is Map
          ? <String, Object?>{
              for (final MapEntry<Object?, Object?> e
                  in (json['detail']! as Map).entries)
                e.key.toString(): e.value,
            }
          : null,
    );
  }

  /// 是否证明了「窗口真的可见」。
  bool get provesVisible => kind == 'shown' && visible == true;
}

/// 一次输入提交（Kotlin → Dart）。
///
/// **Kotlin 不保存会话消息正文**（§7.3.3）：它只持有输入框当前字符串与
/// 待提交标记。提交时把文本交给 Dart，Dart 生成 `clientTurnId`。
class ComposerSubmitReport {
  const ComposerSubmitReport({
    required this.text,
    required this.at,
    this.draftId,
  });

  final String text;
  final DateTime at;

  /// 草稿标识（用于「交接重放只恢复呈现，不重复发送」的判据）。
  final String? draftId;

  Map<String, Object?> toJson() => <String, Object?>{
    'text': text,
    'at': at.toIso8601String(),
    if (draftId != null) 'draftId': draftId,
  };

  static ComposerSubmitReport? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? text = json['text'];
    final Object? at = json['at'];
    if (text is! String || at is! String) return null;
    final DateTime? parsed = DateTime.tryParse(at);
    if (parsed == null) return null;
    return ComposerSubmitReport(
      text: text,
      at: parsed,
      draftId: json['draftId'] as String?,
    );
  }
}

/// 用户点「展开完整对话」的请求（Kotlin → Dart；`07` §7.3.2、§7.3.4）。
///
/// [draft] 是用户已经打进去、还没发送的文本。**必须原样带到完整页**：
/// 契约要求「展开到完整页不丢文本」，用户在轻量层打了一半字再点展开，
/// 那段字消失了是最容易被投诉的一种丢失。
class ExpandFullRequest {
  const ExpandFullRequest({required this.draft, required this.at});

  /// 轻量层输入框里的当前草稿（可能为空串）。
  final String draft;

  /// Kotlin 侧发起的时刻（用于交接重放去重）。
  final DateTime at;

  Map<String, Object?> toJson() => <String, Object?>{
    'draft': draft,
    'at': at.toIso8601String(),
  };

  static ExpandFullRequest? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? at = json['at'];
    if (at is! String) return null;
    final DateTime? parsed = DateTime.tryParse(at);
    if (parsed == null) return null;
    // 草稿缺失按空串处理：这是「没打字就点展开」的正常路径，
    // 不该让整个请求被丢掉（那样按钮又变成没反应）。
    final Object? draft = json['draft'];
    return ExpandFullRequest(
      draft: draft is String ? draft : '',
      at: parsed,
    );
  }
}

/// 锁屏卡上的一次用户动作（Kotlin → Dart；`07` §7.8.6；W3-3 第 4 条）。
///
/// ## 为什么这个类直到现在才存在
///
/// Kotlin 侧 `PresentBridge.onWakeActionRequest` 一直在发（`PartnerWakeActivity`
/// 的 `onSubmit` / `onExpandFull` / `onOpenPending` 三处），Dart 侧此前只把这个
/// 方法名登记进 switch 的「暂无消费者」组并记一行日志——**事件到达即被丢弃**。
/// 后果不是界面错，而是语义错：用户在锁屏卡上回了一句话，或者点了「展开」，
/// Dart 侧完全不知道，例行任务的「到点该跑」也就没有任何触发源。
///
/// ## 字段为什么只有这三个
///
/// 与 Kotlin `mapOf("occurrenceId", "action", "payload")` 一一对应。`at` 是
/// Kotlin 侧自己的时间戳，**不收**：这条链上没有任何跨端时间比较，收了就得
/// 处理时钟偏差，而处理方式会立刻变成第二套判据。
class WakeActionReport {
  const WakeActionReport({
    required this.occurrenceId,
    required this.action,
    required this.payload,
  });

  /// 排程时给的稳定 id（任务提醒是 `occurrenceKey`，例行是 `routine:<id>`，
  /// 唤醒卡是 `wake:<wakeId>`）。消费方按前缀分流，**不靠猜**。
  final String occurrenceId;

  /// 动作闭集，见 [actionReplyText] 等常量。未知值原样保留：调用方按
  /// [isKnownAction] 判，不许静默当成某个已知动作。
  final String action;

  /// 动作携带的正文：`reply_text` 是用户打的字，`expand_full` / `open_pending`
  /// 是当时的草稿（可能为空串）。**不记日志**（`09` 证据纪律）。
  final String payload;

  /// 锁屏卡上回了句话。
  static const String actionReplyText = 'reply_text';

  /// 点「展开完整对话」。
  static const String actionExpandFull = 'expand_full';

  /// 点「看待办」。
  static const String actionOpenPending = 'open_pending';

  /// 闭集全集。
  static const List<String> knownActions = <String>[
    actionReplyText,
    actionExpandFull,
    actionOpenPending,
  ];

  /// 是不是闭集里的动作。
  bool get isKnownAction => knownActions.contains(action);

  Map<String, Object?> toJson() => <String, Object?>{
    'occurrenceId': occurrenceId,
    'action': action,
    'payload': payload,
  };

  static WakeActionReport? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? occurrenceId = json['occurrenceId'];
    final Object? action = json['action'];
    if (occurrenceId is! String || action is! String) return null;
    // 两者任一为空就是坏载荷：`occurrenceId` 空 = 不知道是哪张卡的动作，
    // `action` 空 = 不知道该做什么。放行只会让下游拿到一个无法判断的事件。
    if (occurrenceId.isEmpty || action.isEmpty) return null;
    final Object? payload = json['payload'];
    return WakeActionReport(
      occurrenceId: occurrenceId,
      action: action,
      // 载荷缺失按空串处理（`expand_full` 没打字时 Kotlin 就给空串，
      // 缺字段是同一种情况的另一种编码），不让整个事件被丢掉。
      payload: payload is String ? payload : '',
    );
  }
}

/// 回填轻量层消息区时的一条消息（契约 `04` §4.7.9 判据①）。
///
/// **为什么是强类型而不是裸 Map**：这条载荷是「历史重放」，字段少但错一个
/// 字段的后果是气泡顺序错或表情错位——两者都是静默错误（界面照样有气泡，
/// 只是不对）。强类型让编译器替我们在七处测试替身与两处生产实现上把关。
///
/// 三个字段与 [PresentBridgeWriter.appendPartnerBubble] 的参数一一对应，
/// 因为 Kotlin 侧的重放就是「按顺序对每条调用现成的 addMessage」——
/// **不新增第二套渲染路径**。
class ComposerRestoreMessage {
  ComposerRestoreMessage({
    required this.text,
    required this.fromPartner,
    List<String> emotions = const <String>[],
  }) : emotions = List<String>.unmodifiable(emotions);

  /// 气泡文本。**已编码**：行内小表情的位置上是 U+FFFC 占位符
  /// （编码由 `InlineEmotionEncoder.encode` 负责，与追加路径同一实现）。
  final String text;

  /// true = 伙伴气泡，false = 用户气泡。
  final bool fromPartner;

  /// **有序**表情资源路径表：第 N 个 U+FFFC 占位符对应 `emotions[N]`。
  ///
  /// 不可变：重放载荷一旦构造就不得被调用方改写（否则同一份历史
  /// 两次下发可能不同）。
  final List<String> emotions;

  /// 载荷形状：`{text, fromPartner, emotions}`。
  ///
  /// **`emotions` 始终写出**（空也写 `[]`）：空数组与「字段缺失」在
  /// Kotlin 侧会走不同分支——缺失是旧包/坏载荷，空数组是「这条没有表情」。
  /// 让两者可分辨，比省一个字段重要。
  Map<String, Object?> toJson() => <String, Object?>{
    'text': text,
    'fromPartner': fromPartner,
    'emotions': emotions,
  };

  @override
  String toString() =>
      'ComposerRestoreMessage(fromPartner: $fromPartner, '
      'text: $text, emotions: $emotions)';
}

/// 桥接写入器的接口（Dart 侧）。
///
/// **实现只负责「把快照送到 Kotlin」**，不管展示。
abstract class PresentBridgeWriter {
  /// 下发一张快照。返回 Kotlin 的应用回报。
  Future<SnapshotAppliedReport> apply(PresentSnapshotPayload payload);

  /// 设置 `desired` 可见性。**这是 Dart 的决定权。**
  Future<void> setDesiredVisible(bool visible);

  /// 请求展开 / 收起轻量层。
  Future<void> expandLightweight();
  Future<void> collapseLightweight();

  /// 往轻量层追加一条伙伴气泡（`07` §7.3.3）。
  ///
  /// 轻量层是原生 View，Dart 算出的回复必须经这条下行方法才能显示。
  /// 失败不得抛：轻量层可能已经关闭（用户点了关闭再回话），
  /// 那时「回话没显示」是正常的，不是错误。
  ///
  /// [emotions] 是**行内小表情的有序资源路径表**（`07` §7.6.6）：
  /// [text] 里的第 N 个 U+FFFC 占位符对应 `emotions[N]`。
  ///
  /// 为什么让 Dart 编码、原生只贴图：id → 路径的解析真源在 Dart 的 pack
  /// 模型里，原生再写一份就是第二份解析器；而且标记语法一旦进原生，
  /// 长按复制会把 `[[emo:...]]` 原样抄给用户。
  ///
  /// 默认空表 = 这条气泡没有行内表情，与修前行为逐字节一致。
  Future<void> appendPartnerBubble(
    String text, {
    List<String> emotions = const <String>[],
  });

  /// **整体替换**轻量层消息区的内容（契约 `04` §4.7.9 判据①）。
  ///
  /// [messages] 是**有序**的历史：Kotlin 侧先清空消息容器再逐条重放，
  /// 所以重复下发同一份历史是幂等的（不会出现双份气泡）。
  ///
  /// **空列表 = 清空消息区**，不是「什么都不做」。
  ///
  /// ## 返回 `bool`：原生侧到底改没改消息区
  ///
  /// `true` = Kotlin 侧真的执行了替换；**空列表也是 `true`**——
  /// 清空是一次成功的替换，不是「什么都没做」。
  /// `false` = 没有窗口（`no-surface`）/ 载荷非法（`bad-payload`）/
  /// 通道不可用（旧包、单测环境、通道抛异常）。
  ///
  /// **为什么不能是 `void`**：`invokeMethod<void>` 会把 Kotlin 回的
  /// `{ok:false, code:...}` 直接丢掉，于是上层照常打「回填成功」的日志——
  /// 那条日志无法证伪：回填到底发生没发生只能靠人眼截图。判据①要求
  /// 「日志说回填了」与「屏上真有气泡」同源，返回值就是同源的那一环。
  ///
  /// 失败不得抛，理由与 [appendPartnerBubble] 相同：轻量层可能已经关闭，
  /// 那时「历史没回填」是正常结果（下次展开会重新下发）。
  Future<bool> restoreComposerMessages(List<ComposerRestoreMessage> messages);

  /// 告诉轻量层「正在想 / 想完了」。
  Future<void> setComposerBusy(bool busy);

  /// Kotlin 侧的窗口事件流（`actual` 的唯一来源）。
  Stream<WindowEventReport> get windowEvents;

  /// Kotlin 侧的输入提交流。
  Stream<ComposerSubmitReport> get composerSubmits;
}

/// 轻量层流式行下行口的接口（**独立于 [PresentBridgeWriter]**）。
///
/// ## 为什么不并进 [PresentBridgeWriter]
///
/// 与 [ExtraAnimationSink] 同一条理由：并进去会**强制每一个
/// `implements PresentBridgeWriter` 的现存实现补齐它**（本仓现有 7 个测试替身
/// 与若干装配点），而它们都不归本任务改——那会变成越界改动。
///
/// ## 语义边界
///
/// 1. [composerStreamDelta] 是**过程中的可视化**：参数是全量前缀而非增量片段，
///    允许丢帧、重复覆盖，失败一律吞掉（原本就只是「让人看见在写字」）。
/// 2. [composerStreamFinish] 是**收口**：把已存在的流式行改写成终态正文。
///    终态真源仍是 Dart 侧算出的整条正文，与 [PresentBridgeWriter.appendPartnerBubble]
///    拿到的是同一份内容。
/// 3. 两者**只作用于轻量对话窗口**：浮层气泡挂自动隐藏计时器、且是原生裸文本，
///    逐帧重贴会重启表情 span 与计时器——原生侧据此拒绝。
abstract class ComposerStreamSink {
  /// 推一次全量前缀。失败不抛：轻量层可能已经关了。
  Future<void> composerStreamDelta(
    String text, {
    List<String> emotions = const <String>[],
  });

  /// 本轮定稿：把流式行改写为最终正文。
  ///
  /// **返回「原生真的把定稿上屏了」**，调用方据此决定要不要再补一条整条气泡：
  /// 轻量层在本轮中途被收起、旧包没有这个方法、原生回了 `ok=false`，都返回
  /// `false`——此时正文还没送达，退回 `appendPartnerBubble` 才不会丢话。
  Future<bool> composerStreamFinish(
    String text, {
    List<String> emotions = const <String>[],
  });
}

/// 动作池下行口的接口（**独立于 [PresentBridgeWriter]**）。
///
/// ## 为什么不并进 `PresentBridgeWriter`
///
/// 1. 它是**另一条下行方向**——不携带快照、不递增 generation、不改 `desired`。
///    并进去会让「短事件」与「快照下发」共用同一个写入口，而
///    `PresentationPublisher.apply` 那条入口承担着 generation 唯一序列的纪律
///    （两处下发 = 两个序列 = 竞态，见 `bridge_impl.dart` 文件头）。
/// 2. 加成员会**强制每一个 `implements PresentBridgeWriter` 的现存实现补齐它**，
///    包括不归本任务改的装配点与测试替身——那会变成越界改动。
///
/// 生产实现是 [ChannelExtraAnimationSink]，走的是**同一个通道名**
/// （[PresentBridgeProtocol.channel]），所以只有一条通道、一套协议。
abstract class ExtraAnimationSink {
  /// 播放一条动作。失败不抛——窗口没起 / 动作未声明都是表现层正常结果。
  ///
  /// ## 为什么 `roundMs` 可空
  ///
  /// 一圈时长不是 manifest 字段（`03` §3.10.3a 纪律 3），只能由该 WebP 的
  /// `ANMF` 块算出，唯一实现是 `WebpRound`。而**不是每个调用方都拿得到它**：
  /// 例如纯文本触达气泡只想让宠物动一下，它手里只有动作名，没有路径，
  /// 也就无从解析。
  ///
  /// 可空 + 「缺失即不播」，比强制一个假值好：强制就必然有人传 3000，
  /// 而 3000 正是 SPEC H3 与判据 V8 要清的「第二个真源」。Kotlin 侧
  /// 收到 `null` 会拒绝播放（宁可不动），这条降级是**正确的**。
  ///
  /// 能给时长的一方（`SeatExtraPlayback` / `ChannelExtraAnimationSink`）
  /// 自己 `WebpRound.resolve` —— 它们才知道路径。
  Future<void> playExtra(String action, {int? roundMs});

  /// 让浮窗回到某个槽的**循环动画**（批 IDLE-IMPL；见
  /// [PresentBridgeProtocol.showSlot]）。
  ///
  /// ## 为什么是纯抽象方法（不是带默认空实现的钩子）
  ///
  /// 一度写成 `async {}` 默认实现，想让不关心回槽的测试替身免改。实测**不行**：
  /// Dart 里 `implements` 要求子类实现**全部**成员，**默认实现只对
  /// `extends` 生效**——8 个 `implements ExtraAnimationSink` 的替身照样报
  /// `Missing concrete implementation of 'ExtraAnimationSink.showSlot'`。
  /// 那条「省掉越界改动」的理由因此不成立，且带方法体的抽象类成员还会多出
  /// 一条 `prefer_initializing_formals` 之外的误导性写法。
  ///
  /// 所以：**纯抽象**，8 个替身各补一行 `Future<void> showSlot(...) async {}`。
  /// 那一行也正好是「这个替身不关心回槽」的显式声明。
  ///
  /// ## 参数为什么不带 `roundMs`
  ///
  /// 停顿时长由 `ActionScheduler` 的 `_restTimer` 持有（设计 §2.3.1：呈现层
  /// 不得各自排表）。[durationMs] 只用于**日志对账**，Kotlin 侧**不许**拿它
  /// 排任何回槽定时器——排了就变成第二个真源。
  Future<void> showSlot({
    required String slotWire,
    required String? assetPath,
    required int durationMs,
    String? stillAssetPath,
    bool degraded = false,
  });
}

/// 可选交叉淡化能力（批 PLAY-2）。
///
/// 独立于 [ExtraAnimationSink] 以免给 8 个只 implements 后者的测试替身
/// 强制新增签名；生产通道与 OverlayActionSink 用 is 判断走这条扩展路径。
abstract class CrossFadeExtraAnimationSink {
  Future<void> playExtra(String action, {int? roundMs, int fadeMs = 0});

  Future<void> showSlot({
    required String slotWire,
    required String? assetPath,
    required int durationMs,
    String? stillAssetPath,
    bool degraded = false,
    int fadeMs = 0,
  });
}

/// 动作池下行口的通道实现（Dart → Kotlin）。
///
/// 失败一律吞掉并按「没播」处理：窗口没起、动作未声明、旧包没有这个分支，
/// 都是表现层的正常结果（`§3.10.3a` 第 2 条：不认识的动作按忽略处理）。
class ChannelExtraAnimationSink
    implements ExtraAnimationSink, CrossFadeExtraAnimationSink {
  const ChannelExtraAnimationSink();

  /// 进程内的动作池投影取用口（`action → {path, loop}`）。
  ///
  /// ## 为什么本类必须自己解析时长
  ///
  /// `playExtra` 的调用方（`ShortEventPublisher`、调度器的三层抽取）手里
  /// **只有动作名，没有路径**，它们无从解析 ANMF。本类是下行侧唯一知道
  /// 「动作名 → 资源路径」的地方（路径就在动作池投影里），所以
  /// `roundMs` 缺失时由这里补解析（见 [ExtraAnimationSink.playExtra]）。
  ///
  /// ## 为什么是进程级静态入口，而不是构造参数
  ///
  /// 本类是 `const` 无状态实现，生产装配点写的是 `const
  /// ChannelExtraAnimationSink()`，其中之一在 `lib/ui/partner_write_flow.dart`
  /// （**本波白名单之外**）。改构造签名会让那一处退化成「永远拿不到时长」，
  /// 于是短事件在主链路上完全不再播放——那是比本波要修的问题更严重的回归。
  ///
  /// 装入口由 [PresenceCoordinator.start] 负责：它是 pack 的持有者，也是
  /// 动作池投影的唯一生产方。与 `ShortEventBus.instance` /
  /// `SeatArtTuningStore.instance` 同一口径（进程内表现层单例）。
  /// 未安装（单测、pack 未加载）时一律按「拿不到时长」处理——Kotlin 拒绝播放，
  /// 那是正确的降级。
  static Map<String, Map<String, Object?>> Function()? _resolvePool;
  static String? Function(String action)? _resolveSemantic;

  /// 安装动作池取用口（传 `null` 卸载；`PresenceCoordinator.dispose` 用）。
  static void installPool(Map<String, Map<String, Object?>> Function()? pool) {
    _resolvePool = pool;
  }

  /// 安装语义动作随机解析口（传 `null` 卸载；多角色外部包将语义键映射到具体动作）。
  static void installSemanticResolver(String? Function(String action)? resolver) {
    _resolveSemantic = resolver;
  }

  @override
  Future<void> playExtra(
    String action, {
    int? roundMs,
    int fadeMs = 0,
  }) async {
    final String effectiveAction = _resolveSemantic?.call(action) ?? action;
    int? resolvedMs = roundMs;
    if (resolvedMs == null) {
      final Object? rawPath = _resolvePool?.call()[effectiveAction]?['path'];
      if (rawPath is String && rawPath.isNotEmpty) {
        // 解析失败返回 null → 传 null → Kotlin 不播（不猜时长）。
        resolvedMs = await WebpRound.resolve(rawPath);
      }
    }
    try {
      await const MethodChannel(PresentBridgeProtocol.channel).invokeMethod<void>(
        PresentBridgeProtocol.playExtra,
        <String, Object?>{
          'action': effectiveAction,
          // **键始终在**（值可以为 null）：Kotlin 读
          // `call.argument<Int>("roundMs")`，缺失与 0 都判「不播」，但保留
          // null 让日志能区分「没解析出时长」与「时长真的是 0」。
          'roundMs': resolvedMs,
          // **键始终在**（值恒为 int，不会是 null）：交叉淡化时长，0 表示不淡化。
          // 原生侧按冒号问号零兜底读取（`call.argument<Int>("fadeMs") ?: 0`），
          // 所以旧包没有这个分支、或这里没有传值时，两端一致地落到「不淡化」。
          'fadeMs': fadeMs,
        },
      );
    } on PlatformException {
      // 原生侧拒绝（动作未声明 / 服务没起）：表现层正常结果，不是异常。
    } on MissingPluginException {
      // 单测环境或旧包：没有原生实现时不阻断。
    }
  }

  /// 回槽循环：把槽动画路径与降级标记原样交给原生（批 IDLE-IMPL）。
  ///
  /// ## 本类为什么只做透传，不解析、不补时长
  ///
  /// 与 [playExtra] 的区别在于「谁负责查表」：`playExtra` 只拿到动作名，
  /// 所以本类要自己从动作池投影里取路径、解析一圈时长。而 `showSlot` 的
  /// 路径由 `ActionScheduler` 用 `LoadedPack.animatedPathFor` 解析一次、
  /// 随决策下发（设计 §2.3.2：两端不再各自查表、不再各自抽样）。
  /// 这里再查一次就等于把「同一份决策」拆成两份可能不一致的来源。
  ///
  /// ## 失败一律吞掉
  ///
  /// 与 [playExtra] 同口径：窗口没起、服务没起、旧包没有这个分支，
  /// 都是表现层正常结果。区别是它**不重试也不降级**——降级链已经在 Dart
  /// 侧算进决策里（`stillAssetPath` / 保持最后一帧），原生只需照做。
  @override
  Future<void> showSlot({
    required String slotWire,
    required String? assetPath,
    required int durationMs,
    String? stillAssetPath,
    bool degraded = false,
    int fadeMs = 0,
  }) async {
    try {
      await const MethodChannel(PresentBridgeProtocol.channel).invokeMethod<void>(
        PresentBridgeProtocol.showSlot,
        <String, Object?>{
          // 三个键名由原生侧定（PresentBridge.kt::SHOW_SLOT 读 slot/path/stillPath）：
          // 原生只认这三个，多传的键会被忽略——所以这里**不传** durationMs 与
          // degraded。停顿时长在 Dart 侧（_restTimer 是唯一真源），原生若拿到
          // 它就会想排表；degraded 由「有没有 path」在原生侧自然推出。
          'slot': slotWire,
          // 值可为 null：Kotlin 读 `call.argument<String>` 时缺失与 null 同判
          // 「不可解析」，保留 null 只为让日志能区分「这个包没有 animatedFrame」。
          'path': assetPath,
          'stillPath': stillAssetPath,
          'fadeMs': fadeMs,
        },
      );
    } on PlatformException {
      // 原生侧拒绝（服务没起 / 窗口不在）：表现层正常结果。
    } on MissingPluginException {
      // 单测环境或旧包：没有原生实现时不阻断。
    }
  }
}

/// 触达通知下行口的接口（`07` §7.9、§7.13；S16）。
///
/// ## 为什么独立于 [PresentBridgeWriter]
///
/// 与 [ExtraAnimationSink] 同一个理由：它是**另一条下行方向**——不携带快照、
/// 不递增 generation、不改 `desired`。并进 `PresentBridgeWriter` 会强制每一个
/// 现存实现（含装配点与测试替身）补齐它，那是越界改动。
///
/// ## 返回码而不是 `void`
///
/// 触达必须区分三种结果，混在一起就无法回答「这条提醒到底发没发出去」：
///
/// | 码 | 含义 | 后果 |
/// |---|---|---|
/// | `posted` | 已交给系统通知管理器 | 可记 `shown_surface` |
/// | `suppressed` | 仲裁器判定不该发（已有面 shown / 没选中通知面） | **不构成打扰**，不占静默窗口 |
/// | `unavailable` | 通知信道不可用（服务没起 / 权限没给） | 如实回报，**不假装成功** |
///
/// 「已交给系统」**不等于**「用户看到了」——那只能由 `actual` 证明（§7.5.2）。
/// 本接口不声称 `provenShown`。
abstract class OutreachNotificationSink {
  /// 投递一条触达通知。
  ///
  /// [itemId] 是稳定业务键（`OutreachItem.id`），Kotlin 用它做
  /// 「同一 item 重发替换而非堆叠」（`tagForItem`）。
  Future<OutreachNotificationResult> postOutreach({
    required String itemId,
    required String title,
    required String body,
  });

  /// 撤回某条 item 的通知（用户 dismiss 后必须撤掉屏上的那张）。
  Future<void> cancelOutreach(String itemId);
}

/// 一次触达通知投递的结果（见 [OutreachNotificationSink] 的码表）。
class OutreachNotificationResult {
  const OutreachNotificationResult({
    required this.code,
    this.detail,
  });

  /// 成功交给系统通知管理器。
  const OutreachNotificationResult.posted()
      : code = 'posted',
        detail = null;

  /// 仲裁器判定不该发。
  const OutreachNotificationResult.suppressed(String reason)
      : code = 'suppressed',
        detail = reason;

  /// 信道不可用（如实回报，不假装成功）。
  const OutreachNotificationResult.unavailable(String reason)
      : code = 'unavailable',
        detail = reason;

  final String code;

  /// 附加原因（仅 `suppressed` / `unavailable` 有值）。
  final String? detail;

  bool get isPosted => code == 'posted';

  Map<String, Object?> toJson() => <String, Object?>{
    'code': code,
    if (detail != null) 'detail': detail,
  };
}

/// 触达通知下行口的通道实现（Dart → Kotlin）。
///
/// 走**同一个通道名**（[PresentBridgeProtocol.channel]），所以只有一条通道、
/// 一套协议；方法名是 [PresentBridgeProtocol.postOutreach] /
/// [PresentBridgeProtocol.cancelOutreach]。
///
/// 失败按码返回而不是抛：服务没起、权限没给都是运行时正常结果，
/// 抛出去只会变成一个没人处理的异步异常（表现是「触达静默不工作」）。
class ChannelOutreachNotificationSink implements OutreachNotificationSink {
  const ChannelOutreachNotificationSink();

  @override
  Future<OutreachNotificationResult> postOutreach({
    required String itemId,
    required String title,
    required String body,
  }) async {
    try {
      final Object? reply =
          await const MethodChannel(PresentBridgeProtocol.channel).invokeMethod<Object?>(
        PresentBridgeProtocol.postOutreach,
        <String, Object?>{
          'itemId': itemId,
          'title': title,
          'body': body,
        },
      );
      // **必须看返回值**：`invokeMethod<void>` 会把原生侧的
      // `{ok: false, code: ...}` 直接丢掉，于是上层以为「投出去了」。
      // 同一形态在 `appendPartnerBubble` 上已踩过（见 `MethodChannelPresentBridge`）。
      if (reply is Map) {
        final Object? ok = reply['ok'];
        if (ok == false) {
          final Object? code = reply['code'];
          return OutreachNotificationResult.unavailable(
            code is String && code.isNotEmpty ? code : 'rejected',
          );
        }
      }
      return const OutreachNotificationResult.posted();
    } on PlatformException catch (error) {
      return OutreachNotificationResult.unavailable(error.code);
    } on MissingPluginException {
      // 单测环境或旧包：没有原生实现 → 如实回报不可用，不假装成功。
      return const OutreachNotificationResult.unavailable('no-plugin');
    }
  }

  @override
  Future<void> cancelOutreach(String itemId) async {
    try {
      await const MethodChannel(PresentBridgeProtocol.channel).invokeMethod<void>(
        PresentBridgeProtocol.cancelOutreach,
        <String, Object?>{'itemId': itemId},
      );
    } on PlatformException {
      // 撤回失败是表现层正常结果（通知已被用户划掉 / 服务没起）。
    } on MissingPluginException {
      // 同上。
    }
  }
}

/// 系统勿扰模式的查询口（`08` §8.10.2 闸门 2 第二个来源）。
///
/// ## 为什么独立于 [PresentBridgeWriter]
///
/// 与 [ExtraAnimationSink] / [OutreachNotificationSink] 同一个理由：它是**另一条
/// 下行方向**（不携带快照、不递增 generation）。并进 `PresentBridgeWriter` 会强制
/// 每一个现存实现（`MethodChannelPresentBridge` 与 `presence_coordinator.dart` 的
/// `_ActionPoolWriter`）以及测试替身补齐它，那是越界改动。
///
/// ## 为什么返回 `bool?` 而不是 `bool`
///
/// 契约纪律 2：读不到时必须如实降级为「未知」而不是「未启用」。
/// `bool` 只有一个假值，会把两者压成同一个——于是「没有 DND 访问权」
/// 变成「确认未开勿扰」，闸门静默放行。`null` 保留了这个区别，
/// 保守方向由调用方决定（`outreach_dispatcher.dart` 取「宁可不发」）。
abstract class DoNotDisturbSink {
  /// 查询当前系统勿扰状态。
  ///
  /// 返回 `true` = 勿扰开启（非 `INTERRUPTION_FILTER_ALL`）；
  /// `false` = 确认未开（`all`）；
  /// `null` = 未知（无权限 / 服务没起 / 通道缺失 / 无法识别的 wire 值）。
  Future<bool?> query();
}

/// 系统勿扰查询的通道实现（Dart → Kotlin）。
///
/// 走**同一个通道名**（[PresentBridgeProtocol.channel]），方法名
/// [PresentBridgeProtocol.queryDoNotDisturb]。所以只有一条通道、一套协议。
///
/// 失败一律返回 `null`（未知）而不是 `false`：那是契约纪律 2 的落点。
class ChannelDoNotDisturbSink implements DoNotDisturbSink {
  const ChannelDoNotDisturbSink();

  @override
  Future<bool?> query() async {
    try {
      final Object? reply =
          await const MethodChannel(PresentBridgeProtocol.channel)
              .invokeMethod<Object?>(
                PresentBridgeProtocol.queryDoNotDisturb,
              );
      return DoNotDisturbWire.toDoNotDisturb(reply);
    } on PlatformException {
      // 原生侧拒绝（无 DND 访问权 / 服务没起）：未知，不是「未启用」。
      return null;
    } on MissingPluginException {
      // 单测环境或旧包：通道不存在。同样只能记未知。
      return null;
    }
  }
}

/// 轻量层确认摘要下行口的接口（`07` §7.4.1 第 4 个成员）。
///
/// ## 为什么独立成一个接口
///
/// 与 [ExtraAnimationSink] / [OutreachNotificationSink] 同一个理由：它是**另一条
/// 下行方向**（不携带快照、不递增 generation）。并进 `PresentBridgeWriter` 会强制
/// 每一个现存实现（含装配点与测试替身）补齐它，那是越界改动。
///
/// ## 与第 5 个成员的分工
///
/// | 成员 | 回答 | 载体 |
/// |---|---|---|
/// | 4 确认摘要 | 「确认什么」 | 本接口（文本内容） |
/// | 5 待处理条目 | 「点这里处理」 | `setComposerBusy` 之外的布尔开关 |
///
/// 只有第 5 个成员时，用户看到「有需要你确认的事项」却不知道是什么事。
abstract class LightweightConfirmSummarySink {
  /// 显示 / 更新摘要。[text] 为空时由实现方隐藏整行（空摘要等于没有）。
  Future<void> showConfirmSummary(String text);

  /// 隐藏摘要（提案已处置 / 用户离开轻量层）。
  Future<void> hideConfirmSummary();
}

/// 确认摘要下行口的通道实现（Dart → Kotlin）。
///
/// 走同一个通道名（[PresentBridgeProtocol.channel]）。失败吞掉：轻量层没开时
/// 「摘要没送到」是正常结果（用户根本没在轻量层里），不是错误。
class ChannelConfirmSummarySink implements LightweightConfirmSummarySink {
  const ChannelConfirmSummarySink();

  @override
  Future<void> showConfirmSummary(String text) async {
    try {
      await const MethodChannel(PresentBridgeProtocol.channel).invokeMethod<void>(
        PresentBridgeProtocol.showConfirmSummary,
        <String, Object?>{'summary': text},
      );
    } on PlatformException {
      // 轻量层没开：正常结果，不是异常。
    } on MissingPluginException {
      // 单测环境或旧包。
    }
  }

  @override
  Future<void> hideConfirmSummary() async {
    try {
      await const MethodChannel(PresentBridgeProtocol.channel).invokeMethod<void>(
        PresentBridgeProtocol.hideConfirmSummary,
      );
    } on PlatformException {
      // 同上。
    } on MissingPluginException {
      // 同上。
    }
  }
}

/// `desired` 与 `actual` 的对账器（§7.5.2；S6）。
///
/// **只有 `actual` 能证明 shown。** 这个类把两个来源的可见性合起来，
/// 并给出「不一致」的诊断——不一致不是错误，是需要观察的事实
/// （窗口动画有时间差）。
class VisibilityReconciler {
  VisibilityReconciler();

  bool _desired = false;
  bool? _actual;
  DateTime? _lastActualAt;

  bool get desired => _desired;

  /// `actual` 为 null 表示还没收到任何窗口事件（**不能假设已显示**）。
  bool? get actual => _actual;

  DateTime? get lastActualAt => _lastActualAt;

  /// 当前是否真的显示了。
  ///
  /// **`actual == null` 时返回 false**——没收到窗口事件就不能声称显示。
  bool get isShown => _actual == true;

  void setDesired(bool value) {
    _desired = value;
  }

  void applyWindowEvent(WindowEventReport event) {
    if (event.visible != null) {
      _actual = event.visible;
      _lastActualAt = event.at;
    } else if (event.kind == 'destroyed' || event.kind == 'detached') {
      _actual = false;
      _lastActualAt = event.at;
    }
  }

  /// 对账结论。
  VisibilityPair get pair => VisibilityPair(
    desired: _desired,
    actual: _actual ?? false,
    lastWindowEventAt: _lastActualAt,
  );

  /// 是否处于「想要显示但没显示」的不一致（需要诊断）。
  bool get isDesiredButNotShown => _desired && _actual != true;

  /// 是否处于「不想要但还在显示」的不一致（收起失败）。
  bool get isShownButNotDesired => !_desired && _actual == true;
}
