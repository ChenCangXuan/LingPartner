/// 对话页的席位徽标（圆形席位 + 名字/状态气泡）与席位调参浮层。
///
/// 从 lib/ui/partner_conversation_page.dart 拆出（P3 笔 1）。拆出的理由：
/// 席位几何是这一页唯一被测试按源码字符串核对的界面结构
/// （test/ui/seat_extra_playback_test.dart 要求 ClipOval 包住 PartnerSeat、
/// SeatExtraPlayback 先于 PartnerSeat），独立成文件后这条断言的读取目标
/// 不再随页面搬迁而漂移。
library;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../app/partner_home_seat_cover.dart' show PartnerSeatCover;
import '../../core/extensions/context_extension.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/partner/pack_manifest.dart';
import '../../core/partner/partner_copy.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../present/pack_loader.dart';
import '../../present/pack_prefs.dart';
import '../../present/pack_validator.dart' show SeatViewport;
import '../../present/presentation_state.dart';
import '../../present/seat_art_tuning.dart';
import '../../present/short_event_bus.dart';
import '../../router/status_tag.dart' show normalizeStatusPhrase;
import 'partner_chat_view_models.dart';
import 'partner_seat.dart';
import 'seat_art_tuning_panel.dart';
import 'seat_extra_playback.dart';
import 'seat_viewport_frame.dart';

/// 占席标记的定义在 lib/app/partner_home_seat_cover.dart（页面流程不属于徽标绘制），
/// 这里原样透出，调用方与测试的 import 路径不变。
export '../../app/partner_home_seat_cover.dart' show PartnerSeatCover;

import 'package:dshpartner/core/theme/app_icons.dart';
/// 席位 + 名字气泡徽章（`07` §7.6.1a 的几何关系）。
///
/// 三个几何事实必须同时成立：
/// 1. **席位盖住气泡上缘 8–12dp**（`_overlap`）；
/// 2. 气泡宽度随名字文字长度收缩 + 左右统一内距；
/// 3. **无状态时状态行整行不渲染**，气泡只剩名字一行。
///
/// ## 2026-11-05 按参考图重做（契约 §7.6.1a）
///
/// 参考图 `docs/contract/assets/ui/conversation-fullpage.jpg`（1264×2780）经
/// Pillow 逐像素测量，按屏宽 360dp 换算（1264/360 ≈ 3.511 px per dp），
/// 与首版实现的四处**结构性**差异已全部纠正：
///
/// | 项 | 参考图实测 | 首版实现 | 本版 |
/// |---|---|---|---|
/// | 席位底板 | 直径 238px = **67.8dp**，**无描边**，色与页面同质 | 96dp + `Border.all(dividerLine)` 明显细描边 | 68dp，无描边，`surfaceLowest` |
/// | 角色 | 43.0 × 68.4dp，**纵向溢出圆底约 13dp，不被圆裁切** | `_artHeight = 76` 且 `Clip.antiAlias` 裁在圆内 | 溢出圆外，`Clip.none` |
/// | 气泡 | 最大宽 358px = **102dp**，**上缘与圆底重合/呈圆弧** | 标准圆角矩形 `Transform.translate` 上移 | 上缘圆弧，被席位压住 |
/// | 层次 | 席位圆与气泡**同一套白色**，靠几何压盖显形 | 靠描边区分 | 靠压盖 + 明度差 |
class PartnerSeatBadge extends StatelessWidget {
  const PartnerSeatBadge({
    super.key,
    required this.vm,
    required this.phaseStatus,
    this.rightChromeWidth,
    required this.onTap,
    required this.onLongPress,
    this.onDoubleTap,
  }) : homeProgress = null,
       entryPose = null;

  const PartnerSeatBadge.home({
    super.key,
    required this.vm,
    required this.homeProgress,
    this.entryPose,
    required this.rightChromeWidth,
    this.phaseStatus = const AlwaysStoppedAnimation<String?>(null),
  }) : onTap = null,
       onLongPress = null,
       onDoubleTap = null;

  // null 为原对话；0→1 只收名牌下缘，圆心、视口和名字基线保持原位。
  final double? homeProgress;
  final PartnerSeatVm? entryPose;

  /// 席位要画的全部事实（状态、档位、pack、已加载 pack、状态文案、档位尺寸）。
  ///
  /// **四个散参收成一个值对象**（P3 笔 1）：state / tier / pack / loadedPack
  /// 必须同时取自同一份协调器快照——分开传参时只要有一处忘记同步，席位画的
  /// 是旧 pack、投递解析表情用的是新 pack，行内表情就会指向别的动作。
  final PartnerSeatVm vm;

  /// 实时执行阶段文案；变一次只重建席位这一小块（页面不整页 setState）。
  final ValueListenable<String?> phaseStatus;

  /// 顶栏右侧操作件占宽（完整页为双动作胶囊，快聊为单收起按钮）；用于动态约束名牌最大宽度防撞。
  final double? rightChromeWidth;

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onDoubleTap;

  /// 以下是 [vm] 的只读视图：几何代码与 _buildSeatVisual 逐字沿用搬家前的
  /// 写法（pack: loadedPack 这类字面量也被测试按源码字符串核对，故不改成
  /// vm.loadedPack）。
  PresentationState get state => vm.state;

  PresentationTier get tier => vm.tier;

  /// 当前 pack（席位按槽取图的来源）。
  ///
  /// **与 [loadedPack] 并存、不合并**（D8）：LoadedPack 带 assetRoot 与
  /// 校验/降级结论，PartnerPackManifest 是它的纯 manifest 视图，
  /// 两者没有继承关系；合成一个字段就得在调用点做二选一，两处迟早漂移。
  PartnerPackManifest? get pack => vm.pack;

  /// 短事件叠加层的素材来源（W6-2A）。
  ///
  /// 唯一加载方是协调器：调用方从 coordinator.pack 取到后经
  /// [PartnerSeatVm] 传进来，本类不自己加载、也不缓存第二份。
  LoadedPack? get loadedPack => vm.loadedPack;

  /// 状态文案：vm.statusLabel 非空时以它为准（调用方已算过一遍），
  /// 为空则按实时阶段文案现算，再退回呈现状态；全空 = 不渲染该行。
  String? _resolveStatus(String? phaseLabel) =>
      vm.statusLabel ?? _seatStatusText(phaseLabel) ?? _statusLabelOf(vm.state);

  /// 席位圆底直径。**默认中档 68dp**（2026-11-22 W2 把默认从小档抬上来，
  /// 对标参考图实测 67.8dp）；档位值来自 [PartnerSeatSize]，不在本类写死。
  double get seatSize => vm.seatSize.fullPageDiameterDp;

  /// 气泡上缘被容器压住的高度（大档 8dp，随档位等比收放）。
  double get _overlap => vm.seatSize.fullPageOverlapDp;

  /// 气泡左右内距（内容宽度之外的留白）。
  ///
  /// **不再设最小宽度**（2026-11-06 用户裁定）：旧版 `minWidth = seatSize`
  /// 让气泡恒等于容器直径，名字只有三个字时左右各空出一大块——用户原话
  /// 「气泡的宽度应该是自适应宽度，而不是定死了下限，有几个字就显示多少」。
  /// 现在宽度 = 内容宽度 + 左右内距，高度 = 行数，无下限。
  static const double _bubblePadding = PartnerChatMetrics.seatNamePadH;

  /// 气泡上下内距（**必须盖过压盖量**）。
  ///
  /// 契约 §7.6.1a 只约束「气泡顶边被压住 8–12dp」，没约束内距；但内距小于
  /// 压盖量时，被压在圆底下的那段内距等于不存在，文字会顶到圆底下缘。
  ///
  /// ## 2026-11-06 12 → 8（用户：上下边距放得太大）
  ///
  /// 取 `sm`（8dp），与压盖量同档：扣掉 16sp 行盒上方约 6.5dp 的 leading，
  /// 名字字形顶边距圆底下缘约 6.5dp（12dp 时实测 10.1dp，观感偏空）。
  static const double _bubblePaddingV = PartnerChatMetrics.seatNamePadV;

  /// 气泡圆角半径（**胶囊形**）。
  ///
  /// 参考图实测：气泡高 89px、圆角接近半高（44px）→ 宽高比 1.84 的胶囊形。
  /// 用户原话「气泡不就是个极大直径的圆角矩形吗」——不是普通小圆角矩形。
  ///
  /// 给一个大于「单行气泡高度一半」的值，Flutter 会自动按高度收敛，
  /// 于是单行是胶囊、两行是更大的圆角矩形，两者都符合参考图。
  static const double _bubbleRadius = PartnerChatMetrics.seatNameRadius;

  /// 席位角色本体（短事件叠加层 + 槽位图）。
  ///
  /// **为什么抽成方法**：视口分流后它会被两处引用（声明了 `seatViewport`
  /// 走精准映射，未声明走居中兜底），复制两份迟早漂移。
  ///
  /// 必须是**不自带固定宽高**的节点：`SeatViewportFrame.centered` 的
  /// `FittedBox(cover)` 靠子节点的固有尺寸决定缩放，子节点若自带
  /// `width/height` 就等于已经量好了，cover 无从再放。
  Widget _buildSeatVisual() {
    final bool inHome = homeProgress != null;
    final bool idle = inHome && homeProgress! > 0;
    final pose = idle ? PresentationState.idle : state;
    final bool streaming = !idle && vm.streaming;
    final slotKey = ArtKeys.forSlot(
      (SlotMapping.slotFor(state: pose, streaming: streaming) ?? ArtSlot.idle)
          .wire,
    );
    // 叠加层先声明、再套到席位上：它必须包在席位外面（方形素材的四角不能
    // 露到圆盘之外），D8 的结构断言也按这个顺序读源码。
    Widget withShortExtras(Widget seat) => SeatExtraPlayback(
      key: ValueKey((pack?.packId, pack?.contentHash)),
      bus: ShortEventBus.instance,
      pack: loadedPack,
      slotKey: slotKey,
      semanticsLabel:
          '伙伴 ${PartnerCopy.name}，${PartnerSeat.stateLabelOf(state)}',
      child: seat,
    );
    final image = PartnerSeat(
      state: PartnerPresentationSnapshot(
        generation: 1,
        derivedAt: DateTime.now().toUtc(),
        state: pose,
        streaming: streaming,
      ),
      tier: tier,
      pack: pack,
      assetRoot: loadedPack?.assetRoot,
      layout: SeatLayout.overlay,
      avatarSize: seatSize,
      avatarWidth: seatSize,
      transitionOwner: inHome ? CompanionProfileStore.activePersonaKey : null,
      pendingPose: entryPose == null ? null : (
        state: entryPose!.state,
        streaming: entryPose!.streaming,
      ),
    );
    // 专属页只取当前装扮和待机槽的校准，不另订阅短动作、朗读或工作状态。
    if (inHome) return placeSeatArt(image, slotKey, keepTransform: true);
    return withShortExtras(image);
  }

  @override
  Widget build(BuildContext context) {
    if (homeProgress != null) {
      final String? status = homeProgress! >= 1
          ? null
          : _resolveStatus(phaseStatus.value);
      return Semantics(
        image: true,
        label: PartnerCopy.name,
        excludeSemantics: true,
        child: _buildBadge(context, status),
      );
    }
    final bool occupied =
        context
            .dependOnInheritedWidgetOfExactType<PartnerSeatCover>()
            ?.occupied ??
        false;
    return Visibility(
      visible: !occupied,
      maintainState: true,
      maintainSize: true,
      maintainAnimation: true,
      child: ValueListenableBuilder<String?>(
        valueListenable: phaseStatus,
        builder: (BuildContext context, String? phaseLabel, Widget? _) {
          return _buildBadge(context, _resolveStatus(phaseLabel));
        },
      ),
    );
  }

  Widget _collapse(Widget child) {
    if (homeProgress == null) return child;
    final double factor = 1.0 - homeProgress!;
    return ClipRect(
      child: Align(
        alignment: Alignment.topCenter,
        widthFactor: factor,
        heightFactor: factor,
        child: Opacity(opacity: factor, child: child),
      ),
    );
  }

  /// 徽标本体：几何与层次逐字沿用搬家前的实现，只把状态文案换成入参。
  Widget _buildBadge(BuildContext context, String? status) {
    final PartnerTokenColors tokens = context.tokenColors;
    final double pillMaxWidth = PartnerChatMetrics.seatPillMaxWidthFor(
      MediaQuery.sizeOf(context).width,
      rightChromeWidth:
          rightChromeWidth ?? PartnerChatMetrics.topBarRightCapsuleWidth,
    );
    final Color floatingFill = AppElevation.floatingControlFill(context, tokens);
    final BorderSide floatingBorderSide = BorderSide(
      color: context.isDarkMode ? tokens.glassOverlayBorder : tokens.dividerLine,
      width: AppSpacing.dividerWidth,
    );
    final Border floatingBorder = Border.fromBorderSide(floatingBorderSide);
    final SeatViewport vp = loadedPack != null
        ? loadedPack!.manifest.seatViewport
        : (pack != null
            ? SeatViewport(
                scale: pack!.seatViewportScale,
                anchorX: pack!.seatViewportAnchorX,
                anchorY: pack!.seatViewportAnchorY,
              )
            : const SeatViewport());
    // 包是否声明了 `seatViewport`——**与全仓同一判定口径**：
    // `LoadedPack` 侧看 `manifest.seatViewport.isIdentity`（
    // `presence_coordinator.dart` 上报与 `inline_action_glyph.dart` 都用它），
    // `PartnerPackManifest` 侧看 `hasSeatViewport`（`partner_emotion_span.dart`）。
    // 三值全恒等 = 没声明 → 走 `SeatViewportFrame.centered` 的居中兜底
    // （契约 `08` §8.13 对历史整帧素材的兼容边界）。
    final bool useViewport = loadedPack != null
        ? !loadedPack!.manifest.seatViewport.isIdentity
        : (pack?.hasSeatViewport ?? false);
    return GestureDetector(
      onTap: onTap,
      onDoubleTap: onDoubleTap,
      onLongPress: onLongPress,
      // **不再写死宽高**（2026-11-06 用户裁定）：旧版 `SizedBox(width: seatSize)`
      // 给整块盖了一个 100dp 宽的紧框，气泡在里面既不能比容器宽、也不能比
      // 容器窄，于是「自适应」只是句空话。现在两个子节点都不定位，由 Stack
      // 按「最大的那个」撑开：宽度 = max(容器 100dp, 气泡内容宽度)。
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.topCenter,
        children: <Widget>[
          // ---- 第 1 层（最下）：名字气泡 ----
          //
          // ## 层级（用户 2026-11-06 两次裁定，这是最关键的一条）
          //
          // 正确的结构只有两层：
          //
          //   上：**容器**（一个圆，容器内有角色，角色被容器裁成圆形）
          //   下：**气泡**（在容器下方，被容器压住上缘）
          //
          // 用户原话：「角色放在哪？圆形容器中，如果有圆底，那么角色是不是
          // 应该是在圆底之上，两个东西都同属于一个容器内吧？而气泡应该在
          // 那个容器下方被压着吧？」
          //
          // 证据（`ref_new_b.jpg` 与深色模式图 `ref_dark.jpg` 放大）：
          // 容器是一个白色圆，角色**在圆里**被圆裁切；气泡在圆的下方，
          // 气泡上缘藏在圆的后面。深色模式下容器仍是白圆、气泡跟随主题变深
          // ——说明**容器底色是容器的属性**，不是一片独立的「圆底」。
          //
          // 首版做反了两次：①把圆当成装饰底板、角色叠在板上；
          // ②后来又把气泡插到圆和角色中间。两者都错。
          //
          // ## 自适应宽度（用户原话「下边那个东西是个自适应的」）
          //
          // - 只有名字（参考图 B）：气泡窄，只装得下名字
          // - 有状态行（参考图 A）：被状态文字撑宽，可宽于容器
          // - 高度：一行 / 两行，自然撑开
          //
          // ## 与容器的咬合
          //
          // 气泡顶边在 `seatSize - _overlap`（8dp 压盖，契约 §7.6.1a
          // 「气泡顶边被席位遮住约 8–12dp」），与容器下缘紧贴无缝隙。
          //
          // **不定位**：定位子节点不参与 Stack 尺寸计算，会被裁掉超出部分。
          // 这里用「顶部留白」把气泡往下推，Stack 按两者最大者撑开——于是
          // 气泡比容器宽时整块跟着变宽，比容器窄时整块仍是容器宽（气泡居中）。
          Padding(
            padding: EdgeInsets.only(top: seatSize - _overlap),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: _bubblePadding,
                vertical: _bubblePaddingV,
              ),
              decoration: smoothDecoration(
                color: floatingFill,
                side: floatingBorderSide,
                radius: _bubbleRadius,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: pillMaxWidth,
                    ),
                    child: Text(
                      PartnerCopy.name,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PartnerChatMetrics.seatNameFontSize,
                        fontWeight: FontWeight.w600,
                        fontFamily: PartnerTypography.fontFamilySans,
                        fontFamilyFallback: PartnerTypography.fontFamilyFallback,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ),
                  if (status != null)
                    _collapse(
                      Padding(
                        padding: const EdgeInsets.only(top: AppSpacing.half),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: pillMaxWidth),
                          child: Text(
                            status,
                            key: const ValueKey<String>('seat-status-label'),
                            maxLines: 2,
                            softWrap: true,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: PartnerChatMetrics.seatStatusFontSize,
                              fontFamily: PartnerTypography.fontFamilySans,
                              fontFamilyFallback:
                                  PartnerTypography.fontFamilySansFallback,
                              color: tokens.textTertiary,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),

          // ---- 第 2 层（上）：容器 + 容器内的角色 ----
          Container(
            width: seatSize,
            height: seatSize,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: floatingFill,
            ),
            foregroundDecoration: BoxDecoration(
              shape: BoxShape.circle,
              border: floatingBorder,
            ),
            child: ClipOval(
              // ---- 容器底色（容器的属性，不是独立底板）----
              child: ColoredBox(
                color: floatingFill,
                // ## 视口分流（`08` §8.13）
                //
                // 包声明了 `seatViewport`：按锚点与倍数精准映射到圆盘，
                // 与原生端矩阵变换一致。
                // 未声明（历史整帧素材，如 dafeiyu-core / 占位包）：走
                // `SeatViewportFrame.centered` 的安全居中兜底——整帧 cover
                // 铺满圆盘、上半身与脸落在盘中部，底部名牌压在构图下缘，
                // 不盖脸；不把桌面背景判成破相（用户 2026-11-12 裁定）。
                child: useViewport
                    ? SeatViewportFrame(
                        size: seatSize,
                        scale: vp.scale,
                        anchorX: vp.anchorX,
                        anchorY: vp.anchorY,
                        child: _buildSeatVisual(),
                      )
                    : SeatViewportFrame.centered(
                        size: seatSize,
                        child: _buildSeatVisual(),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
/// 调参浮层（debug 专用）：收起时是一个小圆钮，展开后是可拖动的调参卡片。
///
/// **为什么可拖动**：调的就是席位素材，面板不能挡住席位。默认贴右下角（内容区
/// 空白处），用户嫌挡就拖走。
class PartnerSeatTuningOverlay extends StatefulWidget {
  const PartnerSeatTuningOverlay({super.key, required this.pack});

  final LoadedPack? pack;

  @override
  State<PartnerSeatTuningOverlay> createState() =>
      _PartnerSeatTuningOverlayState();
}

class _PartnerSeatTuningOverlayState extends State<PartnerSeatTuningOverlay> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    if (!_open) {
      return FloatingActionButton.extended(
        key: const ValueKey<String>('dev.seatTuning.open'),
        heroTag: 'seat-tuning-open',
        tooltip: '席位素材调参',
        onPressed: () => setState(() => _open = true),
        icon: const Icon(AppIcons.sliders, size: AppIconSize.lg),
        label: const Text('调参'),
      );
    }
    // **放大到接近整屏**（用户 2026-11-06：「放大一些…保证我使用的时候
    // 一屏就解决了，现在我要反复上下滚动找动作」）。
    //
    // 宽度 = 屏宽减两侧留白；高度**按内容自适应**（`mainAxisSize.min`），
    // 只给一个屏高 70% 的上限兜底——固定高度会在动作两行横滑之后留下
    // 一大片空白，反而更难看。
    final Size screen = MediaQuery.sizeOf(context);
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: screen.width - AppSpacing.xl,
        maxHeight: screen.height * 0.70,
      ),
      child: Material(
        elevation: 12,
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.input),
        ),
        clipBehavior: Clip.antiAlias,
        color: Theme.of(context).colorScheme.surface,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // ---- 标题栏（点击收起）----
            InkWell(
              key: const ValueKey<String>('dev.seatTuning.close'),
              onTap: () => setState(() => _open = false),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.md,
                  AppSpacing.sm,
                  AppSpacing.sm,
                  AppSpacing.sm,
                ),
                child: Row(
                  children: <Widget>[
                    const Icon(AppIcons.sliders, size: AppIconSize.md),
                    const SizedBox(width: AppSpacing.sm),
                    const Expanded(child: Text('席位素材调参（debug）')),
                    Icon(
                      AppIcons.chevronDown,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
            const Divider(height: AppSpacing.hairline),
            Flexible(
              // 动作区改成两行横滑后纵向内容固定，正常不会滚动；
              // 极端窄屏兜底，避免溢出。
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: SeatArtTuningPanel(pack: widget.pack),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
/// 状态文案：idle 视为「无状态」，不渲染状态行。
///
/// 为什么把 idle 归到「无状态」：参考图里那一行写的是「正在重新连接」
/// ——它是**异常态**的表达，不是常规态。空闲时挂一行「空闲中」只会让
/// 气泡常年占两行高度，而它没有传递任何用户需要的信息。
String? _statusLabelOf(PresentationState s) => switch (s) {
  PresentationState.idle => null,
  _ => PartnerSeat.stateLabelOf(s),
};

/// 状态位只认短动作词：收成 7 字以内，且挡掉旧的工程话。
///
/// 为什么要在这里再筛一遍：运行器已经按契约产出短词，但这一行还会收到
/// 模型自己写歪的短语（带句号、带「正在」、写成一整句）。状态位是一行附注，
/// 摆一句「正在处理…」上去比空着更糟——空着只是没信息，套话是噪声。
String? _seatStatusText(String? raw) {
  final String? phrase = normalizeStatusPhrase(raw);
  if (phrase == null) return null;
  if (phrase.contains('正在') ||
      phrase.contains('…') ||
      phrase.contains('...')) {
    return null;
  }
  return phrase;
}
