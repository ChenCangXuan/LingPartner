part of 'partner_chat_controller.dart';

extension PartnerChatControllerLifecycle on PartnerChatController {
  Set<String> _phoneState() {
    final runtime = AppRuntimeContainer.instance;
    return {
      if (messages.value.isNotEmpty) '历史对话',
      if (_checkingSend ||
          sending.value ||
          hasStreaming.value ||
          _bridge.userTurnBusy ||
          _bridge.inFlightUserTurns != 0)
        '进行中的对话',
      if (draftController?.text.isNotEmpty == true ||
          _drafts.length > 0 ||
          hasOtherPageDrafts ||
          runtime.pendingFullConversationDraft?.isNotEmpty == true ||
          runtime.quickChatInitialDraft?.isNotEmpty == true)
        '草稿',
      if (stagedAttachments.value.isNotEmpty) '附件',
      if (contextAnchor.value != null ||
          runtime.pendingFullConversationAnchor != null ||
          runtime.quickChatContextAnchor != null)
        '引用',
      if (HostAskPendingCounter.shared.value > 0 ||
          HostAskCoordination.instance.currentEntries.any((e) => e.isPending) ||
          devPreviewAsks.value.any((e) => e.isPending))
        '待答或待确认事项',
    };
  }

  /// 快聊浮层不接收整页的路由返回通知。配对页返回时统一重读实际授权。
  void recheckDesktopPairing() => _tryDesktopEntry();

  void _tryDesktopEntry() {
    if (!EditionPorts.personal || !_attached) return;
    final account = _account;
    final persona = personaKey;
    scheduleMicrotask(() async {
      if (!_attached ||
          account != _account ||
          persona != personaKey ||
          sessionId != mainSessionId ||
          desktop.opening ||
          desktop.active != null) {
        return;
      }
      final startedEmpty =
          draftController?.text.isEmpty == true &&
          stagedAttachments.value.isEmpty &&
          contextAnchor.value == null;
      final result = await desktop.open(automatic: true);
      if (!_attached || account != _account || persona != personaKey) return;
      final active = desktop.active;
      final input = draftController;
      // 配对还在读取时本人新输入的内容继续留在同一部手机。旧稿和引用不能被自动带入。
      if (startedEmpty &&
          active != null &&
          active.writable &&
          result == DesktopOpenResult.opened &&
          input != null &&
          contextAnchor.value == null &&
          active.field.text.isEmpty &&
          !active.hasAttachments &&
          (input.text.isNotEmpty || stagedAttachments.value.isNotEmpty)) {
        final staged = stagedAttachments.value;
        if (staged.isEmpty || active.setStaged(staged) == null) {
          active.field.value = input.value;
          input.clear();
          if (staged.isNotEmpty) setStagedAttachments(const []);
        }
      }
      if (_attached && !quickOverlay && result == DesktopOpenResult.opened) {
        draftFocus?.unfocus();
      }
    });
  }

  /// 读一次资源包并更新座位（资源包换了、页面首次进来都走它）。
  Future<void> loadPack({bool syncCoordinator = false}) =>
      _packLoader.loadForCurrentOwner(
        attached: () => _attached,
        owner: () => personaKey,
        selected: () => currentCompanionPackId,
        current: () => loadedPack,
        syncCoordinator: syncCoordinator,
        onLoaded: (manifest, loaded) {
          pack = manifest;
          loadedPack = loaded;
          if (tier == PresentationTier.text) tier = PresentationTier.animated;
          publishSeat();
        },
      );

  /// 双击座位：从资源包的手势表里抽一个动作播。
  void handleDoubleTapSeat() {
    final List<String> pool =
        loadedPack?.manifest.gestures.click ?? const <String>[];
    if (pool.isEmpty) return;
    // 连着点两下别老播同一个：多个候选时先排除上一次那个。
    final List<String> candidates = pool.length > 1
        ? <String>[
            for (final String a in pool)
              if (a != _lastDoubleTapAction) a,
          ]
        : pool;
    if (candidates.isEmpty) return;
    final String chosen = candidates[_seatRng.nextInt(candidates.length)];
    _lastDoubleTapAction = chosen;
    ShortEventBus.instance.emitAction(chosen);
  }

  void togglePartnerHidden() {
    final PresenceCoordinator? coordinator = services.presence;
    if (coordinator == null) return;
    partnerHidden = !partnerHidden;
    publishSeat();
    unawaited(coordinator.setUserHidden(partnerHidden));
  }

  void _onPackConfigChanged() {
    if (_attached) _refreshArtworkSelection(syncCoordinator: true);
  }

  void _refreshArtworkSelection({
    bool force = false,
    bool syncCoordinator = false,
  }) {
    if (!_packLoader.selectArtwork(currentCompanionPackId, force: force)) {
      publishSeat();
      return;
    }
    // Do not carry the old root, manifest or animated frames across owners.
    loadedPack = null;
    pack = null;
    publishSeat();
    unawaited(loadPack(syncCoordinator: syncCoordinator));
  }

  void _onCompanionChanged() {
    if (!_attached) return;
    final String nextKey = CompanionProfileStore.activePersonaKey;
    if (nextKey == personaKey) {
      _refreshArtworkSelection();
      return;
    }
    desktop.close();
    _historyActions.invalidateView();
    final String previousKey = personaKey;
    // 换伙伴前把旧伙伴这份稿子记在它自己名下，换完再把新伙伴的稿子取回来。
    _drafts.stashFor(previousKey, sessionId);
    PartnerReadAloudAuto.stop(sessionId);
    // 与切会话同一条路：先还引用（同步摘掉标记，忙则延后到这一轮跑完），
    // 不 evictPersona——它无视引用计数直接 dispose，会把回答掐掉。
    unawaited(_bridge.releasePooledRunner());
    _bridge.beginSessionSwitch();
    personaKey = nextKey;
    sessionId = PartnerSessionIds.mainConversationFor(nextKey);
    _refreshArtworkSelection(force: true);
    _resetSessionUiState();
    _drafts.restoreFor(nextKey, sessionId);
    unawaited(wire());
    _tryDesktopEntry();
  }

  void _onModelConfigHotReload() {
    if (_attached) {
      unawaited(_bridge.reloadModel(selectionOnly: RouterSettings.lastChangeWasSelection));
    }
  }

  void _onLightweightTurnCompleted() {
    if (!_attached || _bridge.runner == null) return;
    if (sessionId == PartnerSessionIds.mainConversationFor(personaKey)) {
      unawaited(_bridge.syncFromOverlayTurn());
    }
  }

  void _onCoordinatorChanged() => _syncStateFromCoordinator();

  void _syncStateFromCoordinator() {
    final PresenceCoordinator? coordinator = services.presence;
    if (coordinator == null || !_attached) return;
    final (nextPack, artworkChanged) = _packLoader.coordinatorArtwork(
      coordinator.pack,
      currentCompanionPackId,
    );
    if (state != coordinator.state || partnerHidden != coordinator.userHidden) {
      state = coordinator.state;
      partnerHidden = coordinator.userHidden;
      publishSeat();
    }
    // Presence can report a new revision; commit its matching root and visual
    // manifest together, through the same owner/generation guard as the page.
    if (artworkChanged &&
        nextPack != null &&
        nextPack.manifest.contentHash != pack?.contentHash) {
      unawaited(loadPack());
    }
    _presenceLink.notePackAvailable(packReady: nextPack != null);
  }
}
