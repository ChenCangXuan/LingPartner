/// 语音朗读事件码唯一取值处（契约 `08` §8.20.2）。
///
/// 为什么单独一个文件：日志里只允许出现这些码，不允许出现正文、路径、密钥与
/// 异常文本。把取值收成闭集后，「朗读为什么不响」可以只靠 grep 事件码定位，
/// 而不用去翻可能带用户内容的自由文本。
///
/// 纪律：
/// 1. 新增码必须同时登记进 [all]，否则单测与门禁查不到它；
/// 2. 码一律小写点分三段（`tts.<域>.<动作>`），原生回传的四个码由
///    原生侧拼好，Dart 只做常量对齐，不得改写字符串。
library;

abstract final class TtsEventCode {
  // ---- 准备与探测 ----
  static const String prepareStart = 'tts.prepare.start';
  static const String prepareOk = 'tts.prepare.ok';
  static const String probeUnsupported = 'tts.probe.unsupported';
  static const String packLoaded = 'tts.pack.loaded';
  static const String packLoadFailed = 'tts.pack.loadFailed';

  // ---- 云端 ----
  static const String cloudFirstChunk = 'tts.cloud.first_chunk';
  static const String cloudTimeout = 'tts.cloud.timeout';
  static const String cloudAuthFail = 'tts.cloud.auth_fail';
  static const String cloudNetError = 'tts.cloud.net_error';

  // ---- 回退与兜底 ----
  static const String fallbackOffline = 'tts.fallback.offline';
  static const String fallbackSystem = 'tts.fallback.system';
  static const String allUnavailable = 'tts.all_unavailable';
  static const String engineOfflineUnavailable = 'tts.engine.offlineUnavailable';

  // ---- 播报 ----
  static const String speakStart = 'tts.speak.start';
  static const String speakStop = 'tts.speak.stop';
  static const String speakFinished = 'tts.speak.finished';
  static const String presentationStarted = 'tts.presentation.started';
  static const String presentationEnded = 'tts.presentation.ended';
  static const String speakError = 'tts.speak.error';
  static const String headphoneBlocked = 'tts.headphone.blocked';

  // ---- 输入让路（契约 `08` §8.20.2） ----
  /// 自动条目被抑制，暂存进挂起槽。
  static const String inputHold = 'tts.input.hold';

  /// 挂起条被丢弃（detail 记原因）。
  static const String inputDrop = 'tts.input.drop';

  /// 抑制开始时打断了在播的自动朗读。
  static const String inputInterrupt = 'tts.input.interrupt';

  /// 本时段用掉了唯一一次试播机会。
  static const String inputTrial = 'tts.input.trial';

  /// 抑制解除（detail 记原因）。
  static const String inputResume = 'tts.input.resume';

  /// 全部事件码（**闭集**）。单测用它钉住「新增码忘了登记」。
  static const List<String> all = <String>[
    prepareStart,
    prepareOk,
    probeUnsupported,
    packLoaded,
    packLoadFailed,
    cloudFirstChunk,
    cloudTimeout,
    cloudAuthFail,
    cloudNetError,
    fallbackOffline,
    fallbackSystem,
    allUnavailable,
    engineOfflineUnavailable,
    speakStart,
    speakStop,
    speakFinished,
    presentationStarted,
    presentationEnded,
    speakError,
    headphoneBlocked,
    inputHold,
    inputDrop,
    inputInterrupt,
    inputTrial,
    inputResume,
  ];
}
