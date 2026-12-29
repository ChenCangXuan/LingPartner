/// 对话页的三条旁路：写链、资源包、在场协调（P3 笔 6）。
///
/// **为什么单独一层**：这三件事都不参与消息流——写链管提案卡落库，资源包管
/// 形象资源，在场协调管首帧交接与开场招呼。它们留在控制器里，控制器就会
/// 因为「卡怎么确认」这种与对话无关的改动而重跑整页状态回归。
///
/// 本文件不构造 Widget、不碰 BuildContext、不碰 setState；需要的页面能力
/// 一律以闭包传入。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File;

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter/scheduler.dart'
    show SchedulerBinding, AppLifecycleState;
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart' show FocusNode, TextEditingController, TextSelection, WidgetsBinding;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../business/record_domain_executor.dart';
import '../../business/task_domain_executor.dart';
import '../../core/logging/app_logger.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/partner/emotion_marker.dart' show PartnerEmotionMarker;
import '../../core/partner/pack_manifest.dart';
import '../../data/partner_data_layer.dart';
import '../../present/bridge_protocol.dart' show ChannelConfirmSummarySink;
import '../../present/lightweight_summary_text.dart';
import '../../present/pack_loader.dart';
import '../../present/pack_paths.dart'
    show kPlaceholderPackRoot, externalPackRootIfPresent;
import '../../present/presence_coordinator.dart';
import '../../router/status_tag.dart' show stripStatusBlocks;
import '../../widgets/common/quote_aware_text_editing_controller.dart' show QuoteAwareTextEditingController;
import '../../writechain/engine_ledger.dart';
import '../../writechain/proposal_store.dart';
import '../../writechain/write_chain.dart';
import '../partner_write_flow.dart';
import 'partner_chat_runner_bridge.dart' show PartnerChatServices;
import 'partner_chat_view_models.dart';
import '../../present/short_event_bus.dart';
import '../../present/short_event_publisher.dart' show ShortEvent;

/// Insert a readable quote without coupling the text model to the conversation controller.
void insertPartnerChatQuote(
  TextEditingController? controller, FocusNode? draftFocus, String text,
) {
  if (controller == null) return;
  final String cleaned = PartnerEmotionMarker.stripInvisiblePlaceholders(
    stripStatusBlocks(text),
  ).trim();
  if (cleaned.isEmpty) return;
  if (controller is QuoteAwareTextEditingController) {
    controller.insertQuote(cleaned);
  } else {
    final String quoted = cleaned.split('\n').map((String l) => '> $l').join('\n');
    final String body = controller.text.trimRight();
    controller.text = body.isEmpty ? '$quoted\n\n' : '$body\n$quoted\n\n';
    controller.selection = TextSelection.collapsed(offset: controller.text.length);
  }
  draftFocus?.requestFocus();
}

/// 写链旁路：提案卡、确认、取消、待确认摘要、轻量层重投影。
class PartnerChatWriteFlow {
  PartnerChatWriteFlow({
    required this.services,
    required this.sessionId,
    required this.attached,
    required this.ownerPersonaKey,
    required this.messages,
    required this.setMessages,
    required this.sending,
    required this.onScrollToBottom,
  });

  final PartnerChatServices services;

  /// 当前会话 id（写链按会话建）。
  final String Function() sessionId;

  /// 页面是否还挂着（确认 / 取消回来时要再判一次）。
  final bool Function() attached;

  /// 当前伙伴身份（写链归属与过期判定都要它）。
  final String Function() ownerPersonaKey;

  /// 页面还在、且仍停在发起时那个会话与伙伴上。
  ///
  /// 只查 attached 不够：确认与读卡都要 await，期间切走会把旧结果画进新会话。
  bool stillOnOwner(String ownerSession, String ownerPersona) =>
      attached() &&
      sessionId() == ownerSession &&
      ownerPersonaKey() == ownerPersona;

  /// 屏上消息（换卡与重投影都基于它）。
  final List<PartnerMessage> Function() messages;

  /// 把新消息列表写回屏上。
  final void Function(List<PartnerMessage> next) setMessages;

  /// 当前是否有一轮在跑（在跑时轻量层重投影让位）。
  final bool Function() sending;

  /// 让列表滚到底。
  final VoidCallback onScrollToBottom;

  PartnerWriteFlow? _writeFlow;
  String? _workspaceRoot;
  bool _syncingOverlayTurn = false;

  /// 写链落库的沙箱根（确认卡片时传给确认动作）。
  String? get workspaceRoot => _workspaceRoot;

  /// 切会话 / 换伙伴时丢掉写链（下次按新会话重建）。
  void resetForSessionSwitch() {
    _writeFlow = null;
  }

  /// 确认一张提案卡。
  Future<void> confirmCard(String planId) async {
    final String ownerSession = sessionId();
    final String ownerPersona = ownerPersonaKey();
    final PartnerWriteFlow? flow = await ensureWriteFlow();
    if (flow == null) return;
    if (!stillOnOwner(ownerSession, ownerPersona)) return;
    replaceCard(
      planId,
      (ConfirmCardState card) =>
          card.copyWith(phase: ConfirmCardPhase.confirming),
    );
    final ConfirmCardState next =
        await flow.confirm(planId, jailRoot: _workspaceRoot);
    if (!stillOnOwner(ownerSession, ownerPersona)) return;
    replaceCard(planId, (ConfirmCardState _) => next);
    unawaited(syncOverlayConfirmSummary());
    if (next.results.isEmpty) onScrollToBottom();
  }

  /// 取消一张提案卡。
  Future<void> cancelCard(String planId) async {
    final String ownerSession = sessionId();
    final String ownerPersona = ownerPersonaKey();
    final PartnerWriteFlow? flow = await ensureWriteFlow();
    if (flow == null) return;
    if (!stillOnOwner(ownerSession, ownerPersona)) return;
    final ConfirmCardState next = await flow.cancel(planId);
    if (!stillOnOwner(ownerSession, ownerPersona)) return;
    replaceCard(planId, (ConfirmCardState _) => next);
    unawaited(syncOverlayConfirmSummary());
  }

  /// 就地换掉某张卡（单卡字段与 cards 列表两种承载都照顾到）。
  void replaceCard(
    String planId,
    ConfirmCardState Function(ConfirmCardState current) update,
  ) {
    final List<PartnerMessage> current = messages();
    final List<PartnerMessage> next = List<PartnerMessage>.of(current);
    for (int i = next.length - 1; i >= 0; i -= 1) {
      final PartnerMessage message = next[i];
      final ConfirmCardState? single = message.card;
      if (single != null && single.planId == planId) {
        next[i] = PartnerMessage(
          text: message.text,
          fromPartner: message.fromPartner,
          emotionId: message.emotionId,
          card: update(single),
          cards: message.cards,
          segments: message.segments,
          packVersion: message.packVersion,
          worklineIds: message.worklineIds,
          attachments: message.attachments,
          kind: message.kind,
          createdAt: message.createdAt,
          contextAnchor: message.contextAnchor,
          results: message.results,
          seq: message.seq,
        );
        setMessages(next);
        return;
      }
      final int index =
          message.cards.indexWhere((ConfirmCardState c) => c.planId == planId);
      if (index < 0) continue;
      final List<ConfirmCardState> nextCards =
          List<ConfirmCardState>.of(message.cards);
      nextCards[index] = update(nextCards[index]);
      next[i] = PartnerMessage(
        text: message.text,
        fromPartner: message.fromPartner,
        emotionId: message.emotionId,
        card: message.card,
        cards: nextCards,
        segments: message.segments,
        packVersion: message.packVersion,
        worklineIds: message.worklineIds,
        attachments: message.attachments,
        kind: message.kind,
        createdAt: message.createdAt,
        contextAnchor: message.contextAnchor,
        results: message.results,
        seq: message.seq,
      );
      setMessages(next);
      return;
    }
  }

  /// 把待确认摘要推给轻量层（收起 / 更新两种）。
  Future<void> syncOverlayConfirmSummary() async {
    final List<ConfirmCardState> pending = <ConfirmCardState>[
      for (final PartnerMessage message in messages())
        for (final ConfirmCardState card in message.effectiveCards)
          if (card.phase == ConfirmCardPhase.pending ||
              card.phase == ConfirmCardPhase.confirming)
            card,
    ];
    if (pending.isEmpty) {
      await const ChannelConfirmSummarySink().hideConfirmSummary();
      return;
    }
    final String first = LightweightSummaryText.of(pending.first.summary);
    final String summary = pending.length > 1
        ? '$first（共 ${pending.length} 项待确认）'
        : first;
    await const ChannelConfirmSummarySink().showConfirmSummary(summary);
  }

  /// 按 planId 批量载入卡片（找不到的跳过）。
  Future<List<ConfirmCardState>> loadCardsForProposals(
    List<String> planIds,
  ) async {
    if (planIds.isEmpty) return const <ConfirmCardState>[];
    final String ownerSession = sessionId();
    final String ownerPersona = ownerPersonaKey();
    final PartnerWriteFlow? flow = await ensureWriteFlow();
    if (flow == null) return const <ConfirmCardState>[];
    if (!stillOnOwner(ownerSession, ownerPersona)) {
      return const <ConfirmCardState>[];
    }
    final List<ConfirmCardState> cards = <ConfirmCardState>[];
    for (final String id in planIds) {
      final ConfirmCardState? card = await flow.loadCard(id);
      if (card != null) cards.add(card);
    }
    // 读卡期间又切走了：这批卡属于旧会话，别交给新会话上屏。
    if (!stillOnOwner(ownerSession, ownerPersona)) {
      return const <ConfirmCardState>[];
    }
    return cards;
  }

  /// 懒建写链（提案卡、确认、取消都靠它）。
  ///
  /// **身份在 await 之前取**：拿目录要等，期间用户可能已经切走。等回来再读
  /// 身份，建出来的写链会挂在新会话名下，旧提案的确认就会打到新目标上。
  Future<PartnerWriteFlow?> ensureWriteFlow() async {
    final PartnerWriteFlow? existing = _writeFlow;
    if (existing != null) return existing;
    final PartnerDataLayer? layer = services.dataLayer;
    if (layer == null) return null;
    final String ownerSession = sessionId();
    final String ownerPersona = ownerPersonaKey();
    final ProposalStore store = ProposalStore(db: layer.partnerDatabase);
    final WriteChain chain = WriteChain(
      store: store,
      stepSpecReader: PlanStepSpecReader(store),
      engineLedger: EngineActionLedger(db: layer.partnerDatabase),
    );
    _workspaceRoot = p.join(
      (await getApplicationDocumentsDirectory()).path,
      'workspace',
    );
    // 等目录期间用户切走了：这条写链属于旧目标，不建、不缓存。
    if (!stillOnOwner(ownerSession, ownerPersona)) return null;
    final PartnerWriteFlow flow = PartnerWriteFlow(
      store: store,
      chain: chain,
      domains: <String, DomainExecutor>{
        TaskDomainExecutor.domainKey:
            TaskDomainExecutor(database: layer.taskDatabase),
        RecordDomainExecutor.domainKey:
            RecordDomainExecutor(database: layer.recordsDatabase),
      },
      personaKey: ownerPersona,
      sessionId: ownerSession,
    );
    _writeFlow = flow;
    return flow;
  }

  /// 轻量层跑完一轮后的重投影：屏上活卡优先。
  void applyOverlayReprojection(List<PartnerMessage> rebuilt) {
    if (_syncingOverlayTurn) return;
    if (sending()) return;
    _syncingOverlayTurn = true;
    try {
      final Map<String, ConfirmCardState> liveCards =
          <String, ConfirmCardState>{
        for (final PartnerMessage message in messages())
          for (final ConfirmCardState card in message.effectiveCards)
            card.planId: card,
      };
      final List<PartnerMessage> synced = <PartnerMessage>[
        for (final PartnerMessage message in rebuilt)
          if (message.effectiveCards.isEmpty)
            message
          else
            PartnerMessage(
              text: message.text,
              fromPartner: message.fromPartner,
              emotionId: message.emotionId,
              card: message.card == null
                  ? null
                  : preferLiveCard(message.card!, liveCards),
              cards: <ConfirmCardState>[
                for (final ConfirmCardState card in message.cards)
                  preferLiveCard(card, liveCards),
              ],
              segments: message.segments,
              packVersion: message.packVersion,
              worklineIds: message.worklineIds,
              attachments: message.attachments,
              kind: message.kind,
              createdAt: message.createdAt,
              contextAnchor: message.contextAnchor,
              results: message.results,
              seq: message.seq,
            ),
      ];
      setMessages(synced);
      unawaited(syncOverlayConfirmSummary());
    } finally {
      _syncingOverlayTurn = false;
    }
  }

  /// 屏上那张卡比库里的新时用屏上的。
  static ConfirmCardState preferLiveCard(
    ConfirmCardState loaded,
    Map<String, ConfirmCardState> liveCards,
  ) {
    final ConfirmCardState? live = liveCards[loaded.planId];
    if (live == null) return loaded;
    if (live.phase == ConfirmCardPhase.confirming ||
        (live.phase == loaded.phase && live.receipt != null)) {
      return live;
    }
    return loaded;
  }
}

/// 资源包旁路：读清单、必要时换已加载资源、把结果交回控制器。
///
/// **为什么单独一层**：资源包读取涉及文件系统、内置资源与外部目录三处来源，
/// 与消息流毫无关系；放在控制器里会让「读包失败」和「说话失败」共用一条
/// 错误路径。
class PartnerChatPackLoader {
  PartnerChatPackLoader({
    required this.services,
    Future<Directory> Function()? resolveSupportDirectory,
  }) : _resolveSupportDirectory =
           resolveSupportDirectory ?? getApplicationSupportDirectory;

  final PartnerChatServices services;
  final Future<Directory> Function() _resolveSupportDirectory;

  String? _lastActivePackId;
  int _loadGeneration = 0;
  LoadedPack? _lastCoordinatorPack;

  void seedSelection(String? selected) => _lastActivePackId = selected;
  void invalidateCurrentLoad() => _loadGeneration++;

  bool selectArtwork(String? selected, {required bool force}) {
    if (!force && selected == _lastActivePackId) return false;
    _lastActivePackId = selected;
    return true;
  }

  (LoadedPack?, bool) coordinatorArtwork(LoadedPack? available, String? selected) {
    final next = available?.manifest.packId == selected ? available : null;
    final changed = !identical(_lastCoordinatorPack, next);
    _lastCoordinatorPack = next;
    return (next, changed);
  }

  Future<void> loadForCurrentOwner({
    required bool Function() attached,
    required String Function() owner,
    required String? Function() selected,
    required LoadedPack? Function() current,
    required bool syncCoordinator,
    required void Function(PartnerPackManifest, LoadedPack) onLoaded,
  }) async {
    if (!attached()) return;
    final generation = ++_loadGeneration;
    final persona = owner();
    final chosen = selected();
    bool isCurrent() => attached() && _loadGeneration == generation &&
        owner() == persona && CompanionProfileStore.activePersonaKey == persona &&
        selected() == chosen;
    await load(
      selected: chosen,
      current: current(),
      syncCoordinator: syncCoordinator,
      isCurrent: isCurrent,
      onLoaded: (manifest, loaded) {
        if (!isCurrent()) return;
        onLoaded(manifest, loaded);
      },
    );
  }

  /// 读一次资源包；读到就回调 [onLoaded]，读不到保持现状。
  ///
  /// [current] 是当前已加载资源（根目录相同就不重读）；[syncCoordinator]
  /// 为真时顺带让在场协调器切到同一份资源（换包时用）。
  Future<void> load({
    required String? selected,
    required LoadedPack? current,
    required bool syncCoordinator,
    required bool Function() isCurrent,
    required void Function(PartnerPackManifest pack, LoadedPack loaded) onLoaded,
  }) async {
    try {
      final ({String raw, String? externalRoot, String? supportDir}) assets =
          await _resolveManifestText(selected);
      if (!isCurrent()) return;
      final PresenceCoordinator? coordinator = services.presence;
      if (syncCoordinator && assets.supportDir != null) {
        unawaited(coordinator
                ?.switchPackFromConfig(supportDir: assets.supportDir!) ??
            Future<void>.value());
      }
      if (assets.raw.isEmpty) return;
      final Object? decoded = jsonDecode(assets.raw);
      if (decoded is! Map<String, dynamic>) return;
      final PartnerPackManifest manifest = PartnerPackManifest.fromJson(decoded);
      if (assets.externalRoot != null && manifest.packId != selected) return;
      final String targetRoot = assets.externalRoot ?? kPlaceholderPackRoot;
      final LoadedPack? loaded = current != null &&
              current.assetRoot == targetRoot &&
              current.manifest.contentHash == manifest.contentHash
          ? current
          : (assets.externalRoot != null
              ? await PackLoader.loadDirectory(assets.externalRoot!)
              : await PackLoader.load(kPlaceholderPackRoot)).pack;
      // The manifest is read once for the UI and independently validated.
      // If installation replaced it in between, do not splice the two.
      if (!isCurrent() || loaded == null ||
          loaded.manifest.packId != manifest.packId ||
          loaded.manifest.contentHash != manifest.contentHash) {
        return;
      }
      onLoaded(manifest, loaded);
    } on Object catch (_) {
      // 资源包坏了不该让整页挂掉：留在当前形象上。
    }
  }

  Future<({String raw, String? externalRoot, String? supportDir})>
      _resolveManifestText(String? selected) async {
    try {
      final String support = (await _resolveSupportDirectory()).path;
      final String? external = selected == null
          ? null
          : externalPackRootIfPresent(support, selected);
      if (external != null) {
        final File manifest = File('${external}manifest.json');
        if (manifest.existsSync()) {
          return (
            raw: await manifest.readAsString(),
            externalRoot: external,
            supportDir: support,
          );
        }
      }
      return (
        raw: await rootBundle.loadString(
          '${kPlaceholderPackRoot}manifest.json',
        ),
        externalRoot: null,
        supportDir: support,
      );
    } on Object catch (_) {
      return (raw: '', externalRoot: null, supportDir: null);
    }
  }
}

/// 在场旁路：首帧交接、可见性上报、开场招呼。
///
/// **为什么单独一层**：这三件事都只在「页面出现 / 消失 / 资源就位」时发生，
/// 却是页面生命周期里最容易写成散落 setState 的一段。收进一个不带界面的
/// 小类，页面只剩一次转发。
class PartnerChatPresenceLink {
  PartnerChatPresenceLink({
    required this.services,
    required this.attached,
  });

  final PartnerChatServices services;

  /// 页面是否还挂着（异步回来要再判一次）。
  final bool Function() attached;

  bool _greeted = false;
  bool _greetingDeferred = false;

  /// 完整页是否已按「可见」上报过（H1 的第二段）。
  ///
  /// **初值 true**：首次 didChangeDependencies 由两段式交接负责，这里不重复
  /// 上报，只从「第一次切走」开始接管。快聊模式从不进这条链，初值同样为 true。
  bool _fullPageReported = true;

  /// 上一次观测到的可见性（初值 true，理由同上）。
  bool _lastVisible = true;

  /// 告诉协调器「完整页已经画出来了」。
  ///
  /// [quickOverlay] 为真表示本页是居顶悬浮快聊卡片：那时没有「完整页接管」
  /// 这回事，只上报「快聊卡片已出现」，不进入两段式交接。
  Future<void> beginHandoffToFullPage({bool quickOverlay = false}) async {
    final PresenceCoordinator? coordinator = services.presence;
    if (coordinator == null) return;
    if (quickOverlay) {
      await coordinator.setQuickOverlayVisible(true);
      return;
    }
    if (!_canReportFrame) return;
    AppRuntimeContainer.instance.markFullConversationVisible();
    await coordinator.beginHandoffToFullPage();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(reportFirstFrame());
    });
  }

  /// 完整页首帧上报（未获放行时保留悬浮层，H1 降级）。
  bool get _canReportFrame =>
      attached() &&
      _lastVisible &&
      !AppRuntimeContainer.instance.innerRouteCovered;

  Future<void> reportFirstFrame() async {
    if (!_canReportFrame) return;
    // 在帧后回调里调 endOfFrame 时它不会自动排帧：没有动画在跑就没有下一帧，
    // 这个 await 永远不返回，交接一直停在「首帧未提交」。自己补一次排帧。
    final SchedulerBinding scheduler = SchedulerBinding.instance;
    if (!scheduler.hasScheduledFrame) scheduler.scheduleFrame();
    await scheduler.endOfFrame;
    // 第一帧可能晚于下一次导航；被盖住的对话页不能替用户清未读。
    if (!_canReportFrame) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final PresenceCoordinator? coordinator = services.presence;
    if (coordinator == null ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
      // 只记真实已画帧；回前台后由运行时决定是否交接。
      await AppRuntimeContainer.instance
          .markFullConversationFirstFrameCommitted();
      return;
    }
    final bool collapsed = await coordinator.reportFullPageFirstFrame();
    if (collapsed) {
      AppRuntimeContainer.instance.markFullConversationFirstFrameCommitted();
    } else {
      AppLogger.instance.w(
        '完整页首帧上报未获放行，悬浮层保持可见（H1 降级）',
        tag: LogTag.ui,
      );
    }
  }

  /// 可见性变化（页面 didChangeDependencies 调进来）。
  void noteFullPageVisibility({required bool visible}) {
    if (!visible) {
      _lastVisible = false;
      if (_fullPageReported) {
        _fullPageReported = false;
        unawaited(services.presence?.setFullPageVisible(false) ??
            Future<void>.value());
      }
      return;
    }
    if (_lastVisible) return;
    _lastVisible = true;
    if (_fullPageReported) return;
    _fullPageReported = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(reportFirstFrame());
    });
  }

  /// 形象资源就位之后补一声招呼（只打一次）。
  void scheduleGreetingIfNeeded({required bool packReady}) {
    if (_greeted) return;
    if (!packReady) {
      _greetingDeferred = true;
      return;
    }
    _greeted = true;
    _greetingDeferred = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ShortEventBus.instance.emit(ShortEventCue(
        event: ShortEvent.greeting,
        at: DateTime.now().toUtc(),
      ));
    });
  }

  /// 资源包状态变了：之前被推迟的招呼现在补上。
  void notePackAvailable({required bool packReady}) {
    if (_greetingDeferred && packReady) {
      scheduleGreetingIfNeeded(packReady: true);
    }
  }
}
