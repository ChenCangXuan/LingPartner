/// 悬浮窗陪伴状态的控制面：三态 + 临时露面 + 召回。
///
/// 这一层只做三件事：
/// 1. 把原生侧的陪伴快照翻译成 Dart 侧可判定的状态（[OverlayPresenceState]）；
/// 2. 给界面一个稳定的入口改状态（[OverlayPresenceController.setPresence] /
///    [OverlayPresenceController.recall] /
///    [OverlayPresenceController.setTempPeekOnMessage]）；
/// 3. 给触达侧一个**唯一**的气泡闸门判据（[OverlayPresenceController.blocksBubbles]）。
///
/// ## 为什么闸门不读 visible
///
/// 「安静待着」时悬浮窗**是可见的**（人还在屏边），但它不该弹气泡；
/// 「先躲起来」时窗口不可见，可临时露面那几秒又该弹。用 visible 推导闸门，
/// 这两种情形必然错一个。所以闸门只按模式与临时露面标志算（见 [blocksBubbles]），
/// visible 只用于界面呈现。
///
/// ## 引擎不可用时的姿态
///
/// 通道层拿不到 Service 属于常态（旧包、未装插件的纯 Dart 测试）。此时
/// 一律按 R3 的 fail-closed 快照回落：陪在屏边、无到期时刻、不临时露面、
/// 不认为自己可见。**不猜「上次是什么状态」**：猜错会变成永久静音或永久弹窗。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

import '../core/logging/app_logger.dart';

/// 悬浮窗的四种陪伴状态。
///
/// [wireName] 是与原生侧约定的传输值，**不要改**：原生侧按它落盘与比较。
/// [label] 与 [description] 是给用户看的闭集文案，界面只引用这里，不另写字面量。
enum OverlayPresenceMode {
  /// 常驻屏边，可以弹气泡（默认态）。
  companion(wireName: 'companion', label: '陪在屏边', description: '伙伴留在屏边，可以弹气泡'),

  /// 人还在屏边，但暂不弹气泡。
  quiet(wireName: 'quiet', label: '安静待着', description: '人在屏边，暂不弹气泡'),

  /// 收起一段时间，到点自己回来。
  hiddenTimed(
    wireName: 'hiddenTimed',
    label: '先躲起来',
    description: '悬浮窗收起，有消息可临时露面',
  ),

  /// 一直收起来，只能被叫回来。
  hiddenManual(
    wireName: 'hiddenManual',
    label: '关闭悬浮窗',
    description: '仅走通知提醒，随时可叫回',
  );

  const OverlayPresenceMode({
    required this.wireName,
    required this.label,
    required this.description,
  });

  /// 与原生侧约定的传输值。
  final String wireName;

  /// 用户可见的模式名（闭集）。
  final String label;

  /// 用户可见的一句话说明（闭集）。
  final String description;

  /// 是否处于收起状态（先躲起来 / 关闭悬浮窗）。
  bool get isHidden =>
      this == OverlayPresenceMode.hiddenTimed ||
      this == OverlayPresenceMode.hiddenManual;

  /// 传输值转模式；未知值回落到 [companion]（旧包多发一个值时不当成故障）。
  static OverlayPresenceMode fromWire(String? raw) {
    for (final OverlayPresenceMode mode in values) {
      if (mode.wireName == raw) return mode;
    }
    return OverlayPresenceMode.companion;
  }
}

/// 某一刻的陪伴快照（与原生侧的五键一一对应）。
///
/// 字段顺序与五键一致：mode / untilEpochMs / allowTempPeekOnMessage /
/// tempPeekActive / visible。**不要加第六个字段**：多一个键就要改原生侧与
/// 两侧的序列化，而这一版只需要这五个。
@immutable
class OverlayPresenceState {
  const OverlayPresenceState({
    required this.mode,
    this.untilEpochMs,
    this.allowTempPeekOnMessage = false,
    this.tempPeekActive = false,
    this.visible = false,
  });

  /// 引擎不可用时的安全默认（R3 的 fail-closed 快照）。
  static const OverlayPresenceState initial = OverlayPresenceState(
    mode: OverlayPresenceMode.companion,
  );

  /// 当前模式。
  final OverlayPresenceMode mode;

  /// 到期时刻；null 表示不按时间归位（陪在屏边 / 关闭悬浮窗）。
  final DateTime? untilEpochMs;

  /// 收起期间来消息是否允许临时露面。
  final bool allowTempPeekOnMessage;

  /// 此刻是否正处在一次临时露面里。
  final bool tempPeekActive;

  /// 原生侧此刻是否认为悬浮窗可见（**只用于呈现，不参与闸门**）。
  final bool visible;

  /// 是否处于收起状态。
  bool get isHidden => mode.isHidden;

  /// 到期时刻的呈现文案：有到期时刻给「至 HH:mm」，没有给空串。
  String get untilLabel {
    final DateTime? until = untilEpochMs;
    if (until == null) return '';
    final DateTime local = until.toLocal();
    final String hh = local.hour.toString().padLeft(2, '0');
    final String mm = local.minute.toString().padLeft(2, '0');
    return '至 $hh:$mm';
  }

  /// 从原生快照构造。缺键、类型不符、传 null 都按安全默认处理，不抛。
  factory OverlayPresenceState.fromMap(Map<Object?, Object?>? map) {
    if (map == null) return initial;
    final Object? rawMode = map['mode'];
    return OverlayPresenceState(
      mode: OverlayPresenceMode.fromWire(rawMode is String ? rawMode : null),
      untilEpochMs: _readEpochMs(map['untilEpochMs']),
      allowTempPeekOnMessage: map['allowTempPeekOnMessage'] == true,
      tempPeekActive: map['tempPeekActive'] == true,
      visible: map['visible'] == true,
    );
  }

  /// 只有数字型能当毫秒时间戳；字符串给一次容错解析，其它一律当没有。
  static DateTime? _readEpochMs(Object? raw) {
    if (raw is num) {
      return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
    }
    if (raw is String) {
      final int? parsed = int.tryParse(raw);
      if (parsed != null) {
        return DateTime.fromMillisecondsSinceEpoch(parsed);
      }
    }
    return null;
  }

  /// 回写五键（与 [OverlayPresenceState.fromMap] 对称，且只这五个键）。
  Map<String, Object?> toMap() => <String, Object?>{
    'mode': mode.wireName,
    'untilEpochMs': untilEpochMs?.millisecondsSinceEpoch,
    'allowTempPeekOnMessage': allowTempPeekOnMessage,
    'tempPeekActive': tempPeekActive,
    'visible': visible,
  };

  /// 局部改值。[clearUntil] 用于把到期时刻显式清成 null（copyWith 的 null 是「不改」）。
  OverlayPresenceState copyWith({
    OverlayPresenceMode? mode,
    DateTime? untilEpochMs,
    bool clearUntil = false,
    bool? allowTempPeekOnMessage,
    bool? tempPeekActive,
    bool? visible,
  }) {
    return OverlayPresenceState(
      mode: mode ?? this.mode,
      untilEpochMs: clearUntil ? null : (untilEpochMs ?? this.untilEpochMs),
      allowTempPeekOnMessage:
          allowTempPeekOnMessage ?? this.allowTempPeekOnMessage,
      tempPeekActive: tempPeekActive ?? this.tempPeekActive,
      visible: visible ?? this.visible,
    );
  }

  @override
  String toString() {
    final String modeWire = mode.wireName;
    final int? untilMs = untilEpochMs?.millisecondsSinceEpoch;
    return 'OverlayPresenceState(mode=$modeWire, untilEpochMs=$untilMs, '
        'allowTempPeekOnMessage=$allowTempPeekOnMessage, '
        'tempPeekActive=$tempPeekActive, visible=$visible)';
  }
}

/// 悬浮窗陪伴状态的控制器：一个进程一份，界面与触达侧都读同一份。
///
/// 构造时可注入 [MethodChannel]：纯 Dart 单测用假通道，不需要真引擎。
class OverlayPresenceController with WidgetsBindingObserver {
  OverlayPresenceController({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName) {
    // 通道与绑定都可能还不存在（纯 Dart 单测、极早期启动），两处都按「先挂不上」处理。
    try {
      _channel.setMethodCallHandler(_handleNativeCall);
    } catch (_) {
      // 没有二进制信使：忽略。start() 之后仍会尝试拉快照。
    }
    _attachObserver();
  }

  /// 与原生侧约定的通道名。
  static const String channelName = 'com.dshpartner/overlay_control';

  static const String _logTag = 'overlay-presence';

  final MethodChannel _channel;

  /// 由根界面处理跳转，通道负责消费原生请求。
  VoidCallback? onOpenSettings;

  /// 当前快照。界面用 [listenable] 订阅，不要直接改这个 notifier 的值。
  final ValueNotifier<OverlayPresenceState> state =
      ValueNotifier<OverlayPresenceState>(OverlayPresenceState.initial);

  /// 只读监听入口（界面与触达侧订阅它）。
  ValueListenable<OverlayPresenceState> get listenable => state;

  /// 当前快照的同步读法。
  OverlayPresenceState get value => state.value;

  bool _observing = false;
  bool _starting = false;

  /// 此刻是否应当**拦下**悬浮气泡（契约 R7 的唯一闸门判据）。
  ///
  /// 严格按模式与临时露面标志算：
  /// 安静待着 → 拦；关闭悬浮窗 → 拦；先躲起来 → 除非正临时露面否则拦。
  ///
  /// **禁止用 visible 推导**：安静待着时窗口可见却不该弹，先躲起来时窗口不可见
  /// 却可能正在临时露面，两者都会被 visible 判反。
  bool get blocksBubbles {
    final OverlayPresenceState current = state.value;
    switch (current.mode) {
      case OverlayPresenceMode.quiet:
      case OverlayPresenceMode.hiddenManual:
        return true;
      case OverlayPresenceMode.hiddenTimed:
        return !current.tempPeekActive;
      case OverlayPresenceMode.companion:
        return false;
    }
  }

  /// 拉一次原生快照。引擎不可用时回落到安全默认（R3 fail-closed）。
  Future<OverlayPresenceState> snapshot() async {
    final OverlayPresenceState? next = await _invokeSnapshot('snapshot');
    if (next != null) return next;
    return _applyState(OverlayPresenceState.initial);
  }

  /// 切到某个模式；[durationMinutes] 只对按时归位的模式有意义。
  ///
  /// 原生侧在同一个回包里给出刷新后的快照，所以这里不必再单独拉一次；
  /// 万一回包不是快照，再补一次 [snapshot]。
  Future<OverlayPresenceState> setPresence(
    OverlayPresenceMode mode, {
    int? durationMinutes,
  }) async {
    final OverlayPresenceState? next = await _invokeSnapshot(
      'setPresence',
      <String, Object?>{
        'mode': mode.wireName,
        'durationMinutes': durationMinutes,
      },
    );
    if (next != null) return _settle(next, mode);
    return snapshot();
  }

  /// 叫回屏边（解除安静 / 收起）。
  Future<OverlayPresenceState> recall() async {
    final OverlayPresenceState? next = await _invokeSnapshot('recall');
    if (next != null) return _settle(next, OverlayPresenceMode.companion);
    return snapshot();
  }

  /// An explicit read for settings that does not turn an unavailable service
  /// into a seemingly successful companion state. Dispatch uses [snapshot].
  Future<OverlayPresenceState?> readForSettings() =>
      _readReportedSettingsState('snapshot');

  /// Ask the same native command as the ordinary controller. A null reply
  /// means the settings screen must not say the requested state was applied.
  Future<OverlayPresenceState?> requestQuietForSettings(int? minutes) =>
      minutes == null
      ? _readReportedSettingsState('recall')
      : _readReportedSettingsState('setPresence', <String, Object?>{
          'mode': OverlayPresenceMode.quiet.wireName,
          'durationMinutes': minutes,
        });

  Future<OverlayPresenceState?> _readReportedSettingsState(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>(
        method,
        arguments,
      );
      if (raw == null ||
          raw.length != 5 ||
          !raw.containsKey('untilEpochMs') ||
          !OverlayPresenceMode.values.any(
            (mode) => mode.wireName == raw['mode'],
          ) ||
          raw['allowTempPeekOnMessage'] is! bool ||
          raw['tempPeekActive'] is! bool ||
          raw['visible'] is! bool) {
        return null;
      }
      final until = raw['untilEpochMs'];
      if (until != null && until is! int) return null;
      // Native presenceChanged owns the process state. Polling or an
      // older command reply must not overrule a later native push.
      return asReportedSettingsState(OverlayPresenceState.fromMap(raw));
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  /// This five-field shape is the native service's documented fail-closed
  /// sentinel. A real but indistinguishable snapshot is unknown, not success.
  static OverlayPresenceState? asReportedSettingsState(
    OverlayPresenceState next,
  ) {
    if (next.mode == OverlayPresenceMode.companion &&
        next.untilEpochMs == null &&
        !next.allowTempPeekOnMessage &&
        !next.tempPeekActive &&
        !next.visible) {
      return null;
    }
    return next;
  }

  /// 设置「收起期间来消息是否临时露面」。
  ///
  /// 引擎不可用时只更新本地开关值：开关要如实反映用户刚做的选择，
  /// 模式仍以原生快照为准，不在这里伪造模式变化。
  Future<OverlayPresenceState> setTempPeekOnMessage(bool enabled) async {
    final OverlayPresenceState? next = await _invokeSnapshot(
      'setTempPeekOnMessage',
      <String, Object?>{'enabled': enabled},
    );
    if (next != null && next.allowTempPeekOnMessage == enabled) return next;
    if (next != null) return snapshot();
    return _applyState(state.value.copyWith(allowTempPeekOnMessage: enabled));
  }

  /// 打开系统里本应用的悬浮窗权限页（拿不到引擎时静默放弃）。
  Future<void> openOverlaySettings() async {
    try {
      await _channel.invokeMethod<void>('openOverlaySettings');
    } on PlatformException catch (error) {
      AppLogger.instance.w('打开悬浮窗设置失败 code=${error.code}', tag: _logTag);
    } on MissingPluginException {
      AppLogger.instance.w('打开悬浮窗设置失败：引擎不可用', tag: _logTag);
    }
  }

  /// 读取并清零原生侧「从悬浮窗菜单点了设置」的待办标志。
  ///
  /// 返回 true 表示这次唤醒该把用户送进设置页；false 包含「引擎不可用」。
  Future<bool> consumeOpenSettingsRequest() async {
    try {
      final bool? requested = await _channel.invokeMethod<bool>(
        'consumeOpenSettingsRequest',
      );
      return requested ?? false;
    } on PlatformException catch (error) {
      AppLogger.instance.w('读取悬浮窗设置请求失败 code=${error.code}', tag: _logTag);
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 幂等启动：挂生命周期观察者并拉一次初始快照。页面 initState 调它即可。
  Future<void> start() async {
    _attachObserver();
    if (_starting) return;
    _starting = true;
    try {
      final OverlayPresenceState snap = await snapshot();
      if (AppLogger.instance.storage.isAvailable) {
        AppLogger.instance.i(
          '悬浮窗三态初始配置 mode=${snap.mode.wireName} '
          'tempPeek=${snap.allowTempPeekOnMessage} '
          'tempPeekActive=${snap.tempPeekActive} '
          'visible=${snap.visible} blocksBubbles=$blocksBubbles',
          tag: _logTag,
        );
      }
    } finally {
      _starting = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    unawaited(_maybeOpenSettingsFromOverlay());
  }

  /// 注销观察者并释放状态。
  ///
  /// [WidgetsBindingObserver] 本身没有 dispose，所以这里不加 override。
  void dispose() {
    if (_observing) {
      try {
        WidgetsBinding.instance.removeObserver(this);
      } catch (_) {
        // 绑定已经拆掉：无需再注销。
      }
      _observing = false;
    }
    state.dispose();
  }

  /// 回到前台时先问原生侧「是不是从悬浮窗菜单点了设置」。
  Future<void> _maybeOpenSettingsFromOverlay() async {
    final bool requested = await consumeOpenSettingsRequest();
    if (!requested) return;
    onOpenSettings?.call();
  }

  void _attachObserver() {
    if (_observing) return;
    try {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    } catch (_) {
      // 还没有绑定（纯 Dart 单测）：start() 会再试一次。
    }
  }

  /// 写方法的回包与请求模式不符时，补拉一次真实快照。
  ///
  /// 原生侧现在先落地再回包；这里只兜底并发竞态，免得设置页停在上一次的状态。
  Future<OverlayPresenceState> _settle(
    OverlayPresenceState reply,
    OverlayPresenceMode expected,
  ) async {
    if (reply.mode == expected) return reply;
    return snapshot();
  }

  /// 发一个「回包是快照」的方法调用；失败或回包不是 Map 都返回 null。
  Future<OverlayPresenceState?> _invokeSnapshot(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    try {
      final Map<String, dynamic>? raw = await _channel
          .invokeMapMethod<String, dynamic>(method, arguments);
      if (raw == null) return null;
      return _applyMap(raw);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 原生推来的两类请求。
  ///
  /// - `presenceChanged`：只刷新状态，**不回调 snapshot**，否则一次状态变化会变成
  ///   一次往返风暴。
  /// - `openSettingsRequested`：从悬浮窗菜单点了「详细设置」。App 已在前台时
  ///   SINGLE_TOP 不会触发新的 onResume，靠生命周期等不到，所以原生直接推；
  ///   这里再走一次 consume（清零），后台那条 onResume 兜底也就不会重复推页。
  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method == 'presenceChanged') {
      final Object? arguments = call.arguments;
      if (arguments is Map) {
        _applyMap(arguments);
      }
      return null;
    }
    if (call.method == 'openSettingsRequested') {
      unawaited(_maybeOpenSettingsFromOverlay());
      return null;
    }
    throw MissingPluginException('未约定的原生调用：${call.method}');
  }

  OverlayPresenceState _applyMap(Map<Object?, Object?> raw) =>
      _applyState(OverlayPresenceState.fromMap(raw));

  OverlayPresenceState _applyState(OverlayPresenceState next) {
    final OverlayPresenceState prev = state.value;
    state.value = next;
    if (AppLogger.instance.storage.isAvailable &&
        (prev.mode != next.mode ||
            prev.allowTempPeekOnMessage != next.allowTempPeekOnMessage ||
            prev.tempPeekActive != next.tempPeekActive)) {
      AppLogger.instance.i(
        '悬浮窗三态配置更新 mode=${next.mode.wireName} '
        'tempPeek=${next.allowTempPeekOnMessage} '
        'tempPeekActive=${next.tempPeekActive} '
        'visible=${next.visible} blocksBubbles=$blocksBubbles',
        tag: _logTag,
      );
    }
    return next;
  }
}

/// 进程内唯一实例：设置页与触达侧都读它，不另建。
final OverlayPresenceController overlayPresenceController =
    OverlayPresenceController();

/// App 侧的幂等启动入口：页面 initState 调一次即可，重复调用只多拉一次快照。
Future<void> ensureOverlayPresenceListening() =>
    overlayPresenceController.start();
