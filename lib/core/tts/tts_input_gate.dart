/// 输入活动闸门（契约 `08` §8.20.2「输入让路」）。
///
/// 只做判定与计时，不碰音频、不碰 Widget、不碰设置。门面
/// `tts_read_aloud_controller.dart` 与它之间只有「抑制 / 解除」这一根线。
///
/// ## 为什么需要两层信号
///
/// Flutter 3.47.7 的 `TextField.onChanged` 只在文本真的变化时触发，且只从
/// IME 的两条用户路径进来；程序写入（引用插入、草稿回填、补全、发送清空）
/// 走 `_didChangeTextEditingValue`，完全不碰它。所以：
///
/// - `onChanged` → [noteUserEdit]：用户真的改了正文；
/// - 控制器监听里 `value.composing.isValid` → [noteUserEdit](`composing: true`)：
///   语音输入法的组合态（可能只改组合标记、正文没变）。
///
/// 只看选区或焦点都不算输入：快聊浮窗会主动聚焦输入框，把焦点当输入会让
/// 朗读长期不响。
///
/// ## 三样账
///
/// 1. **面登记**：`surfaceId → {alive, sessionId}`。页面出现登记、切会话更新、
///    销毁注销。没有它，页面已消失仍会补播。
/// 2. **面代次 epoch**：每次登记或注销自增。挂起时记下当时 epoch，补播前比对，
///    过期不复活。
/// 3. **活动面唯一**：只有当前活动面的失焦 / 注销才解除抑制；别的面注销不影响
///    当前抑制（否则快聊浮窗收起会把整页的输入抑制一起清掉）。
///
/// ## 双档静默门槛
///
/// 语音输入整句停顿常到 1–3 秒，提交后还会回改标点；键盘相邻按键远低于 1 秒。
/// 单档要么打断语音用户，要么让键盘用户等太久。判错的代价只是多等 2.5 秒，
/// 不会不播。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../logging/app_logger.dart';
import 'tts_event_codes.dart';

/// 普通输入的静默门槛（键盘为主）。
const Duration kTypingSilenceWindow = Duration(milliseconds: 3500);

/// 语音优先模式的静默门槛。
const Duration kVoiceSilenceWindow = Duration(milliseconds: 6000);

/// 最近多久内出现过语音信号才算「语音优先」。
const Duration kVoiceSignalMemory = Duration(seconds: 15);

/// 静默超过这个时长视为输入时段结束（毒化标记清零）。
const Duration kEpisodeIdleEnd = Duration(seconds: 30);

/// 单次编辑增量达到这个字符数即视作语音回填（整句/整段一次到位）。
const int kVoiceDeltaChars = 3;

/// 组合态下最多重排几次静默计时。
///
/// 组合态期间一律不试播，但输入法若卡在组合态又不再发事件，无限重排等于
/// 「永远不播」。两次窗口（约 12 秒无任何输入事件）之后按时段结束处理。
const int kMaxComposingRearms = 2;

/// 带监听者计数的抑制态。
///
/// 为什么需要计数：闸门是进程级单例，而计时器只有「有人等它解除」时才有意义。
/// 没人订阅时仍排一个 3.5 秒的计时器，等于给每个碰到输入框的测试留一颗
/// 未引爆的定时炸弹（组件测试结束时会被判成 timersPending）。
class _SuppressedNotifier extends ValueNotifier<bool> {
  _SuppressedNotifier() : super(false);

  final Set<VoidCallback> _listeners = <VoidCallback>{};

  /// 第一个订阅者到位时回调（闸门用它补排计时器）。
  void Function()? onFirstListener;

  /// 是否有订阅者（门面初始化后会有一个）。
  bool get hasAnyListener => _listeners.isNotEmpty;

  @override
  void addListener(VoidCallback listener) {
    final bool first = _listeners.isEmpty;
    _listeners.add(listener);
    super.addListener(listener);
    if (first) onFirstListener?.call();
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
    super.removeListener(listener);
  }

  /// 仅单测用：清空监听者集合，避免 dispose 后残留计数。
  void clearListeners() => _listeners.clear();
}

/// 一个输入面的登记状态。
class _SurfaceState {
  bool alive = false;
  int epoch = 0;
  String? sessionId;
}

/// 输入活动闸门（进程级单例，三端共用）。
class TtsInputGate {
  TtsInputGate({
    this.typingWindow = kTypingSilenceWindow,
    this.voiceWindow = kVoiceSilenceWindow,
    this.voiceSignalMemory = kVoiceSignalMemory,
    this.episodeIdleEnd = kEpisodeIdleEnd,
  }) {
    _suppressed.onFirstListener = _onFirstListener;
  }

  /// 全局单例。三端与门面都从这里取。
  static final TtsInputGate shared = TtsInputGate();

  /// 普通输入的静默门槛。
  final Duration typingWindow;

  /// 语音优先模式的静默门槛。
  final Duration voiceWindow;

  /// 语音信号记忆窗口。
  final Duration voiceSignalMemory;

  /// 时段空闲结束门槛。
  final Duration episodeIdleEnd;

  /// 时段结束时回调，参数是结束原因（`focusLost` / `submitted` /
  /// `surfaceGone` / `idleEnd` / `manualStop` / `dispose` …）。
  ///
  /// 带原因是必需的：门面要按原因区分「这一面还在、补播照常」与「这一面没了、
  /// 挂起条按过期丢弃」，只给一个无参回调就只能一律清空或一律保留。
  void Function(String reason)? onEpisodeEnd;

  final _SuppressedNotifier _suppressed = _SuppressedNotifier();

  final Map<String, _SurfaceState> _surfaces = <String, _SurfaceState>{};

  String? _active;
  bool _composing = false;
  int _composingArms = 0;
  DateTime? _lastVoiceSignal;
  Timer? _silence;
  Timer? _episode;
  bool _disposed = false;

  /// 是否处在抑制态（门面订阅它决定停播与补播）。
  ValueListenable<bool> get suppressed => _suppressed;

  /// 当前是否抑制（同步读）。
  bool get isSuppressed => _suppressed.value;

  /// 当前活动面的标识；没有任何面活动时为 `null`。
  String? get activeSurfaceId => _active;

  /// 用户真的改了正文（键盘、粘贴、IME 提交、语音回填）。
  ///
  /// [composing] 为真表示这一下来自输入法组合态；[deltaChars] 是本次文本
  /// 增量（用于判「整句回填」）。
  void noteUserEdit(
    String surfaceId, {
    bool composing = false,
    int deltaChars = 0,
  }) {
    if (_disposed) return;
    _registerIfAbsent(surfaceId);
    _active = surfaceId;
    _composing = composing;
    _composingArms = 0;
    if (composing || deltaChars >= kVoiceDeltaChars) {
      _lastVoiceSignal = DateTime.now();
    }
    _suppress();
    // 没人订阅就不排计时器：抑制态本身照记，等第一个订阅者到位时再补排。
    if (_suppressed.hasAnyListener) {
      _armSilence();
      _armEpisode();
    }
  }

  /// 输入框失焦（强结束信号）。只有活动面能解除抑制。
  void noteFocusLost(String surfaceId) {
    if (_disposed) return;
    if (_active != null && _active != surfaceId) return;
    _endEpisode(reason: 'focusLost');
  }

  /// 发送（强结束信号）。只有活动面能解除抑制。
  void noteSubmitted(String surfaceId) {
    if (_disposed) return;
    if (_active != null && _active != surfaceId) return;
    _endEpisode(reason: 'submitted');
  }

  /// 用户手动点了停止朗读：显式意图，结束本时段。
  void noteManualStop() {
    if (_disposed) return;
    _endEpisode(reason: 'manualStop');
  }

  /// 输入面出现 / 切会话：登记并自增代次。
  void noteSurfaceAlive(String surfaceId, {String? sessionId}) {
    if (_disposed) return;
    final _SurfaceState state = _registerIfAbsent(surfaceId);
    state.alive = true;
    state.epoch += 1;
    if (sessionId != null) state.sessionId = sessionId;
    _active ??= surfaceId;
  }

  /// 输入面销毁：注销并自增代次；是活动面时结束时段（绝不补播）。
  void noteSurfaceGone(String surfaceId) {
    if (_disposed) return;
    final _SurfaceState? state = _surfaces[surfaceId];
    if (state != null) {
      state.alive = false;
      state.epoch += 1;
    }
    // 退页不算「恢复播报」：这一面已经没了，没有接着念这回事。少写这一条
    // 日志也是为组件测试好——页面销毁时排一个 1 秒刷盘计时器会被判成泄漏。
    if (_active == surfaceId) {
      _endEpisode(reason: 'surfaceGone', logResume: false);
    }
  }

  /// 全量复位（关开关、切后台、退页兜底）。计时器一并取消，不允许泄漏。
  void resetAll({String reason = 'reset'}) {
    _silence?.cancel();
    _episode?.cancel();
    _silence = null;
    _episode = null;
    _composing = false;
    _composingArms = 0;
    _lastVoiceSignal = null;
    _active = null;
    if (_suppressed.value) {
      _suppressed.value = false;
      AppLogger.instance.d(
        '${TtsEventCode.inputResume} reason=reset.$reason',
        tag: LogTag.model,
      );
    }
  }

  /// 该面是否还活着。
  bool isAlive(String surfaceId) => _surfaces[surfaceId]?.alive ?? false;

  /// 该面当前代次（未登记为 0）。
  int epochOf(String surfaceId) => _surfaces[surfaceId]?.epoch ?? 0;

  /// 该面登记时所属的会话；未登记为 `null`。
  String? sessionOf(String surfaceId) => _surfaces[surfaceId]?.sessionId;

  /// 仅单测用：释放计时器。生产代码不调用（[shared] 与进程同寿）。
  @visibleForTesting
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _silence?.cancel();
    _episode?.cancel();
    _silence = null;
    _episode = null;
    _surfaces.clear();
    _suppressed.clearListeners();
    _suppressed.dispose();
  }

  // -------------------------------------------------------------------------

  _SurfaceState _registerIfAbsent(String surfaceId) =>
      _surfaces.putIfAbsent(surfaceId, () => _SurfaceState()..alive = true);

  void _suppress() {
    if (_suppressed.value) return;
    _suppressed.value = true;
  }

  /// 订阅者到位：若此刻正抑制且没有计时器在跑，补排一次。
  void _onFirstListener() {
    if (_disposed || !_suppressed.value) return;
    if (_silence == null) _armSilence();
    if (_episode == null) _armEpisode();
  }

  void _armSilence() {
    _silence?.cancel();
    final DateTime? signal = _lastVoiceSignal;
    final bool voice = signal != null &&
        DateTime.now().difference(signal) <= voiceSignalMemory;
    _silence = Timer(voice ? voiceWindow : typingWindow, _onSilence);
  }

  void _armEpisode() {
    _episode?.cancel();
    _episode = Timer(episodeIdleEnd, () {
      _episode = null;
      if (_disposed) return;
      _endEpisode(reason: 'idleEnd');
    });
  }

  void _onSilence() {
    _silence = null;
    if (_disposed) return;
    // 组合态期间一律不试播：重排计时，最多重排 kMaxComposingRearms 次。
    if (_composing && _composingArms < kMaxComposingRearms) {
      _composingArms += 1;
      _armSilence();
      return;
    }
    _release(reason: 'silence');
  }

  void _release({required String reason, bool log = true}) {
    _silence?.cancel();
    _silence = null;
    if (!_suppressed.value) return;
    _suppressed.value = false;
    // 没人订阅就没有「恢复播报」这回事：这条日志只对真正会补播的门面有意义。
    if (!log || !_suppressed.hasAnyListener) return;
    AppLogger.instance.i(
      '${TtsEventCode.inputResume} reason=$reason',
      tag: LogTag.model,
    );
  }

  void _endEpisode({required String reason, bool logResume = true}) {
    final bool hadEpisode = _suppressed.value || _active != null;
    _silence?.cancel();
    _episode?.cancel();
    _silence = null;
    _episode = null;
    _composing = false;
    _composingArms = 0;
    _lastVoiceSignal = null;
    _active = null;
    if (!hadEpisode) return;
    _release(reason: reason, log: logResume);
    onEpisodeEnd?.call(reason);
  }
}