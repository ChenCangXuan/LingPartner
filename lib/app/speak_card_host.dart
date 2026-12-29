/// 应用内态的伙伴说话卡宿主（契约 08 §8.9.6 三宿主之一）。
///
/// 卡片本体是三宿主共用的原生视图 PartnerSpeakCardView（Kotlin 侧），这里只做三件事：
/// 把它塞进 Flutter 顶层根 Overlay、按原生回报的尺寸给 SizedBox 定死宽高、
/// 用原生回报的命中区矩形做命中测试——矩形之外的触摸继续交给下面的页面。
///
/// ## 为什么挂根 Overlay 而不是页面里
///
/// 应用内他页、二级页、弹层都可能被压栈或重建，卡片挂在根 Overlay 上才不会随着
/// 某一页的销毁而消失；同时后插入的弹层、底部弹层与输入法天然压在卡片之上。
/// 也不依赖悬浮窗在场态与悬浮窗权限：没有悬浮窗权限时应用内态照常出现。
///
/// ## 高度与命中区的真源都在原生
///
/// Flutter 不去量平台视图（Overlay 里高度约束无界，量出来不可信）。上屏前先用
/// 引擎级 measure 通道按纯几何算出第一帧宽高，平台视图建好后由 bind 回报的值替换，
/// 之后每次换字号、转屏都走同一条回报链。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FlutterView;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../core/logging/app_logger.dart';
import '../core/partner/partner_copy.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_top_bar_geometry.dart';
import '../present/pack_loader.dart' show LoadedPack;
import '../present/pack_projection.dart';
import '../present/presence_coordinator.dart';
import '../present/theme_colors.dart';
import './navigation_bridge.dart' show shellNavigate, shellPop;
import './runtime/app_runtime_container.dart';
import './runtime/home_shell_drafts.dart' as home_shell_drafts;

/// 与 Kotlin 侧同源的三条通道名（改一边必须改另一边）。
abstract final class SpeakCardProtocol {
  /// 平台视图类型，注册在 PartnerEngineHolder.registerShellChannels。
  static const String viewType = 'dshpartner/speak_card_view';

  /// 引擎级通道：上屏前按纯几何预算第一帧宽高。
  static const String hostChannel = 'dshpartner/speak_card';

  /// 每块卡一张通道的前缀，后接平台视图 id。
  static const String viewChannelPrefix = 'dshpartner/speak_card_';

  /// 引擎级只读取证读数：在屏卡片是否被触碰 / 滚到哪，以及贴边小宠是否已收起。
  static const String hostStateMethod = 'state';
}

/// 应用内说话卡管理器（同一时刻至多一块，挂于顶层根 Overlay）。
abstract final class SpeakCardHost {
  SpeakCardHost._();

  static OverlayEntry? _entry;
  static Completer<bool>? _pending;

  /// 供测试与诊断定位卡片。
  static const ValueKey<String> cardKey = ValueKey<String>(
    'in_app_partner_speak_card',
  );

  /// 当前是否正在展示。
  static bool get isVisible => _entry != null;

  /// 展示一条伙伴说话卡；顶层根 Overlay 不可用或原生通道不可用时返回 false。
  ///
  /// 返回 false 时调用方必须走系统通知兜底（契约 08 §8.9.6 通道失败兜底）：
  /// 不静默丢消息，也不恢复第二套界面。
  static Future<bool> show({
    required String body,
    String? displayName,
    String? eyebrow,
    List<String> emotions = const <String>[],
    String? chipText,
    VoidCallback? onDismissed,
  }) async {
    final String text = body.trim();
    if (text.isEmpty) return false;
    final OverlayState? overlay =
        AppRuntimeContainer.instance.rootNavigatorKey.currentState?.overlay;
    if (overlay == null || !overlay.mounted) return false;

    final SpeakCardMeasured? measured = await _measure(text, chipText);
    if (measured == null) {
      AppLogger.instance.w('应用内说话卡 measure 不可用，改投系统通知', tag: LogTag.ui);
      return false;
    }

    if (!overlay.mounted) return false;
    dismiss();

    final SpeakCardContent content = SpeakCardContent(
      body: text,
      displayName: (displayName != null && displayName.trim().isNotEmpty)
          ? displayName.trim()
          : PartnerCopy.name,
      eyebrow: eyebrow ?? '',
      emotions: emotions,
      themeColors: PresentThemeColors.fromCurrent(),
      figureAnimPath: _figureAnimPath(),
      figureStillPath: _figureStillPath(),
      fontScale: _fontScale(),
      chipText: chipText,
    );

    // 插入 Flutter 视图不等于原生卡可用。每张卡只交付一次真实绑定结果。
    final ready = Completer<bool>();
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (BuildContext context) => _SpeakCardEntry(
        key: cardKey,
        content: content,
        initial: measured,
        onReady: () {
          if (identical(_entry, entry) && !ready.isCompleted) {
            ready.complete(true);
            _pending = null;
          }
        },
        onClosed: () {
          if (!identical(_entry, entry)) return;
          dismiss();
          onDismissed?.call();
        },
      ),
    );
    overlay.insert(entry);
    _entry = entry;
    _pending = ready;
    return ready.future.timeout(const Duration(seconds: 3), onTimeout: () {
      if (identical(_entry, entry)) dismiss();
      return false;
    });
  }

  /// 只读取证读数：卡片是否在屏 / 被触碰 / 滚到哪，以及贴边小宠是否已收起。
  ///
  /// 真源全在原生侧（滚动量只有原生视图知道，小宠收起状态只有浮窗实例知道），
  /// 这里只把读数搬回来，**不改任何状态**。原生通道不可用时返回 null，调用方必须
  /// 与「卡片没上屏」分开报，不许把两者混成一个 false。
  static Future<Map<Object?, Object?>?> probeState() async {
    try {
      return await const MethodChannel(SpeakCardProtocol.hostChannel)
          .invokeMapMethod<Object?, Object?>(
        SpeakCardProtocol.hostStateMethod,
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 收起当前展示的说话卡。
  static void dismiss() {
    final OverlayEntry? current = _entry;
    _entry = null;
    final pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) pending.complete(false);
    // insert 后、下一帧 mount 前也可能被下一张替换。
    current?.remove();
  }

  /// 上屏前的纯几何预算；原生侧不可用时返回 null（调用方走通知兜底）。
  static Future<SpeakCardMeasured?> _measure(String body, String? chipText) async {
    final FlutterView? view = WidgetsBinding.instance.platformDispatcher.implicitView;
    final double dpr = view?.devicePixelRatio ?? 3;
    final Size physical = view?.physicalSize ?? const Size(1080, 1920);
    try {
      final Map<Object?, Object?>? raw =
          await const MethodChannel(SpeakCardProtocol.hostChannel)
              .invokeMapMethod<Object?, Object?>('measure', <String, Object?>{
        'screenWidthDp': physical.width / dpr,
        'screenHeightDp': physical.height / dpr,
        'density': dpr,
        'body': body,
        'chipText': chipText,
      });
      if (raw == null) return null;
      return SpeakCardMeasured.fromMap(raw, dpr);
    } on PlatformException catch (error) {
      AppLogger.instance.w('应用内说话卡 measure 抛错 code=${error.code}', tag: LogTag.ui);
      return null;
    } on MissingPluginException {
      // 纯 Dart 单测环境没有原生平台视图。
      return null;
    }
  }

  static String? _figureAnimPath() {
    final LoadedPack? pack =
        AppRuntimeContainer.instance.presenceCoordinator?.pack;
    if (pack == null) return null;
    return PackProjection.slotAssetKeys(pack)['idle'];
  }

  static String? _figureStillPath() =>
      AppRuntimeContainer.instance.presenceCoordinator?.pack?.avatarPath;

  static double _fontScale() {
    final double scale =
        WidgetsBinding.instance.platformDispatcher.textScaleFactor;
    return scale <= 0 ? 1 : scale;
  }
}
/// 一次说话的全部入参（Dart 侧的只读副本，原样交给 Kotlin 组 SpeakCardSpec）。
@immutable
class SpeakCardContent {
  const SpeakCardContent({
    required this.body,
    required this.displayName,
    required this.eyebrow,
    required this.emotions,
    required this.themeColors,
    required this.figureAnimPath,
    required this.figureStillPath,
    required this.fontScale,
    this.chipText,
  });

  final String body;
  final String displayName;
  final String eyebrow;
  final List<String> emotions;
  final Map<String, String> themeColors;
  final String? figureAnimPath;
  final String? figureStillPath;
  final double fontScale;

  /// 日程胶囊文字（可选；为空则不画分隔线与胶囊）。
  final String? chipText;

  /// bind 的入参；contentRows 传 0 表示由原生按文字宽度估行数。
  Map<String, Object?> toBindArgs() => <String, Object?>{
        'displayName': displayName,
        'eyebrow': eyebrow,
        'body': body,
        'emotions': emotions,
        'actions': const <Object?>[],
        'themeColors': themeColors,
        'figureAnimPath': figureAnimPath,
        'figureStillPath': figureStillPath,
        'fontScale': fontScale,
        'chipText': chipText,
      };
}

/// 原生回报的尺寸与命中区（像素，窗口坐标；逻辑像素由 density 换算）。
@immutable
class SpeakCardMeasured {
  const SpeakCardMeasured({
    required this.widthPx,
    required this.heightPx,
    required this.cardTopOffsetPx,
    required this.density,
    required this.rects,
  });

  factory SpeakCardMeasured.fromMap(Map<Object?, Object?> raw, double fallbackDensity) {
    final double density = (raw['density'] as num?)?.toDouble() ?? fallbackDensity;
    final List<Rect> rects = <Rect>[];
    final Object? rawRects = raw['rects'];
    if (rawRects is List) {
      for (final Object? item in rawRects) {
        if (item is! Map) continue;
        final double left = (item['left'] as num?)?.toDouble() ?? 0;
        final double top = (item['top'] as num?)?.toDouble() ?? 0;
        final double right = (item['right'] as num?)?.toDouble() ?? 0;
        final double bottom = (item['bottom'] as num?)?.toDouble() ?? 0;
        if (right <= left || bottom <= top) continue;
        rects.add(Rect.fromLTRB(left / density, top / density, right / density, bottom / density));
      }
    }
    return SpeakCardMeasured(
      widthPx: (raw['widthPx'] as num?)?.toDouble() ?? 0,
      heightPx: (raw['heightPx'] as num?)?.toDouble() ?? 0,
      cardTopOffsetPx: (raw['cardTopOffsetPx'] as num?)?.toDouble() ?? 0,
      density: density <= 0 ? fallbackDensity : density,
      rects: rects,
    );
  }

  final double widthPx;
  final double heightPx;
  final double cardTopOffsetPx;
  final double density;
  final List<Rect> rects;

  double get widthLogical => widthPx / density;
  double get heightLogical => heightPx / density;

  /// 破框区高度：窗口顶比卡片上沿高出这一段（立绘上半截画在这里）。
  double get figureZoneLogical => cardTopOffsetPx / density;
}

/// 一块正在展示的说话卡。
///
/// 自有状态只有三样：原生回报的宽高、命中区矩形、通道句柄。
/// 其余（计时、滚动、行吸附）全在原生视图里，这里不复制一份。
class _SpeakCardEntry extends StatefulWidget {
  const _SpeakCardEntry({
    super.key,
    required this.content,
    required this.initial,
    required this.onClosed,
    required this.onReady,
  });

  final SpeakCardContent content;
  final SpeakCardMeasured initial;
  final VoidCallback onClosed;
  final VoidCallback onReady;

  @override
  State<_SpeakCardEntry> createState() => _SpeakCardEntryState();
}

class _SpeakCardEntryState extends State<_SpeakCardEntry>
    with WidgetsBindingObserver {
  late SpeakCardMeasured _measured = widget.initial;
  MethodChannel? _channel;
  bool _closed = false;
  bool _bound = false;
  late ({double width, double height, double available, double scale}) _area;

  Map<String, double> get _layoutArgs => {
    'screenWidthDp': _area.width,
    'screenHeightDp': _area.height,
    'availableHeightDp': _area.available,
    'fontScale': _area.scale,
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final media = MediaQuery.of(context);
    final top = media.padding.top + AppTopBarGeometry.barHeight + AppSpacing.sm;
    final bottom = math.max(media.padding.bottom, media.viewInsets.bottom);
    final next = (
      width: math.max(1.0, media.size.width - media.padding.horizontal),
      height: media.size.height,
      available: math.max(1.0, media.size.height - top - bottom),
      scale: media.textScaler.scale(16) / 16,
    );
    if (_bound && next == _area) return;
    _area = next;
    if (_bound) unawaited(_relayout());
  }

  Future<void> _relayout() async {
    final area = _area;
    try {
      final raw = await _channel?.invokeMapMethod<Object?, Object?>(
        'relayout', _layoutArgs,
      );
      if (mounted && area == _area) _apply(raw);
    } on PlatformException catch (error) {
      AppLogger.instance.w('说话卡窗口调整失败 code=${error.code}', tag: LogTag.ui);
    } on MissingPluginException {
      _close();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppRuntimeContainer.instance.presenceCoordinatorNotifier
        .addListener(_onPresenceChanged);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    AppRuntimeContainer.instance.presenceCoordinatorNotifier
        .removeListener(_onPresenceChanged);
    _channel?.setMethodCallHandler(null);
    _channel = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 应用退到后台立即收起（契约 08 §8.9.6「自动消失」）。
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      _close();
    }
  }

  void _onPresenceChanged() {
    final PresenceCoordinator? coordinator =
        AppRuntimeContainer.instance.presenceCoordinator;
    if (coordinator == null) return;
    // 进入完整对话页或快聊页立即收起；用户在别的标签页之间切换时卡片保留。
    if (coordinator.fullPageVisible || coordinator.quickOverlayVisible) {
      _close();
    }
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    widget.onClosed();
  }

  void _onPlatformViewCreated(int id) {
    final MethodChannel channel = MethodChannel(
      SpeakCardProtocol.viewChannelPrefix + id.toString(),
    );
    channel.setMethodCallHandler(_handleNativeCall);
    _channel = channel;
    _bind();
  }

  Future<void> _bind() async {
    final MethodChannel? channel = _channel;
    if (channel == null) return;
    try {
      final area = _area;
      final raw = await channel.invokeMapMethod<Object?, Object?>(
        'bind',
        <String, Object?>{...widget.content.toBindArgs(), ..._layoutArgs},
      );
      if (!mounted || _closed) return;
      if (raw == null) {
        _close();
        return;
      }
      _apply(raw);
      if (_measured.widthPx <= 0 || _measured.heightPx <= 0) {
        _close();
        return;
      }
      _bound = true;
      widget.onReady();
      if (_area != area) await _relayout();
    } on PlatformException catch (error) {
      AppLogger.instance.w('应用内说话卡 bind 失败 code=${error.code}', tag: LogTag.ui);
      // 绑不上就没有卡片可看：收起并让调用方走通知兜底。
      _close();
    } on MissingPluginException {
      _close();
    }
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onMetrics':
        final Object? args = call.arguments;
        if (args is Map) _apply(args);
      case 'onDismiss':
        _close();
      case 'onOpenPartner':
        await _openPartner();
      case 'onAction':
        // 应用内态按契约不带动作行；真出现也要走同一条回对话链路，不吞掉用户点击。
        await _openPartner();
    }
    return;
  }

  void _apply(Map<Object?, Object?>? raw) {
    if (raw == null || !mounted) return;
    setState(() {
      _measured = SpeakCardMeasured.fromMap(raw, _measured.density);
    });
  }

  /// 轻点卡片、名牌耳、立绘、正文都是「找她」：先清空内层压栈页再回完整对话页。
  Future<void> _openPartner() async {
    _close();
    try {
      await shellPop();
    } catch (_) {
      // 内层退栈失败不阻断后续切回对话页。
    }
    try {
      final bool navigated = await shellNavigate('conversation', push: false);
      if (!navigated) home_shell_drafts.openFullConversationFromNative('');
    } catch (_) {
      // 导航异常不影响根 Overlay 已完成的收起。
    }
  }

  @override
  Widget build(BuildContext context) {
    final MediaQueryData media = MediaQuery.of(context);
    // 定位只认**窗口顶**：顶栏下沿再下 8dp 就是窗口顶，卡片上沿由破框区高推出来。
    //
    // 反过来把「卡片上沿」对齐到顶栏、再往上减破框区，会让窗口顶变成负数：立绘上半截
    // 连同整块破框区被顶进系统状态栏与顶栏，压住顶栏右侧控件。窗口顶是唯一基准。
    final double topBarBottom = media.padding.top + AppTopBarGeometry.barHeight;
    final double top = topBarBottom + AppSpacing.sm;
    return Positioned(
      left: media.padding.left + (_area.width - _measured.widthLogical) / 2,
      top: top,
      width: _measured.widthLogical,
      height: _measured.heightLogical,
      child: _SpeakCardHitTestBox(
        rects: _measured.rects,
        fallback: Rect.fromLTWH(
          0,
          _measured.figureZoneLogical,
          _measured.widthLogical,
          _measured.heightLogical - _measured.figureZoneLogical,
        ),
        child: AndroidView(
          viewType: SpeakCardProtocol.viewType,
          creationParams: <String, Object?>{
            ...widget.content.toBindArgs(),
            ..._layoutArgs,
          },
          creationParamsCodec: const StandardMessageCodec(),
          onPlatformViewCreated: _onPlatformViewCreated,
          hitTestBehavior: PlatformViewHitTestBehavior.opaque,
        ),
      ),
    );
  }
}

/// 命中测试壳：只有卡片矩形 ∪ 名牌耳矩形 ∪ 立绘墨迹矩形之内才命中。
///
/// 矩形之外的触摸返回 false，事件继续下传给下面的页面——不依赖
/// PlatformViewHitTestBehavior 的默认语义（默认语义会把整块矩形都吃掉）。
class _SpeakCardHitTestBox extends SingleChildRenderObjectWidget {
  const _SpeakCardHitTestBox({
    required this.rects,
    required this.fallback,
    super.child,
  });

  final List<Rect> rects;
  final Rect fallback;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderSpeakCardHitTest(rects: rects, fallback: fallback);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSpeakCardHitTest renderObject,
  ) {
    renderObject
      ..rects = rects
      ..fallback = fallback;
  }
}

/// 命中判定（纯函数，供单测直接验证，不依赖平台视图）。
///
/// 原生还没回报矩形时（首帧）只认卡片矩形：宁可少吞一点，也不能挡住下面的页面。
@visibleForTesting
bool speakCardHitTestContains({
  required List<Rect> rects,
  required Rect fallback,
  required Offset position,
}) {
  if (rects.isEmpty) return fallback.contains(position);
  for (final Rect rect in rects) {
    if (rect.contains(position)) return true;
  }
  return false;
}

class _RenderSpeakCardHitTest extends RenderProxyBox {
  _RenderSpeakCardHitTest({required this.rects, required this.fallback});

  List<Rect> rects;
  Rect fallback;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!speakCardHitTestContains(
      rects: rects,
      fallback: fallback,
      position: position,
    )) {
      return false;
    }
    return super.hitTest(result, position: position);
  }
}
