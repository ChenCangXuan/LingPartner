part of 'presence_coordinator.dart';

/// 把**动作池**（`03` §3.10.3a）补进每一张下行快照的写通道装饰器。
///
/// ## 为什么需要这一层
///
/// 动作池必须随快照下发（Kotlin 播放时按动作名从 `snapshot.extraAnimations`
/// 取资源）。而快照负载是在 `PresentationPublisher.publish` 里组装的，
/// 那里**不知道 pack**（它刻意只接 `slotAssetKeys` / `avatarAsset` 这类
/// 已投影好的值）。唯一知道 pack 的地方是本协调器。
///
/// 本装饰器**不新增下发路径**：它包在同一个 [PresentBridgeWriter] 外面，
/// 每次 `apply` 只做「补一个字段 → 原样转交」，不产生第二个 generation
/// 序列（generation 仍由 `PresentationPublisher` 唯一递增）。
///
/// **槽位键不受影响**：动作池与 `slotAssetKeys` 正交，缺它 / 多它都不改变
/// 槽位表——所以旧版 Kotlin 收到这一条也只是忽略这个字段。
class _ActionPoolWriter implements PresentBridgeWriter {
  _ActionPoolWriter({
    required this.inner,
    required this.resolvePool,
    required this.resolveMeta,
  });

  final PresentBridgeWriter inner;

  /// 惰性取当前动作池表（pack 可能在协调器 `start()` 之后才加载完）。
  final Map<String, Map<String, Object?>> Function() resolvePool;

  /// 惰性取多角色呈现扩展参数（viewport / sizes / dragAction / packId）。
  final ({
    String? packId,
    String? personaKey,
    Map<String, double>? seatViewport,
    double? seatSizeDp,
    double? overlaySizeDp,
    String? dragAction,
  }) Function() resolveMeta;

  @override
  Future<SnapshotAppliedReport> apply(PresentSnapshotPayload payload) {
    final Map<String, Map<String, Object?>> pool = resolvePool();
    final meta = resolveMeta();
    final PartnerPresentationSnapshot snap =
        PartnerPresentationSnapshot(
            generation: payload.snapshot.generation,
            derivedAt: payload.snapshot.derivedAt,
            state: payload.snapshot.state,
            unavailableReason: payload.snapshot.unavailableReason,
            streaming: payload.snapshot.streaming,
            desiredVisible: payload.snapshot.desiredVisible,
            nameLine: payload.snapshot.nameLine,
            personaKey: meta.personaKey ?? payload.snapshot.personaKey,
            packId: meta.packId,
          );
    return inner.apply(
      PresentSnapshotPayload(
        snapshot: snap,
        nameLine: payload.nameLine,
        displayName: payload.displayName,
        avatarAsset: payload.avatarAsset,
        packRevision: payload.packRevision,
        overlayStatus: payload.overlayStatus,
        slotAssetKeys: payload.slotAssetKeys,
        handoffAssetKeys: payload.handoffAssetKeys,
        tier: payload.tier,
        themeColors: payload.themeColors,
        extraAnimations: pool,
        seatViewport: meta.seatViewport,
        seatSizeDp: meta.seatSizeDp,
        overlaySizeDp: meta.overlaySizeDp,
        dragAction: meta.dragAction,
      ),
    );
  }

  @override
  Future<void> setDesiredVisible(bool visible) =>
      inner.setDesiredVisible(visible);

  @override
  Future<void> expandLightweight() => inner.expandLightweight();

  @override
  Future<void> collapseLightweight() => inner.collapseLightweight();

  @override
  Future<void> appendPartnerBubble(
    String text, {
    List<String> emotions = const <String>[],
  }) => inner.appendPartnerBubble(text, emotions: emotions);

  /// **透传返回值**：装饰器不改变「原生侧到底改没改消息区」这个事实。
  /// 吞成 void 的话，上层日志又会退化成「发了就算成功」。
  @override
  Future<bool> restoreComposerMessages(
    List<ComposerRestoreMessage> messages,
  ) => inner.restoreComposerMessages(messages);

  @override
  Future<void> setComposerBusy(bool busy) => inner.setComposerBusy(busy);

  @override
  Stream<WindowEventReport> get windowEvents => inner.windowEvents;

  @override
  Stream<ComposerSubmitReport> get composerSubmits => inner.composerSubmits;
}
