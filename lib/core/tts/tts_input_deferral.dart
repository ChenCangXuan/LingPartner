/// 被抑制的自动朗读挂起槽与「本时段已试播」记账（契约 `08` §8.20.2）。
///
/// ## 为什么是单槽而不是队列
///
/// 挂起期间连着来了三条自动条目，排队补播会一口气念三条旧闻：用户听到的
/// 是第一句之前的内容，而屏幕上早已是第三句。单槽覆盖只留最新一条，被覆盖
/// 的那条记 `tts.input.drop detail=superseded` 后丢弃。
///
/// ## 为什么丢弃一律落事件码
///
/// 「刚才明明说话了怎么没念」是本功能唯一的坏味道。挂起被丢掉时必须能只靠
/// grep 事件码答出是哪一条判据否掉的，而不是靠猜。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../logging/app_logger.dart';
import 'tts_event_codes.dart';
import 'tts_input_gate.dart';
import 'tts_models.dart';
import 'tts_settings_store.dart';

/// 一条被挂起的自动朗读。
class TtsDeferredPlay {
  const TtsDeferredPlay({
    required this.request,
    required this.surfaceId,
    required this.epoch,
    required this.seq,
    required this.heldAt,
  });

  /// 原始请求（补播时原样提交；来源去重靠它的 sourceId）。
  final TtsPlayRequest request;

  /// 挂起时所在的输入面。
  final String surfaceId;

  /// 挂起时该面的代次；补播前与当前代次比对，不等即过期。
  final int epoch;

  /// 单调递增序号，后到覆盖先到的判据。
  final int seq;

  /// 挂起时刻，用于保鲜期判定。未出声被打断后放回槽里**不延长**这个时刻，
  /// 否则反复被打断就能无限挂下去（方案 §7-16）。
  final DateTime heldAt;
}

/// 挂起槽 + 本时段试播记账。
class TtsInputDeferral {
  TtsInputDeferral({this.ttl = const Duration(minutes: 3)});

  /// 挂起保鲜期：超过即视为旧闻，不再补播。
  final Duration ttl;

  TtsDeferredPlay? _pending;
  bool _trialConsumed = false;
  Timer? _ttlTimer;

  /// 当前挂起的请求；没有则为 `null`。
  TtsPlayRequest? get pending => _pending?.request;

  /// 当前挂起的序号；没有挂起为 0。
  int get pendingSeq => _pending?.seq ?? 0;

  /// 当前挂起记录的代次；没有挂起为 0。
  int get epoch => _pending?.epoch ?? 0;

  /// 当前挂起所在的输入面；没有挂起为 `null`。
  String? get surfaceId => _pending?.surfaceId;

  /// 当前挂起的完整条目；没有挂起为 `null`。
  TtsDeferredPlay? get entry => _pending;

  /// 本时段是否已经给过一次试播机会。
  bool get trialConsumed => _trialConsumed;

  /// 挂起一条。后到覆盖先到，被覆盖的旧条记 `superseded`。
  ///
  /// [heldAt] 只在「未出声被打断后放回槽里」时传入原时刻：那一刻不是新的
  /// 挂起，只是把同一条挪回槽里，保鲜期接着原来的算。
  void hold(
    TtsPlayRequest request, {
    required String surfaceId,
    required int epoch,
    required int seq,
    DateTime? heldAt,
  }) {
    if (_pending != null) {
      _log(TtsEventCode.inputDrop, 'superseded');
    }
    _pending = TtsDeferredPlay(
      request: request,
      surfaceId: surfaceId,
      epoch: epoch,
      seq: seq,
      heldAt: heldAt ?? DateTime.now(),
    );
    _armTtl();
    AppLogger.instance.i(
      '${TtsEventCode.inputHold} seq=$seq surface=$surfaceId',
      tag: LogTag.model,
    );
  }

  /// 取走挂起条（取走即清空，不记事件码）。
  TtsDeferredPlay? take() {
    final TtsDeferredPlay? value = _pending;
    _pending = null;
    _ttlTimer?.cancel();
    _ttlTimer = null;
    return value;
  }

  /// 丢弃挂起条并记原因。[reason] 取值见契约：`ttl` / `superseded` /
  /// `submitted` / `session` / `lifecycle` / `manualPlayed` / `poison` /
  /// `headphone` / `disabled` / `stale` / `notSuppressed`。
  void drop({required String reason}) {
    if (_pending == null) return;
    _pending = null;
    _ttlTimer?.cancel();
    _ttlTimer = null;
    _log(TtsEventCode.inputDrop, reason);
  }

  /// 记「本时段已给过试播机会」。首次调用记 `tts.input.trial`。
  ///
  /// **只在真的出声时调**：没出声就被打断不算用掉机会（方案 §7-16），
  /// 起播前就记账会让用户「这一时段再也不能起播」。
  void markTrialConsumed() {
    if (_trialConsumed) return;
    _trialConsumed = true;
    AppLogger.instance.i(TtsEventCode.inputTrial, tag: LogTag.model);
  }

  /// 超过保鲜期的挂起条直接丢弃（记 `ttl`）。
  ///
  /// 两个入口共用它：[hold] 排的保鲜期计时器到点，以及补播前的 `ttl` 判据。
  void expireIfStale(DateTime now, {Duration? ttl}) {
    final TtsDeferredPlay? value = _pending;
    if (value == null) return;
    final Duration window = ttl ?? this.ttl;
    if (now.difference(value.heldAt) <= window) return;
    drop(reason: 'ttl');
  }

  /// 只清试播记账（毒化标记随新时段归零），挂起条留着。
  ///
  /// 时段结束时用它而不是连挂起一起清：补播任务是在解除抑制那一刻排队的，
  /// 而时段结束回调紧随其后同步跑，先清挂起等于把「刚排队的这次补播」的
  /// 那条就地抹掉——用户看到的就是「停手了却没念」。
  void resetTrial() {
    _trialConsumed = false;
  }

  /// 时段结束：清挂起并清试播记账（毒化标记随新时段归零）。
  void resetEpisode() {
    _pending = null;
    _trialConsumed = false;
    _ttlTimer?.cancel();
    _ttlTimer = null;
  }

  /// 挂起即排保鲜期计时器：到点还挂在槽里就按旧闻丢弃。
  ///
  /// 光靠补播前那条 `ttl` 判据不够：用户一直不打字也不再播报时，槽里会
  /// 永远躺着一条三分钟前的旧闻，下一时段一解除就被念出来。
  void _armTtl() {
    _ttlTimer?.cancel();
    final TtsDeferredPlay? value = _pending;
    if (value == null) {
      _ttlTimer = null;
      return;
    }
    final Duration left = ttl - DateTime.now().difference(value.heldAt);
    _ttlTimer = Timer(left.isNegative ? Duration.zero : left, () {
      _ttlTimer = null;
      expireIfStale(DateTime.now());
    });
  }

  void _log(String code, String detail) {
    AppLogger.instance.i('$code detail=$detail', tag: LogTag.model);
  }
}

/// 让路协调器：把「闸门抑制态」翻译成「停播 / 挂起 / 补播」。
///
/// ## 为什么放在这个文件而不是门面
///
/// 门面 `tts_read_aloud_controller.dart` 是薄壳（行数硬顶 800），而这段逻辑
/// 只有一进一出两根线（抑制转真 → 打断；抑制转假 → 补播），跟挂起槽是同一个
/// 关注点。挪出来之后门面只剩几行转发。
///
/// ## 为什么用回调袋而不是 import 门面
///
/// 让 deferral 反向 import 门面会形成环。这里改成把门面的几个能力以回调传进来，
/// 依赖方向仍是单向的：门面 → 本文件。
class TtsInputPause {
  TtsInputPause({
    required this.gate,
    required this.deferral,
    required this.isDisposed,
    required this.settings,
    required this.playback,
    required this.currentSourceId,
    required this.stopForInput,
    required this.play,
    required this.probeHeadphones,
  }) {
    playback.addListener(_onPlaybackChanged);
  }

  /// 输入闸门。
  final TtsInputGate gate;

  /// 挂起槽。
  final TtsInputDeferral deferral;

  /// 门面是否已销毁。
  final bool Function() isDisposed;

  /// 当前设置。
  final ValueListenable<TtsSettings> settings;

  /// 当前播放状态。
  final ValueListenable<TtsPlaybackState> playback;

  /// 当前在念的来源标识。
  final String? Function() currentSourceId;

  /// 打断在播的自动条目（门面提供，内部走 `_stopInternal`）。
  final Future<void> Function(String sourceId) stopForInput;

  /// 念一条（门面提供）。
  final Future<void> Function(TtsPlayRequest request) play;

  /// 此刻是否接着耳机（补播前复判「仅连耳机」用）。
  final Future<bool> Function() probeHeadphones;

  /// 操作串行链：打断与补播按到达顺序排队，不并发写播放轨。
  ///
  /// **链上只许提交起播，不许等播放完成**：`play` 要等原生把整条念完才
  /// 返回，把它 await 在链上会让后面排队的打断堵在队头——用户再输入时那条
  /// 就停不下来。
  Future<void> _ops = Future<void>.value();

  /// 挂起序号发号器（只在本次会话内单调递增）。
  int _seq = 0;

  /// 当前这条请求与它是不是自动播（手动点播 / 试听 / 云端测试为假）。
  TtsPlayRequest? _currentRequest;
  bool _currentIsAuto = false;
  /// 本次试播所念那条的原挂起时刻：未出声被放回槽里时不能顺延保鲜期。
  DateTime? _trialHeldAt;

  /// 本时段那次试播的请求；与它同一对象的起播才算试播。
  TtsPlayRequest? _trialRequest;

  /// 试播已提交但还没出声：出声才消耗机会，没出声被打断要放回槽里。
  bool _awaitingAudible = false;

  /// 当前是否该把自动条目挂起：开关打开且闸门正抑制。
  bool get shouldDefer =>
      settings.value.enabled &&
      settings.value.pauseWhileTyping &&
      gate.isSuppressed;

  /// 当前在播的是不是自动条目（手动点播不受输入打断的判据）。
  bool get isSpeakingAuto => _currentIsAuto;

  /// 门面开播时记账。试播与非试播靠对象同一性区分，门面不必多传参数。
  void noteStarted(TtsPlayRequest request) {
    _currentRequest = request;
    _currentIsAuto = request.isAuto;
    _awaitingAudible = identical(request, _trialRequest);
  }

  /// 门面停播或自然播完时清账。
  void noteStopped() {
    _currentRequest = null;
    _currentIsAuto = false;
    _trialHeldAt = null;
  }

  /// 把一条自动请求放进挂起槽（单槽覆盖）。
  ///
  /// 顺手把「已提交的试播」清掉：这条又回到槽里，说明它没有起播成功，
  /// 留着记账会让下一次「真的出声」记错对象。
  void hold(TtsPlayRequest request) {
    _trialRequest = null;
    _awaitingAudible = false;
    final String surfaceId = gate.activeSurfaceId ?? '';
    deferral.hold(
      request,
      surfaceId: surfaceId,
      epoch: gate.epochOf(surfaceId),
      seq: ++_seq,
    );
  }

  /// 输入时段结束：毒化标记与试播记账归零，挂起条按结束原因处置。
  ///
  /// `focusLost` 只清记账——补播任务已经排上了，清掉挂起条等于把这次补播
  /// 就地取消。其余原因（发送、页面注销、静默满）意味着这条已经无处可念，
  /// 按契约落对应事件码丢弃，绝不让它静默消失。
  void onEpisodeEnd(String reason) {
    deferral.resetTrial();
    _trialRequest = null;
    _awaitingAudible = false;
    final String? dropReason = switch (reason) {
      'submitted' => 'submitted',
      'surfaceGone' => 'stale',
      'idleEnd' => 'stale',
      _ => null,
    };
    if (dropReason == null) return;
    deferral.drop(reason: dropReason);
  }

  /// 闸门抑制态变化：转真打断自动播，转假补播一次。
  void onGateChanged() {
    if (isDisposed()) return;
    if (gate.isSuppressed) {
      _interrupt();
    } else {
      _resume();
    }
  }

  void _interrupt() {
    final String? source = currentSourceId();
    if (source == null || !playback.value.isActive) return;
    // 手动点播、音色试听与云端测试不受输入打断（契约 `08` §8.20.2）。
    if (!isSpeakingAuto) return;
    AppLogger.instance.i(
      '${TtsEventCode.inputInterrupt} source=$source',
      tag: LogTag.model,
    );
    _enqueue(() async {
      // 排队期间可能已经自然播完，落地前再确认一次。
      if (isDisposed() || currentSourceId() != source) return;
      if (!playback.value.isActive) return;
      // 真的出过声才算用掉本时段唯一一次机会；没出声的按 §7-16 放回槽里。
      final ({
        TtsPlayRequest request,
        String surfaceId,
        int epoch,
        DateTime heldAt,
      })?
      replay = _audibleNow(source) ? null : takeForRetry(source);
      await stopForInput(source);
      _awaitingAudible = false;
      // 这段 await 期间时段可能已经结束（发送、注销、切会话）：这条不该再回槽。
      if (isDisposed() || !gate.isSuppressed) return;
      if (replay == null) return;
      deferral.hold(
        replay.request,
        surfaceId: replay.surfaceId,
        epoch: replay.epoch,
        seq: ++_seq,
        heldAt: replay.heldAt,
      );
    });
  }

  void _resume() {
    final TtsDeferredPlay? entry = deferral.entry;
    if (entry == null) return;
    final String surfaceId = entry.surfaceId;
    final String? reason = deferredRejectReason(
      entry: entry,
      suppressed: gate.isSuppressed,
      alive: surfaceId.isEmpty || gate.isAlive(surfaceId),
      epochNow: surfaceId.isEmpty ? entry.epoch : gate.epochOf(surfaceId),
      sessionNow: surfaceId.isEmpty ? null : gate.sessionOf(surfaceId),
      settingsEnabled: settings.value.enabled,
      pauseWhileTyping: settings.value.pauseWhileTyping,
      manualPlaying: playback.value.isActive && !isSpeakingAuto,
      trialConsumed: deferral.trialConsumed,
      now: DateTime.now(),
      ttl: deferral.ttl,
    );
    if (reason != null) {
      deferral.drop(reason: reason);
      return;
    }
    final TtsPlayRequest request = entry.request;
    final int seq = entry.seq;
    _enqueue(() async {
      if (isDisposed()) return;
      if (!settings.value.enabled || !settings.value.pauseWhileTyping) return;
      // 排队期间又开打了：留在槽里等下一次解除。
      if (gate.isSuppressed) return;
      // 耳机复判：被挡就地丢弃并记 `headphone`，绝不先取走再丢。
      final String? blocked = await _headphoneVerdict(request);
      if (isDisposed() || deferral.entry?.seq != seq) return;
      if (gate.isSuppressed) return;
      if (blocked != null) {
        deferral.drop(reason: blocked);
        return;
      }
      deferral.take();
      _trialRequest = request;
      _trialHeldAt = entry.heldAt;
      _awaitingAudible = true;
      // 起播只提交不等：等整条念完会把后面的打断堵在队头。
      unawaited(
        play(request).catchError((Object error) {
          AppLogger.instance.w(
            '${TtsEventCode.speakError} ${AppLogger.summarizeError(error)}',
            tag: LogTag.model,
          );
        }),
      );
    });
  }

  /// 补播前的耳机复判。返回 `null` 表示放行，否则返回丢弃原因。
  Future<String?> _headphoneVerdict(TtsPlayRequest request) async {
    if (!request.isAuto || !settings.value.headphoneOnlyAuto) return null;
    if (await probeHeadphones()) return null;
    AppLogger.instance.i(
      '${TtsEventCode.headphoneBlocked} source=${request.sourceId}',
      tag: LogTag.model,
    );
    return 'headphone';
  }

  /// 这条是不是已经真的出声（原生已出首包）。
  bool _audibleNow(String source) =>
      currentSourceId() == source &&
      playback.value == TtsPlaybackState.playing;

  /// 未出声就被打断的那条：按原挂起时刻放回挂起槽，供本时段剩余机会再用。
  ({
    TtsPlayRequest request,
    String surfaceId,
    int epoch,
    DateTime heldAt,
  })?
  takeForRetry(String sourceId) {
    final TtsPlayRequest? request = _currentRequest;
    if (!_awaitingAudible || request == null) return null;
    if (currentSourceId() != sourceId || !request.isAuto) return null;
    final String surfaceId = gate.activeSurfaceId ?? '';
    return (
      request: request,
      surfaceId: surfaceId,
      epoch: gate.epochOf(surfaceId),
      heldAt: _trialHeldAt ?? DateTime.now(),
    );
  }

  /// 播放轨转入「真的在响」：只有试播那条才消耗本时段唯一一次机会。
  void _onPlaybackChanged() {
    if (playback.value != TtsPlaybackState.playing) return;
    if (!_awaitingAudible) return;
    _awaitingAudible = false;
    deferral.markTrialConsumed();
  }

  /// 摘掉播放轨监听（门面销毁时调；不摘会留下一条指向已销毁通知器的回调）。
  void dispose() {
    playback.removeListener(_onPlaybackChanged);
  }

  /// 把一段操作排进串行链。链上异常不传播，避免一次失败卡死后续所有朗读。
  void _enqueue(Future<void> Function() task) {
    _ops = _ops.then((_) => task()).catchError((Object error) {
      AppLogger.instance.w(
        '${TtsEventCode.speakError} ${AppLogger.summarizeError(error)}',
        tag: LogTag.model,
      );
    });
  }
}

/// 补播前的判据集合（方案 §6）。返回 `null` 表示可以试播，否则返回丢弃原因。
///
/// 放在这里而不是门面里：门面已经贴着 800 行上限，而且这组判据是纯函数，
/// 单独放能让单测逐条钉住「哪一条否掉的」。
String? deferredRejectReason({
  required TtsDeferredPlay entry,
  required bool suppressed,
  required bool alive,
  required int epochNow,
  required String? sessionNow,
  required bool settingsEnabled,
  required bool pauseWhileTyping,
  required bool manualPlaying,
  required bool trialConsumed,
  required DateTime now,
  required Duration ttl,
}) {
  // 还在抑制：不放行，留在槽里等下一次解除。
  if (suppressed) return 'notSuppressed';
  // 面已注销或换了代次：这条是上一轮页面的遗留。
  if (!alive || epochNow != entry.epoch) return 'stale';
  // 会话对不上：用户已经切走了。
  if (sessionNow != null && entry.request.sessionId != sessionNow) {
    return 'session';
  }
  // 开关关了：不许再出声。
  if (!settingsEnabled || !pauseWhileTyping) return 'disabled';
  // 已经有手动在播：自动条目让路，不叠音。
  if (manualPlaying) return 'manualPlayed';
  // 本时段唯一一次机会已经用掉。
  if (trialConsumed) return 'poison';
  // 挂太久：宁可不念旧闻。
  if (now.difference(entry.heldAt) > ttl) return 'ttl';
  return null;
}
