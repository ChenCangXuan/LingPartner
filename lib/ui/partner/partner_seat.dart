import 'package:flutter/material.dart';

import '../../core/partner/pack_manifest.dart';
import '../../core/partner/partner_copy.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../present/pack_paths.dart';
import '../../present/presentation_state.dart';

/// 顶部常驻伙伴席位（契约 §7.5）。
///
/// 「顶部持续显示当前伙伴动态头像、名字与真实状态；轻点可查看当前活动或
/// 人格信息。空态/新会话可显示较大伙伴形象，进入正文后收拢到席位；不得以
/// 中央悬浮大头像遮挡消息，也不得每条消息重复头像侵占横向空间。」
///
/// 席位只消费 [PartnerPresentationState]（唯一跨进程人格表达快照），
/// 不自己推导槽位或档位——否则各表面会各长一套身份语义（契约 §7.3）。
/// 席位的两种布局形态（契约 `07` §7.6.1a 的「落点：`partner_seat.dart`
/// （席位尺寸档新增「顶栏悬浮」档）」）。
enum SeatLayout {
  /// **行内档**（默认）：头像 + 名字 + 状态横排。
  ///
  /// 这是既有形态，`test/ui/partner_protocol_test.dart` 有 5 个用例断言它
  /// （名字兼状态、`MainAxisSize.min` 收拢、`blocked`/`waiting` 文案区分、
  /// text 档首字圆形、轻点回调）。**不得改动**，否则 S9 的证据链断掉。
  inline,

  /// **顶栏悬浮档**：只画角色本身，不画名字与状态。
  ///
  /// 对话页的顶栏把「角色圆盘 + 名字气泡」作为一个整体来摆（压盖关系由
  /// 页面控制，§7.6.1a 的 z 序与 8–12dp 压盖都在页面那一层），所以席位
  /// 组件在这里只负责「按当前槽画出角色」，不重复承担名字与状态。
  overlay,
}

class PartnerSeat extends StatelessWidget {
  /// 唯一跨进程人格表达快照（本工程强类型版本）。
  final PartnerPresentationSnapshot state;

  /// 该表面的呈现档位（`animated` / `static` / `text`）。
  ///
  /// **不在快照里**：档位是「按表面生效」的（§7.5.5），同一张快照在悬浮层
  /// 可能是 `animated`、在锁屏卡可能是 `static`。所以它由调用方按表面传入，
  /// 不能挂在跨进程快照上。
  final PresentationTier tier;

  /// 当前 pack（头像与槽位资源来源）；为 null 时用纯文本降级。
  final PartnerPackManifest? pack;

  /// 布局形态（见 [SeatLayout]）。默认行内档，与既有调用方兼容。
  final SeatLayout layout;

  /// 角色形象的绘制尺寸（dp）。
  ///
  /// **默认 72**：参考图角色高 250px / 屏宽 1264 ≈ 19.8% 屏宽，1080 屏上
  /// 约 193px ≈ 72dp。首版写死 `AppIconSize.xxl`（32dp，图标阶梯）只有需求的
  /// 44%，用户实测反馈「伙伴的图太小了」。
  ///
  /// 行内档传 32（横排时不需要那么大的头像）；悬浮档由对话页传参考图比例算出的值。
  final double avatarSize;

  /// 角色形象的绘制**宽度**（dp）。
  ///
  /// **必须与 [avatarSize]（高度）分开给**：参考图里角色高 239px / 宽 167px
  /// = 1.43 的宽高比，而资源是 288 方形整帧。若宽高用同一个数，裁切框会被
  /// 挤成非方形，角色被横向压扁（2026-11-05 实测：56×80 的框里角色脸变形、
  /// 桌面露出米色横带）。
  ///
  /// 默认等于 [avatarSize]，即行内档的正方形头像。
  final double? avatarWidth;

  /// 只渲染资源里的**角色本体**，裁掉上方的空白与下方的桌面。
  ///
  /// ## 为什么必须裁（2026-11-05 实测）
  ///
  /// 动作资源是「整帧含桌面」的（`video_to_frames.compose` 的 `full_frame`
  /// 映射，桌子贯通画面底部）。288 画布实测（六槽，`idle` 为例）：
  ///
  /// | 区域 | y 范围 | 占资源 |
  /// |---|---|---|
  /// | 上方空白 | 0..83 | 29.2% |
  /// | **角色本体** | **84..196** | **39.2%** |
  /// | 桌面 | 197..287 | 31.6% |
  ///
  /// 即角色本体**只占资源的 39.2%**。整帧塞进席位会出现两个问题（都已实测）：
  /// 1. 角色本体只占绘制框的四成，看起来「太小」——用户实测反馈「伙伴的图太小」；
  /// 2. 桌面被气泡上缘裁断，露出一条生硬的横切边与棕色块。
  ///
  /// 裁到角色本体窗口后，角色正好填满绘制框、且不再有桌面残留。
  ///
  /// **这不是「为资源位单独出图」**（契约 `03` §3.10.3 禁止的）：裁的是
  /// **渲染时的视口**，资源文件一个字节都没动，pack 里仍是同一份整帧。
  final bool cropToCharacter;

  /// 角色本体在资源里的窗口（占资源的比例）。
  ///
  /// **2026-11-05 实测（`idle`，逐行扫描 alpha）**：
  ///
  /// | y | alpha>60 的 x 范围 | 宽度 |
  /// |---|---|---|
  /// | 100 | 116..149 | 34 |
  /// | 130 | 101..228 | 128 |
  /// | 170 | 88..212 | 125 |
  /// | 190 | 79..206 | 128 |
  /// | **200** | **0..287** | **288**（← 桌面贯通全宽） |
  ///
  /// 所以：
  /// - **角色本体**：y 84..196，x 约 79..228（宽约 130px = 资源的 45%）
  /// - y=200 处那条 288 全宽是**桌面**，不是角色
  ///
  /// 角色本体宽高比 ≈ 130 : 113 ≈ **1.15 : 1**，接近方形——与参考图里
  /// 那个「接近方形的半身像」一致。首版误把 y=200 的全宽当成角色宽度
  /// （得出 285:113 = 2.52:1 的扁平比例），才会把角色裁成一条横带。
  static const double _charTop = 0.292;

  /// 角色本体下界：**桌面第一行之前**。
  ///
  /// 2026-11-05 逐行扫描 `idle` 资源（桌面色 `(238,228,220)` 的像素数）：
  ///
  /// | y | 桌面色像素数 |
  /// |---|---|
  /// | 185..196 | 6..23（角色手肘边缘的抗锯齿，不是桌面） |
  /// | **197** | **177**（桌面从这里开始） |
  /// | 200+ | 177..288（覆盖全宽） |
  ///
  /// 所以角色本体下界是 y=196 → `196/288 = 0.681`。
  static const double _charBottom = 0.681;

  /// 角色本体在资源里占的**宽度比例**（130px / 288 ≈ 0.45）。
  static const double _charWidthFrac = 0.45;

  /// pack 资源的**根前缀**（`LoadedPack.assetRoot`，结尾带 `/`）。
  ///
  /// 外置后（契约 `01` §1.7.5）这是唯一正确的拼法：包在 App 私有目录时
  /// 它是绝对路径，包在 asset 里时它是 `assets/pets/<packId>/`。
  /// 为 null 时按外置前的旧口径拼 `assets/pets/<packId>/`——只有
  /// 「手里只有 manifest、没有 `LoadedPack`」的场合才该走那条路。
  final String? assetRoot;

  /// 轻点席位：查看当前活动或人格信息。
  final VoidCallback? onTap;

  /// 仅同一伙伴、同一版本素材的原地交接允许保留已解出的帧。
  final String? transitionOwner;

  /// 详情路由首次建图而待机帧尚未解码时，用同一个伙伴的原图过渡。
  final ({PresentationState state, bool streaming})? pendingPose;

  const PartnerSeat({
    super.key,
    required this.state,
    this.tier = PresentationTier.animated,
    this.pack,
    this.assetRoot,
    this.layout = SeatLayout.inline,
    this.avatarSize = AppIconSize.xxl,
    this.avatarWidth,
    this.cropToCharacter = false,
    this.transitionOwner,
    this.pendingPose,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    // 悬浮档只画角色，名字与状态由页面那一层的名字气泡承担（§7.6.1a）。
    if (layout == SeatLayout.overlay) {
      return Semantics(
        label: '伙伴 ${PartnerCopy.name}，${_stateLabel(state.state)}',
        image: true,
        child: _buildAvatar(context, tier),
      );
    }

    final name = PartnerCopy.name;
    // 文案按**状态**取，不按槽位取：`waiting` 与 `blocked` 复用
    // `waiting_confirmation` 槽（§7.5.3），但文案必须区分——
    // 「等你确认」与「卡住了」是两种完全不同的处境。
    // 槽位只决定播放哪张图，两件事正交。
    final slotLabel = _stateLabel(state.state);

    return Semantics(
      label: '伙伴 $name，$slotLabel',
      button: onTap != null,
      child: InkWell(
        onTap: onTap,
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.panel),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildAvatar(context, tier),
              const SizedBox(width: AppSpacing.sm),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    name,
                    style: TextStyle(
                      fontSize: PartnerTypography.titleMedium,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                  // 真实状态：来自快照的槽位，不是动画伪造。
                  Text(
                    slotLabel,
                    style: TextStyle(
                      fontSize: PartnerTypography.caption,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 席位形象：**按当前槽取动画资源**，不是静态头像。
  ///
  /// ## 为什么必须按槽取（契约 `07` §7.6.1 / §7.6.1a）
  ///
  /// 两处原文都写：「顶部持续显示当前伙伴圆形动态席位（**按当前槽播放动画
  /// WebP，不是静态头像**）」。首版这里只取 `pack.avatar`（`avatar.png`，
  /// 一张静态 PNG），完全不读 `state` —— 于是不论伙伴在想、在听还是在做，
  /// 席位永远是同一张图。那是「有形象但没有状态」的假在场。
  ///
  /// ## 槽位映射不在这里重写（§7.5.5 末段）
  ///
  /// 「映射表在 Dart 侧唯一实现」——这里**只消费** [SlotMapping.slotFor]，
  /// 不另写一份 switch。两份映射会漂：改一处忘另一处，两个表面就各长一套
  /// 状态语义，用户在席位上看到的和在悬浮窗看到的会是两种处境。
  ///
  /// ## 降级次序（§7.5.5「按槽降级」）
  ///
  /// 1. 该槽动画资源可用 → 播动画；
  /// 2. 该槽缺 → 退该槽静态帧（`static/<slot>.png`）；
  /// 3. 静态帧也缺 → 退 `avatar.png`；
  /// 4. 全缺 → 首字圆形（`text` 档，不用占位图冒充形象）。
  ///
  /// ## 尺寸：**必须由调用方给**，不能用 `AppIconSize.xxl`
  ///
  /// 2026-11-05 实测：首版写死 `AppIconSize.xxl`（= 32dp，一个**图标**尺寸），
  /// 而参考图里角色高 250px / 屏宽 1264 ≈ 19.8% 屏宽，1080 屏上应约 193px
  /// ≈ 72dp。用 32dp 渲染出来的角色只有需求的 44%——这就是「伙伴的图太小」的
  /// 确切原因。图标尺寸阶梯不适用于角色形象。
  Widget _buildAvatar(BuildContext context, PresentationTier tier) {
    final double size = avatarSize;
    final packId = pack?.packId;
    final hasPack = packId != null && packId.isNotEmpty && packId != "_placeholder";

    if (tier == PresentationTier.text || !hasPack) {
      return _letterAvatar(context, size);
    }

    final bool reduceMotion = MediaQuery.disableAnimationsOf(context) || !TickerMode.valuesOf(context).enabled;
    final List<String> keys = _slotAwareAssetPaths(
      reduceMotion ? PresentationTier.static : tier,
    ).map(_assetKeyFor).whereType<String>().toList(growable: false);

    Widget seatImage(double width, double height, BoxFit fit, [int index = 0]) {
      if (index >= keys.length) return _letterAvatar(context, size);
      final String key = keys[index];
      return Image(
        key: transitionOwner == null
            ? ValueKey((packId, pack?.contentHash, key))
            : ValueKey((transitionOwner, packId, pack?.contentHash, assetRoot)),
        image: packImageProvider(key, revision: pack?.contentHash),
        width: width,
        height: height,
        gaplessPlayback: transitionOwner != null,
        fit: fit,
        frameBuilder: pendingPose == null ? null : (context, child, frame, _) {
          if (frame != null) return child;
          final from = _slotAwareAssetPaths(
            reduceMotion ? PresentationTier.static : tier,
            pending: true,
          ).map(_assetKeyFor).whereType<String>().firstOrNull;
          if (from == null || from == key) return _letterAvatar(context, size);
          return Image(
            image: packImageProvider(from, revision: pack?.contentHash),
            width: width,
            height: height,
            fit: fit,
            frameBuilder: (_, image, n, _) => n == null ? _letterAvatar(context, size) : image,
            errorBuilder: (_, _, _) => _letterAvatar(context, size),
          );
        },
        errorBuilder: (context, error, stack) => seatImage(width, height, fit, index + 1),
      );
    }

    if (!cropToCharacter) {
      return seatImage(
        size, size,
        // ## overlay 档用 `cover`，行内档用 `contain`（2026-11-06 用户裁定）
        //
        // 用户原话：「容器不管是头像框的圆形，还是在行内的这个表情包的这种方形…
        // 它自身的容器本身就是方形，你就直接把素材丢进去就可以了」「圆形的这个
        // 席位，它就是对容器进行了裁切」。
        //
        // 素材是 960×960 **方形**，容器也是方形（圆席位 = 方形 + 圆形遮罩）。
        // 方形素材铺满方形容器 = `cover`（等比填满，多出的部分被容器裁掉）。
        // 用 `contain` 会让素材缩到容器内、四边留白，角色就更小了——那正是
        // 用户反复说的「没铺满直径」。
        //
        // 行内档（`SeatLayout.inline`，横排小头像）仍用 `contain`：
        // 那里要的是「整张脸都在」，不是铺满。
        //
        // **缩放不在这里做**（2026-11-06 改）：调试期缩放必须同时作用于
        // 「槽位图」与「替换上来的动作图」，而动作图不走这个函数——它是
        // `SeatExtraPlayback` 自己画的。所以缩放落在容器层（`_SeatBadge`
        // 的 `ClipOval` 内、`ColoredBox` 与内容之间），两张图一起缩放。
        layout == SeatLayout.overlay ? BoxFit.cover : BoxFit.contain,
      );
    }

    // 只取资源里的**角色本体**（裁掉上方空白与下方桌面）。
    //
    // ## 几何（2026-11-05 实测，见 `_charTop` 的注释表）
    //
    // 资源 288 方形，`idle` 逐行扫描：
    //   y 0..83    上方空白
    //   y 84..196  **角色本体**（宽约 130px，最宽 137px @ y=196）
    //   y 197..287 桌面（alpha 覆盖全宽 288px）
    //
    // ## 做法：让**框**与**图**用同一个坐标系
    //
    // 关键是把「资源里的一小块」映射成「屏幕上的一个框」，两边的比例必须一致：
    //   - 图渲染成 `renderW`（资源 288 等比放大到 renderW）；
    //   - 框宽 = 角色本体宽 = `0.45 × renderW`；
    //   - 框高 = 角色本体高 = `(_charBottom - _charTop) × renderW`。
    //
    // 首版让框宽 = `drawW`（外部传入）、框高用 `drawW` 换算，两套基准混用，
    // 结果框高对应的资源比例是 0.86 而不是 0.39——桌面必然露出来。
    // 现在**框宽框高都由 renderW 推出**，`avatarWidth` 只决定 `renderW` 的取值。
    final double renderW = (avatarWidth ?? size) / _charWidthFrac;
    final double renderH = renderW; // 资源方形
    final double boxW = _charWidthFrac * renderW;
    final double boxH = (_charBottom - _charTop) * renderW;

    return SizedBox(
      width: boxW,
      height: boxH,
      child: ClipRect(
        child: OverflowBox(
          maxWidth: renderW,
          maxHeight: renderH,
          alignment: Alignment.topCenter,
          // 上移 `_charTop × renderH`：角色头顶贴框顶，桌面上沿落在框底。
          child: Transform.translate(
            offset: Offset(0, -_charTop * renderH),
            child: seatImage(renderW, renderH, BoxFit.contain),
          ),
        ),
      ),
    );
  }

  /// 相对路径 → 可直接取图的**完整路径**（外置绝对路径或包内 asset 路径）。
  ///
  /// 拼法只有一种：`<根前缀><相对路径>`。根前缀优先用调用方给的
  /// [assetRoot]（即 `LoadedPack.assetRoot`，外置时是绝对目录）；没给才回落到
  /// 外置前的 `assets/pets/<packId>/`。**不要再往这里加第二种分支**——
  /// 路径形态的判定只在 `lib/present/pack_paths.dart` 做一次。
  String? _assetKeyFor(String relativePath) {
    if (relativePath.isEmpty || relativePath.startsWith('/') ||
        relativePath.contains('\\') || relativePath.contains(':') ||
        relativePath.codeUnits.any((unit) => unit < 32) ||
        relativePath.split('/').any((segment) => segment == '.' || segment == '..')) {
      return null;
    }
    final String? root = assetRoot;
    if (root != null && root.isNotEmpty) {
      return root.endsWith('/') ? '$root$relativePath' : '$root/$relativePath';
    }
    final String? packId = pack?.packId;
    if (packId == null || packId.isEmpty) return null;
    return 'assets/pets/$packId/$relativePath';
  }

  /// 按当前槽选资源路径，失败时逐级降级。
  ///
  /// 返回 null 表示「连头像都没有」，由调用方走首字圆形。
  List<String> _slotAwareAssetPaths(PresentationTier tier, {bool pending = false}) {
    final PartnerPackManifest? p = pack;
    if (p == null) return const <String>[];
    final ArtSlot? slot = SlotMapping.slotFor(
      state: pending ? pendingPose!.state : state.state,
      streaming: pending ? pendingPose!.streaming : state.streaming,
    );
    if (slot == null) return p.avatar.isEmpty ? const <String>[] : <String>[p.avatar];
    final String? animated = p.stateSlots[slot.wire]?.path;
    final String? declaredStill = p.staticStateSlots[slot.wire];
    final Set<String> candidates = <String>{
      if (tier == PresentationTier.animated && animated != null) animated,
      ?declaredStill,
      if (slot == ArtSlot.idle) p.staticImage,
      'static/${slot.wire}.png',
      p.avatar,
    };
    return candidates.where((path) => path.isNotEmpty).toList(growable: false);
  }

  /// 首字圆形（`text` 档与「全无资源」的唯一形态）。
  Widget _letterAvatar(BuildContext context, double size) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
      ),
      child: Text(
        PartnerCopy.name.characters.first,
        style: TextStyle(
          fontSize: PartnerTypography.titleMedium,
          fontWeight: FontWeight.w600,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  /// 席位状态文案（按**呈现状态**而非槽位取）。
  ///
  /// `blocked` 的文案必须明示「卡住了」，**不得渲染成「已完成」或「等你确认」**
  /// （§7.5.3 blocked 行）。它与 `waiting` 共用 `waiting_confirmation` 槽，
  /// 但处境完全不同：前者需要人解，后者只需要人点一下。
  /// 席位状态文案（对外暴露：对话页顶栏的 `_SeatBadge` 也要用同一套）。
  static String stateLabelOf(PresentationState state) => _stateLabel(state);

  static String _stateLabel(PresentationState state) => switch (state) {
    PresentationState.idle => '待命',
    PresentationState.listening => '在听',
    PresentationState.thinking => '在想',
    PresentationState.working => '在做',
    PresentationState.waiting => '等你确认',
    PresentationState.blocked => '卡住了',
    PresentationState.waking => '唤醒中',
    PresentationState.unavailable => '暂时不可用',
  };
}
