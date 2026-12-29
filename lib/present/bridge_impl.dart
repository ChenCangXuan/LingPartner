/// 呈现桥接的 Dart 侧实现（契约 `07` §7.2、§7.5.1；S1、S13）。
///
/// 把 `PresentBridgeProtocol` 的协议形状接到 MethodChannel 上。
///
/// **为什么 Kotlin 侧必须是「应用者」而不是「推导者」**：如果两边形各自推导，
/// 它们会在「引擎刚挂掉、事件还没到」的时间窗里给出两个不同的状态，
/// 用户看到的伙伴与状态栏文字会互相矛盾。所以只有 Dart 推导，Kotlin 只应用。
library;

import 'dart:async';

import 'package:flutter/services.dart';

import '../core/logging/app_logger.dart';
import '../core/partner/partner_copy.dart';
import '../router/status_tag.dart' show kStatusConnectingPhrase;
import 'bridge_protocol.dart';
import 'derivation.dart';
import 'inline_emotion_encoder.dart';
import 'pack_loader.dart';
import 'presentation_state.dart';
import 'theme_colors.dart';

part 'bridge_publisher.dart';

/// 平台通道实现。
class MethodChannelPresentBridge
    implements PresentBridgeWriter, ComposerStreamSink, EnhancedBubbleSink {
  /// 当前 pack 的惰性查询口（由在场协调器在 pack 就绪后安装）。
  ///
  /// 与 `ChannelExtraAnimationSink.installPool` 同一条裁定：桥接不自持 pack，
  /// 也不新增全局状态；闭包由装配点给，换根后自然读到新 pack。
  static LoadedPack? Function()? _packProvider;

  /// 安装 pack 查询口（只装不卸：多实例共用一个静态槽，卸会误清别人的）。
  static void installPackProvider(LoadedPack? Function() provider) =>
      _packProvider = provider;

  /// D174 一次性诊断：只记 id 与计数，绝不记正文。
  static bool _userEchoDiagnosticLogged = false;

  MethodChannelPresentBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(PresentBridgeProtocol.channel) {
    _channel.setMethodCallHandler(_onPlatformCall);
    // 展开信号的补发钩子（BLK-1）：订阅者晚到时，若「已展开」仍成立就补一次。
    _composerExpands.onListen = _replayComposerExpandedIfNeeded;
    _openQuickChatRequests.onListen = _replayOpenQuickChatIfNeeded;
  }

  final MethodChannel _channel;

  final StreamController<WindowEventReport> _windowEvents =
      StreamController<WindowEventReport>.broadcast();
  final StreamController<ComposerSubmitReport> _composerSubmits =
      StreamController<ComposerSubmitReport>.broadcast();
  final StreamController<void> _overlayTaps = StreamController<void>.broadcast();
  final StreamController<ExpandFullRequest> _expandFullRequests =
      StreamController<ExpandFullRequest>.broadcast();
  final StreamController<WakeActionReport> _wakeActions =
      StreamController<WakeActionReport>.broadcast();
  final StreamController<bool> _openQuickChatRequests =
      StreamController<bool>.broadcast();
  final StreamController<void> _quickChatClosedEvents =
      StreamController<void>.broadcast();
  final StreamController<BubbleInteractionReport> _bubbleInteractions =
      StreamController<BubbleInteractionReport>.broadcast();
  bool? _pendingOpenQuickChatExternal;

  /// 展开信号的控制器。
  ///
  /// **`onListen` 是 BLK-1 的闭合点**（在构造函数体里挂，因为字段初始化式
  /// 拿不到 `this`）：见 [composerExpanded] 与
  /// [_replayComposerExpandedIfNeeded] 的说明。
  final StreamController<void> _composerExpands =
      StreamController<void>.broadcast();

  /// 最近一次上行说过的「展开了」是否仍然成立（BLK-1 的持久状态）。
  ///
  /// 为什么必须由桥接自己记：Kotlin 侧的 `PartnerHostService.expandComposer`
  /// 在窗口 `show()` 成功之后**立刻**发 `onComposerExpanded`，而本桥接的消费者
  /// （`main.dart::_wireLightweightLinks`）挂在 `presenceCoordinator.start()`
  /// 之后、属启动晚期。单条无缓冲的广播流在「事件先到、订阅后到」时把事件
  /// 永久丢掉——那就是判据①（契约 `04` §4.7.9）冷启不回填的根因。
  ///
  /// 置位/复位都只由平台上行驱动（[PresentBridgeProtocol.onComposerExpanded]
  /// / [PresentBridgeProtocol.onComposerClosed]），不掺业务判断：
  /// 这是「事实缓存」，不是「要不要回填」的决策点。
  bool _composerExpanded = false;

  /// 展开代际：每收到一次 `onComposerExpanded` 加一。
  ///
  /// 存在的唯一理由是**去重**：`wireComposerExpandTrigger` 同时走「补发」与
  /// 「直查」两条路，同一轮展开会被命中两次（一次同步、一次微任务）。
  /// 按「处理到哪一代」判而不是按「刚才有没有跑过」判，才能既压掉重复、
  /// 又不吃掉「收起再展开」。
  int _composerExpandEpoch = 0;

  @override
  Stream<WindowEventReport> get windowEvents => _windowEvents.stream;

  @override
  Stream<ComposerSubmitReport> get composerSubmits => _composerSubmits.stream;

  /// 锁屏卡上的用户动作（`07` §7.8.6）。
  ///
  /// **修前这条流不存在**：Kotlin 一直在发 `onWakeActionRequest`，Dart 的
  /// switch 把它归进「闭集登记，暂无消费者」组，只记一行日志。于是锁屏卡上
  /// 的任何动作都在到达后立刻消失——包括「稍后叫你」到点之后点「展开」。
  ///
  /// 订阅方按 [WakeActionReport.occurrenceId] 的前缀分流（`routine:` /
  /// `wake:` / 其余按任务提醒处理），**不在这里分流**：本层只负责把事件
  /// 如实搬上来，判据归装配层（`lib/main.dart`）。
  Stream<WakeActionReport> get wakeActions => _wakeActions.stream;

  /// 悬浮层被轻点（S1：轻点直接展开轻量对话，不先选模式）。
  Stream<void> get overlayTaps => _overlayTaps.stream;

  /// 路线 B：原生侧请求打开统一快聊界面（true=跨应用透明宿主，false=应用内遮罩）。
  Stream<bool> get openQuickChatRequests => _openQuickChatRequests.stream;

  /// 当前仍待消费的快聊请求（冷启或订阅晚到时由监听者补取）。
  bool? takePendingOpenQuickChatExternal() {
    final bool? pending = _pendingOpenQuickChatExternal;
    _pendingOpenQuickChatExternal = null;
    return pending;
  }

  void _replayOpenQuickChatIfNeeded() {
    final bool? pending = _pendingOpenQuickChatExternal;
    if (pending == null || _openQuickChatRequests.isClosed) return;
    _pendingOpenQuickChatExternal = null;
    scheduleMicrotask(() {
      if (!_openQuickChatRequests.isClosed) {
        _openQuickChatRequests.add(pending);
      }
    });
  }

  /// 路线 B：原生外部快聊窗口已关闭。
  Stream<void> get quickChatClosedEvents => _quickChatClosedEvents.stream;

  /// V1.6-W2：独立增强悬浮气泡的交互事件流。
  Stream<BubbleInteractionReport> get bubbleInteractions =>
      _bubbleInteractions.stream;

  /// 用户在轻量层点了「展开完整对话」（`07` §7.3.2、§7.3.4）。
  ///
  /// **携带草稿**：契约要求「展开到完整页不丢文本」。Kotlin 侧
  /// `PartnerComposerWindow.onExpandFull` 已经带着 `draft` 发出，
  /// Dart 侧此前没有对应分支——那个方法名只在协议常量里出现过一次，
  /// 结果就是用户点「展开完整对话」什么都不发生（按钮是活的、链路是断的）。
  Stream<ExpandFullRequest> get expandFullRequests =>
      _expandFullRequests.stream;

  /// 轻量层**展开完成**（Kotlin 侧窗口 show 成功后发出）。
  ///
  /// ## 为什么是 [MethodChannelPresentBridge] 自己的只读流，不进接口
  ///
  /// 与 `queryDoNotDisturb` 同一条裁定：**新方向另开小接口，不动
  /// [PresentBridgeWriter]**。那条是下行写接口，加一个成员会波及它的全部
  /// 实现（含只转发呈现下行的装饰器与各处测试替身）；而本流是纯上行读取口，
  /// 只有真正持有桥接实例的装配点才需要它。
  ///
  /// ## 这条流此前为什么是零消费点
  ///
  /// Kotlin 侧 `PresentBridge.onComposerExpanded` 一直在发
  /// （`PartnerHostService.expandComposer` 在窗口 show 成功之后调它），
  /// 而 Dart 侧 switch 里连 case 都没有——事件到达即被丢弃。
  ///
  /// ## 它承载的唯一职责：冷启回填的触发信号
  ///
  /// 判据①（契约 `04` §4.7.9）是「杀进程后重新唤起轻量层，历史气泡仍在」。
  /// 冷启后原生消息区为空，只有在「被展开」这一刻主动下发历史才对；
  /// 提交后补发会在用户还没说话时留一张空界面。
  ///
  /// **不带载荷**：Kotlin 侧的 `{at, surface}` 只是诊断信息，回填内容一律
  /// 由 Dart 侧从会话窗口推导——把来源信息带进来只会诱使消费方另做判断。
  Stream<void> get composerExpands => _composerExpands.stream;

  /// 「轻量层当前是否已被展开」——[composerExpands] 的持久化事实面。
  ///
  /// 与 [desiredVisible] 同一条裁定：桥接自己持有最近一次上行说过的事实，
  /// 让**后到的订阅者**也能看到它，而不是只能等下一次事件。
  ///
  /// 消费者必须在订阅之后再读一次本字段并补一次动作（`main.dart` 的
  /// `_wireLightweightLinks` 就是这么写的）：补发走的是微任务，单靠它
  /// 在「冷启 + 立刻回填」的时序里会多绕一帧。
  bool get composerExpanded => _composerExpanded;

  /// 展开代际的只读面，给 `wireComposerExpandTrigger` 去重用。
  int get composerExpandEpoch => _composerExpandEpoch;

  /// 新订阅者到达时，若「已展开」仍然成立就补发一次。
  ///
  /// **为什么用微任务而不是同步 `add`**：广播流的 `onListen` 回调触发时，
  /// 刚订阅的那个 `listen` 还没完成注册，同步 `add` 的事件投不到它手里。
  /// 延后一个微任务既避开这个窗口，也保证「先补发、后收实时事件」的顺序。
  void _replayComposerExpandedIfNeeded() {
    if (!_composerExpanded) return;
    scheduleMicrotask(() {
      if (_composerExpanded && !_composerExpands.isClosed) {
        _composerExpands.add(null);
      }
    });
  }

  /// 应用一张快照。
  ///
  /// **失败不抛**：Kotlin 侧服务没起来时返回 `service-not-running`，
  /// 那是正常状态（用户可能刚杀过进程），不是异常。
  @override
  Future<SnapshotAppliedReport> apply(PresentSnapshotPayload payload) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        PresentBridgeProtocol.applySnapshot,
        <String, Object?>{'payload': payload.toJson()},
      );
      final SnapshotAppliedReport? report = SnapshotAppliedReport.tryParse(raw);
      if (report != null) return report;
      return SnapshotAppliedReport(
        generation: payload.snapshot.generation,
        applied: false,
        rejectedReason: 'bad-report-shape',
      );
    } on PlatformException catch (error) {
      return SnapshotAppliedReport(
        generation: payload.snapshot.generation,
        applied: false,
        rejectedReason: 'platform:${error.code}',
      );
    } on MissingPluginException {
      // 通道没注册（例如单测环境或旧包）。**不当作崩溃**。
      return SnapshotAppliedReport(
        generation: payload.snapshot.generation,
        applied: false,
        rejectedReason: 'missing-plugin',
      );
    }
  }

  /// 最近一次「期望浮层可见」的取值。
  ///
  /// ## 为什么需要它
  ///
  /// 触达选面（`OutreachArbiter.routeFor`）的第一优先级是「浮层在场且可交互」，
  /// 而那个事实来自 `ArbitrationContext.overlayShown`。修前 `collect` 恒传
  /// `OutreachRoundInputs.idle`（`overlayShown` 默认 false），于是**气泡面
  /// 永远选不中**——设备实测里触达恒走通知面，而通知信道未接，
  /// 结果恒 `undelivered`。
  ///
  /// 这个 getter 让调用方能读到「我们请系统显示过没有」。
  /// **它是期望态不是实际态**：系统可能拒绝（`SYSTEM_ALERT_WINDOW` 未授予时
  /// 实测 `appops` 是 `ignore`），那种情况下气泡真的发不出去——
  /// 所以 `appendBubble` 的失败路径仍会如实返回 `undelivered`，
  /// 这里不假装可见。
  bool get desiredVisible => _desiredVisible;

  /// **初始 true**，与 Kotlin 侧的「服务在 ⇒ 伙伴在」对齐。
  ///
  /// Kotlin `PartnerHostService.ensureOverlay()` 在服务起来时直接
  /// `window.show()`，**不经过 Dart 的 `setDesiredVisible`**。所以
  /// Dart 侧如果从 false 起算，会与真实窗口状态不一致——设备实测抓到过：
  /// 浮层明明在桌面上显示着（截图可见），而触达选面读到的 `overlayShown`
  /// 是 false，于是气泡面永远选不中、恒走通知面、恒 `undelivered`。
  ///
  /// 用 true 起算的代价：系统真的拒绝浮层（`SYSTEM_ALERT_WINDOW` 未授予）时，
  /// 选面会选中气泡、然后 `appendBubble` 失败并如实返回 `undelivered` +
  /// 稳定 reason。**不假装成功**——失败路径本来就是这么设计的。
  bool _desiredVisible = true;

  @override
  Future<void> setDesiredVisible(bool visible) async {
    _desiredVisible = visible;
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.setDesiredVisible,
        <String, Object?>{'visible': visible},
      );
    } on PlatformException {
      // 设置可见性失败不该中断会话——下一次 apply 会带上新的 desired。
    } on MissingPluginException {
      // 同上。
    }
  }

  @override
  Future<void> expandLightweight() async {
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.expandLightweight,
      );
    } on PlatformException {
      // 展开失败由调用方按 §7.3.6 分支 1 回落。
    } on MissingPluginException {
      // 同上。
    }
  }

  @override
  Future<void> appendPartnerBubble(
    String text, {
    List<String> emotions = const <String>[],
  }) async {
    // **必须看返回值**：`invokeMethod<void>` 会把原生侧的
    // `{ok: false, code: ...}` 直接丢掉，于是上层以为「投出去了」。
    //
    // 设备实测的后果：浮层没有文字视图时原生返回 `ok=false`，
    // 这里却当成功，`outreach_effects` 记下 `shown_surface=overlay-bubble`
    // 而屏上空白——回执说谎，还占用了静默窗口。
    try {
      final Map<String, Object?>? reply = await _channel
          .invokeMapMethod<String, Object?>(
            PresentBridgeProtocol.appendPartnerBubble,
            <String, Object?>{
              'text': text,
              if (emotions.isNotEmpty) 'emotions': emotions,
            },
          );
      if (reply != null && reply['ok'] != true) {
        // 抛给上层（`BubbleWriteCodes.failed`），让它如实记 `undelivered`。
        final Object? code = reply['code'];
        throw PlatformException(
          code: code is String ? code : 'append-failed',
          message: 'appendPartnerBubble 未真正显示',
        );
      }
    } on MissingPluginException {
      // 原生未就绪：不阻断，完整页里仍能看到这句话。
      // 这里**不抛**：旧包没有这个方法，抛会让每次回话都报错。
    }
  }

  @override
  Future<void> showEnhancedBubble(EnhancedBubblePayload payload) async {
    try {
      final Map<String, Object?>? reply = await _channel
          .invokeMapMethod<String, Object?>(
            PresentBridgeProtocol.showEnhancedBubble,
            payload.toJson(),
          );
      if (reply != null && reply['ok'] != true) {
        final Object? code = reply['code'];
        throw PlatformException(
          code: code is String ? code : 'bubble-failed',
          message: 'showEnhancedBubble 未真正显示',
        );
      }
    } on MissingPluginException {
      // 旧包兼容回退到普通气泡口。
      await appendPartnerBubble(payload.text, emotions: payload.emotions);
    }
  }

  @override
  Future<void> dismissOverlayBubble() async {
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.dismissOverlayBubble,
      );
    } on PlatformException {
      // 窗口未展示时不阻断。
    } on MissingPluginException {
      // 单测环境。
    }
  }

  @override
  Future<void> composerStreamDelta(
    String text, {
    List<String> emotions = const <String>[],
  }) async {
    await _pushComposerStream(
      PresentBridgeProtocol.composerStreamDelta,
      text,
      emotions,
    );
  }

  @override
  Future<bool> composerStreamFinish(
    String text, {
    List<String> emotions = const <String>[],
  }) => _pushComposerStream(
    PresentBridgeProtocol.composerStreamFinish,
    text,
    emotions,
  );

  /// 两条流式方法共用的下行（见 [ComposerStreamSink] 的语义边界）。
  ///
  /// **失败一律吞掉**，与 [appendPartnerBubble] 的如实上报刻意相反：流式行
  /// 只是过程中的可视化——轻量层被关、旧包没有这两个方法
  /// （`MissingPluginException`）都不该把一次正常对话变成异常，真正的内容
  /// 由定稿 / 整条气泡保证送达。
  ///
  /// 返回 `true` 表示原生回了 `{ok: true}`（真的改到了消息区）；其余一切
  /// 情形返回 `false`，由定稿那一路决定要不要再补整条气泡。
  Future<bool> _pushComposerStream(
    String method,
    String text,
    List<String> emotions,
  ) async {
    try {
      final Map<String, Object?>? reply = await _channel
          .invokeMapMethod<String, Object?>(method, <String, Object?>{
            'text': text,
            if (emotions.isNotEmpty) 'emotions': emotions,
          });
      return reply != null && reply['ok'] == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 整体替换轻量层消息区（契约 `04` §4.7.9 判据①）。
  ///
  /// **失败一律吞掉，与 [appendPartnerBubble] 不同**：那条要如实回
  /// `undelivered`（触达回执不能说谎），这条只是「界面上少了几条历史」——
  /// 用户下次展开完整对话仍能看到，而抛错会让每次冷启都冒一条异常。
  ///
  /// **载荷里 `messages` 恒存在**：空列表发的是空数组。省略字段会让
  /// Kotlin 侧无法区分「要清空」与「坏载荷」，而清空是有语义的操作。
  ///
  /// ## 返回 `bool`：原生侧到底改没改消息区
  ///
  /// 修前用的是 `invokeMethod<void>`，Kotlin 回的
  /// `{ok:false, code:'no-surface'/'bad-payload'}` 被直接丢掉，
  /// 于是 `main.dart` 照常打「轻量层历史回填 messages=N」——
  /// 那条日志无法证伪。判据①（`04` §4.7.9）要的是「日志说回填了」
  /// 与「屏上真有气泡」同源，返回值就是同源的那一环。
  ///
  /// **三种 false**：
  /// - `ok != true` / 返回值不是 `Map`（含 `null`）：原生拒绝或旧包；
  /// - `PlatformException`：通道抛错；
  /// - `MissingPluginException`：通道没注册（单测环境 / 旧包）。
  ///
  /// **不抛**：轻量层可能已经关闭，那时「历史没回填」是正常结果，
  /// 抛出去会把一次纯界面补偿升级成展开失败。
  @override
  Future<bool> restoreComposerMessages(
    List<ComposerRestoreMessage> messages,
  ) async {
    try {
      final Object? reply = await _channel.invokeMethod<Object?>(
        PresentBridgeProtocol.restoreComposerMessages,
        <String, Object?>{
          'messages': <Object?>[for (final m in messages) m.toJson()],
        },
      );
      if (reply is Map) return reply['ok'] == true;
      // `null` / 非 Map：原生侧没有按协议回执（旧包），按未替换处理。
      return false;
    } on PlatformException {
      // 轻量层不在 / 原生拒绝：不阻断，历史仍在 Dart 侧的真源里。
      return false;
    } on MissingPluginException {
      // 旧包没有这个方法：同上，不抛。
      return false;
    }
  }

  @override
  Future<void> setComposerBusy(bool busy) async {
    // 一个布尔量说不出「在干什么」，所以这里只给最中性的一档：起跑时的
    // 「想一下」，或干脆不写。修前写死「正在思考…」有两个问题：一是套话，
    // 二是它会把真实动作词（比如模型自己说的「查考勤」）盖掉——状态位只该
    // 由知道细节的那条通道写（契约 08 §8.4.4）。
    await setComposerPhaseStatus(busy ? kStatusConnectingPhrase : null);
  }

  /// 同步轻量层实时执行阶段状态文案，不阻塞用户输入。
  Future<void> setComposerPhaseStatus(String? statusText) async {
    final String trimmed = statusText?.trim() ?? '';
    final bool busy = trimmed.isNotEmpty;
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.setComposerBusy,
        <String, Object?>{
          'busy': busy,
          if (busy) 'statusText': trimmed,
        },
      );
    } on PlatformException {
      // 同上：轻量层不在时不报错。
    } on MissingPluginException {
      // 同上。
    }
  }

  @override
  Future<void> collapseLightweight() async {
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.collapseLightweight,
      );
    } on PlatformException {
      // 收起失败由窗口事件对账发现（`isShownButNotDesired`）。
    } on MissingPluginException {
      // 同上。
    }
  }

  /// 通知原生关闭透明外部快聊 Activity（V1.6-W1 路线 B）。
  Future<void> closeQuickChat() async {
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.closeQuickChat,
      );
    } on PlatformException {
      // 单测环境或宿主已退出时静默兜底。
    } on MissingPluginException {
      // 同上。
    }
  }

  /// 从外部透明快聊升格回完整对话页（携带当前草稿）。
  Future<void> expandQuickChatToFull({String draft = ''}) async {
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.expandQuickChatToFull,
        <String, Object?>{'draft': draft},
      );
    } on PlatformException {
      // 失败不阻断应用内已切换好的导航状态。
    } on MissingPluginException {
      // 同上。
    }
  }

  /// 查询系统勿扰模式（`08` §8.10.2 闸门 2 第二个来源）。
  ///
  /// ## 为什么是 `MethodChannelPresentBridge` 自己的方法，不进接口
  ///
  /// `PresentBridgeWriter` 有两个实现：本类与
  /// `presence_coordinator.dart` 的 `_ActionPoolWriter`（纯装饰器）。
  /// 把查询塞进接口会强制那个装饰器也转发一遍——它只转发呈现下行，
  /// 与「读一个系统设置」无关；同时会波及全部测试替身。
  /// 与 `ExtraAnimationSink` / `OutreachNotificationSink` 同一条裁定：
  /// **新方向另开小接口，不动 `PresentBridgeWriter`**。
  ///
  /// ## 为什么委托给 [ChannelDoNotDisturbSink]
  ///
  /// 那已经是这条通道方法的**唯一实现**（`bridge_protocol.dart`）。
  /// 本方法再写一遍 `invokeMethod` 就是第二份——两份必然漂移，
  /// 而漂移的方向通常是「一处改成 unknown、另一处还是 all」，
  /// 恰好是契约纪律 2 最怕的那种错。
  ///
  /// 本方法存在的价值：给**手里已有桥接实例**的调用方一个直接入口
  /// （不必自己 new 一个 sink）。
  ///
  /// ## 返回 `bool?`：`null` = 未知
  ///
  /// 契约纪律 2：读不到时必须如实降级为「未知」而不是「未启用」。
  Future<bool?> queryDoNotDisturb() =>
      const ChannelDoNotDisturbSink().query();

  /// 延后以物理排程结果响应原生卡，不把“已收到请求”当作延期成功。
  Future<bool> Function(WakeActionReport, String, String?)? onTaskSnooze;

  Future<Object?> _onPlatformCall(MethodCall call) async {
    switch (call.method) {
      case PresentBridgeProtocol.onWindowEvent:
        final WindowEventReport? report = WindowEventReport.tryParse(
          call.arguments,
        );
        if (report != null && !_windowEvents.isClosed) {
          _windowEvents.add(report);
        }
      case PresentBridgeProtocol.onComposerSubmit:
        final ComposerSubmitReport? report = ComposerSubmitReport.tryParse(
          call.arguments,
        );
        if (report != null) {
          // 先在用户气泡上吸收标记，再把**原始 report**交给模型与落库。
          // 编码/下发替换在前、入流在后：替换载荷带原文用于原位定位，
          // 即使轻量层已关也不能影响下游会话链路。
          final LoadedPack? pack = _packProvider?.call();
          final InlineEmotionEncoding enc =
              InlineEmotionEncoder.encode(report.text, pack: pack);
          if (enc.text != report.text) {
            unawaited(_pushUserEcho(report.text, enc));
            _logUserEchoDiagnosticOnce(enc);
          }
          if (!_composerSubmits.isClosed) {
            _composerSubmits.add(report);
          }
        }
      case 'onOverlayTapped':
        if (!_overlayTaps.isClosed) _overlayTaps.add(null);
      case 'onOverlayLongPressed':
        // 长按打开运行状态面板（S1）。面板本体归 06 后续批次。
        break;
      case 'onOverlayMoved':
        // 位置变化只是本地物理行为，不改人格状态（§7.5.7）。
        break;
      case PresentBridgeProtocol.onSnapshotApplied:
        // 应用回报已经由 apply() 的返回值拿到；这里的推送是冗余通道。
        break;
      case PresentBridgeProtocol.onComposerExpanded:
        // **这个分支此前不存在**：Kotlin 侧 `onComposerExpanded` 一直在发
        // （窗口 show 成功之后），Dart 侧静默丢弃。轻量层冷启后消息区是空的，
        // 回填只能挂在这一刻——见 [composerExpands] 的 KDoc。
        //
        // **先置位再发事件**（BLK-1）：置位让「订阅晚于事件」的消费者能靠
        // [composerExpanded] 补回这次展开；顺序反了会留下「事件已发、状态还没真」
        // 的一瞬。
        _composerExpanded = true;
        _composerExpandEpoch += 1;
        if (!_composerExpands.isClosed) _composerExpands.add(null);
      case PresentBridgeProtocol.onRequestExpandFull:
        // **这个分支此前不存在**：Kotlin 的 `onExpandFull`/`onOpenPending`
        // 都会发这个方法名，而 Dart 的 switch 没有它——用户点「展开完整对话」
        // 的观感是「按钮没反应」。协议常量与 Kotlin 侧都在，唯独接收端缺。
        final ExpandFullRequest? request = ExpandFullRequest.tryParse(
          call.arguments,
        );
        if (request != null && !_expandFullRequests.isClosed) {
          _expandFullRequests.add(request);
        }
      // ---- 闭集登记，暂无消费者；新增消费者时在此接线 ----
      //
      // 下面四个方法名 Kotlin 侧都真的会发（`PresentBridge.onComposerClosed` /
      // `onComposerDraftChanged` / `onNavigationRejected` / `onWakeActionRequest`），
      // 而修前 Dart 的 switch 里一个 case 都没有——事件到达即落进 default
      // 被静默丢弃。**本轮只登记不接线**：显式 case 的价值是让「Kotlin 发了、
      // Dart 没接」这件事在代码里留下痕迹，而不是继续消失在 default 里。
      //
      // 载荷里有正文（草稿文本 / 唤醒卡 payload），**一律不记正文**
      // （`09` 证据纪律），只记方法名与量级。
      case PresentBridgeProtocol.onComposerClosed:
        // **登记组里唯一带状态的成员**：收起（Kotlin 的 `onClosed` 回调 /
        // `PartnerHostService` 的摘窗路径）必须让 [composerExpanded] 复位，
        // 否则「关掉浮层再打开」会把一次过期的展开事实当成当前事实。
        // 本方法不带正文，日志照 09 纪律只记方法名。
        _composerExpanded = false;
        AppLogger.instance.d(
          '上行未接线 method=${call.method}',
          tag: LogTag.ipc,
        );
      case PresentBridgeProtocol.onOpenQuickChat:
        final Object? args = call.arguments;
        final bool external = args is Map && args['external'] == true;
        if (_openQuickChatRequests.hasListener &&
            !_openQuickChatRequests.isClosed) {
          _pendingOpenQuickChatExternal = null;
          _openQuickChatRequests.add(external);
        } else {
          _pendingOpenQuickChatExternal = external;
        }
      case PresentBridgeProtocol.onQuickChatClosed:
        _pendingOpenQuickChatExternal = null;
        if (!_quickChatClosedEvents.isClosed) {
          _quickChatClosedEvents.add(null);
        }
      case PresentBridgeProtocol.onBubbleInteraction:
        final BubbleInteractionReport? interaction =
            BubbleInteractionReport.tryParse(call.arguments);
        if (interaction == null) {
          AppLogger.instance.d(
            '气泡交互载荷不可解析 method=${call.method}',
            tag: LogTag.ipc,
          );
        } else if (!_bubbleInteractions.isClosed) {
          _bubbleInteractions.add(interaction);
        }
      case PresentBridgeProtocol.onWakeActionRequest:
        // **这条不再「未接线」**（W3-3 第 4 条）：锁屏卡的动作必须真的有人接，
        // 否则例行任务的「到点该跑」在整条链上没有触发源。
        //
        // 载荷里有用户打的字（`reply_text`），**一律不记正文**（`09` 证据纪律）：
        // 解析失败也只记方法名，不记原始载荷。
        final WakeActionReport? wakeAction = WakeActionReport.tryParse(
          call.arguments,
        );
        if (wakeAction == null) {
          AppLogger.instance.d(
            '锁屏动作载荷不可解析 method=${call.method}',
            tag: LogTag.ipc,
          );
        } else if (!_wakeActions.isClosed) {
          if (wakeAction.action == 'snooze' &&
              !wakeAction.occurrenceId.startsWith('routine:') &&
              !wakeAction.occurrenceId.startsWith('wake:')) {
            final Object? args = call.arguments;
            final Object? title = args is Map ? args['previewTitle'] : null;
            final handler = onTaskSnooze;
            if (handler == null) return false;
            final Object? limit = args is Map ? args['privacyTier'] : null;
            return handler(
              wakeAction,
              title is String ? title : '',
              limit == null || limit == 'full'
                  ? null
                  : limit == 'summary' ? 'summary' : 'hidden',
            );
          }
          _wakeActions.add(wakeAction);
        }
      case PresentBridgeProtocol.onComposerDraftChanged:
      case PresentBridgeProtocol.onNavRequestRejected:
        AppLogger.instance.d(
          '上行未接线 method=${call.method}',
          tag: LogTag.ipc,
        );
    }
    return null;
  }

  /// 把编码结果推给原生，按原文原位替换用户气泡。
  ///
  /// 失败一律吞掉：与 [restoreComposerMessages] 同理，轻量层可能已经关闭，
  /// 那时「屏幕上的字面标记没换成图」是正常降级，不该升级成提交失败。
  Future<void> _pushUserEcho(
    String raw,
    InlineEmotionEncoding enc,
  ) async {
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.replaceComposerUserEcho,
        <String, Object?>{
          'raw': raw,
          'text': enc.text,
          'emotions': enc.emotions,
        },
      );
    } on PlatformException {
      // 原生拒绝 / 旧包：不阻断提交。
    } on MissingPluginException {
      // 通道没注册：同上，不抛。
    }
  }

  /// D174：进程内只记一次，ids 为标记 id（非正文），其后均为计数。
  void _logUserEchoDiagnosticOnce(InlineEmotionEncoding enc) {
    if (_userEchoDiagnosticLogged) return;
    _userEchoDiagnosticLogged = true;
    // 只写 id 与计数：正文可能在气泡里，日志抄正文等于外泄用户输入。
    final String joined = enc.markerIds.join(',');
    AppLogger.instance.i(
      '用户气泡编码 ids=[$joined] '
      'glyphs=${enc.emotions.length} '
      'labels=${enc.textFallbackIds.length} '
      'dropped=${enc.droppedIds.length} '
      'rawKept=${enc.rawKeptIds.length} user=true',
      tag: LogTag.ipc,
    );
  }

  Future<void> dispose() async {
    await _windowEvents.close();
    await _composerSubmits.close();
    onTaskSnooze = null;
    await _wakeActions.close();
    await _overlayTaps.close();
    await _expandFullRequests.close();
    await _composerExpands.close();
    await _openQuickChatRequests.close();
    await _quickChatClosedEvents.close();
    await _bubbleInteractions.close();
  }
}
