/// 朗读引擎抽象（计划 §一.1 冻结签名）。
///
/// 三档引擎（云端 / 离线包 / 系统语音）都实现这一个接口，选择器与门面
/// 只对着接口说话。这样回退链的每一步都是同一种对象，不需要在三处各写
/// 一遍「云端怎么失败、离线怎么不可用」。
///
/// ## 为什么合成返回 `Stream<Uint8List>` 而不是 `Future<Uint8List>`
///
/// 云端是 SSE 流式、离线是分句推理，两者都天然分块。一次返回整块会让
/// 「首包到达」变成「全部合成完」，用户要等整段念完才听到第一个字。
///
/// ## 为什么 cancel 与 dispose 分开
///
/// [cancel] 只打断当前这一条（切会话、重播），引擎本身还活着；
/// [dispose] 是门面销毁时的终态释放。合成中再调 [synthesize] 必须先
/// [cancel]——三档引擎都不支持并行两条。
library;

import 'dart:typed_data';

import 'tts_models.dart';

/// 朗读引擎。
abstract class TtsEngine {
  /// 本引擎对应的档位。
  TtsEngineKind get kind;

  /// 自述可用性。实现**必须如实上报**：不可用就报不可用，
  /// 不允许「先报可用再在合成时抛」——那会让回退链在错误的时机才动。
  Future<TtsEngineStatus> probe();

  /// 合成。返回 PCM16 24kHz 单声道分块流。
  ///
  /// 空文本或清洗后无内容时返回空流，不抛异常。
  Future<Stream<Uint8List>> synthesize(
    String text, {
    String? voice,
    double rate = 1.0,
  });

  /// 打断当前合成。幂等：没有在跑的时候调用必须安全。
  Future<void> cancel();

  /// 终态释放。
  void dispose();

  /// 是否由引擎自己在原生侧出声（不经 PCM 回流）。
  ///
  /// 云端与离线都吐 PCM，由门面统一写进同一条播放轨；系统语音在原生
  /// 侧直接念文本，Dart 侧只需要等它念完。门面靠这个标记决定走哪条路。
  bool get playsAudioNatively => false;
}
