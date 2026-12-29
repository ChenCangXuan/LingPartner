part of 'bridge_impl.dart';

/// 把「推导 → 下发」串成一条（§7.5.1 的写入方向）。
///
/// **这是唯一允许调用 [PresentBridgeWriter.apply] 的地方**：
/// 两处下发会产生两个 generation 序列，Kotlin 侧丢弃旧 generation 的规则
/// 就变成了「看谁先到」，那是最难复现的一类竞态。
class PresentationPublisher {
  PresentationPublisher({
    required this.writer,
    required this.derive,
    GenerationGuard? guard,
  }) : _guard = guard ?? GenerationGuard();

  final PresentBridgeWriter writer;

  /// 推导函数（由调用方给，通常是 `PresentationDeriver.derive` 的包装）。
  final DerivationResult Function() derive;

  final GenerationGuard _guard;

  /// 对账器：`desired` 与 `actual` 的唯一汇合点。
  final VisibilityReconciler reconciler = VisibilityReconciler();

  /// 订阅窗口事件（**`actual` 的唯一来源**）。
  StreamSubscription<WindowEventReport>? _windowSub;

  void start() {
    _windowSub ??= writer.windowEvents.listen((WindowEventReport event) {
      reconciler.applyWindowEvent(event);
    });
  }

  Future<void> stop() async {
    await _windowSub?.cancel();
    _windowSub = null;
  }

  int get currentGeneration => _guard.current;

  /// 推导一张新快照并下发。
  ///
  /// [slotAssetKeys] 与 [avatarAsset] 由 pack 层给（本文件不解析 pack）。
  /// 返回 Kotlin 的应用回报；`applied=false` 时调用方**不得**据此认为已显示。
  Future<SnapshotAppliedReport> publish({
    Map<String, String> slotAssetKeys = const <String, String>{},
    Map<String, String> handoffAssetKeys = const <String, String>{},
    String? avatarAsset,
    String? overlayStatus,
    String? packRevision,
    String tier = 'animated',
    String? displayName,
  }) async {
    final DerivationResult result = derive();
    final int generation = _guard.next();
    // **必须用 UTC**：`DateTime.now()` 是本地时间，`toIso8601String()` 产出
    // 不带时区后缀的字符串（`2026-11-02T15:19:33.878222`），而 Kotlin 侧
    // `Instant.parse()` 要求必须带 `Z` 或偏移量——于是每张快照都被判非法丢弃。
    // 这是跨语言协议层最典型的一类缺陷：两边各自「看起来都对」。
    final DateTime now = DateTime.now().toUtc();

    final PartnerPresentationSnapshot snapshot = PartnerPresentationSnapshot(
      generation: generation,
      derivedAt: now,
      state: result.state,
      unavailableReason: result.reason,
      streaming: result.streaming,
      desiredVisible: desiredFor(result.state, result.reason),
    );

    // `desired` 是 Dart 的决策（§7.5.2）：引擎类 unavailable 收起浮窗，
    // 其余保持显示。**决策在这里做一次**，Kotlin 只应用不再判断——
    // 两边各判一次会出现「Dart 说收起、Kotlin 说保留」的分歧。
    reconciler.setDesired(snapshot.desiredVisible);

    return writer.apply(
      PresentSnapshotPayload(
        snapshot: snapshot,
        // **名字随快照下发**：原生轻量层是 View，拿不到 Dart 的
        // `PartnerCopy`；写死「伙伴」会让同一个伙伴在浮层与完整页上
        // 出现两个名字。真源仍是 persona 目录，这里只转手。
        displayName: displayName ?? PartnerCopy.name,
        avatarAsset: avatarAsset,
        overlayStatus: overlayStatus,
        packRevision: packRevision,
        slotAssetKeys: slotAssetKeys,
        handoffAssetKeys: handoffAssetKeys,
        tier: tier,
        // **主题色随快照下发**：原生轻量层是 View，拿不到 Flutter Theme；
        // 而令牌是 OKLCH 派生的，抄常量会在用户换调色板时两边分叉。
        // 这里算一次、下发一次，Kotlin 只消费（与 §7.2 同一条纪律）。
        themeColors: PresentThemeColors.fromCurrent(),
      ),
    );
  }

  /// `desired` 可见性规则（§7.5.4 R1）。
  ///
  /// 判据是「伙伴还能不能应答」：
  /// - 引擎类两档收起浮窗（收起后确实无法应答，留着就是空壳）；
  /// - 网络类不收起（伙伴仍在场，本地能力全正常，收起等于把「连不上」
  ///   错报成「消失」）；
  /// - 其余状态一律可见。
  ///
  /// **`unavailable` 但 reason 为 null 时返回 false**：那是非法快照
  /// （Dart 侧 `isValid` 会拒），保守按最严处理——没有理由的「不可用」
  /// 不该让一个空壳窗口留在屏上。
  static bool desiredFor(PresentationState state, UnavailableReason? reason) {
    if (state != PresentationState.unavailable) return true;
    if (reason == null) return false;
    return !reason.collapsesOverlay;
  }
}
