/// 输入面与朗读闸门之间的薄绑定（契约 `08` §8.20.2）。
///
/// ## 为什么单独一个文件
///
/// 伙伴完整页是薄壳（行数硬顶 400），而「谁在打字」这件事要接四根线：
/// 正文变化、输入法组合态、焦点、发送。把这四根线写在页面里会立刻顶破上限，
/// 写进朗读门面又会让门面认识 Widget 层（分层禁止）。
///
/// 远控输入框用的是同一套规则，只是面标识不同。放在 core 是因为它是纯
/// 转发逻辑，不认识任何具体页面。
library;

import 'package:flutter/widgets.dart';

import 'tts_input_gate.dart';

/// 伙伴侧输入面的标识。
///
/// 完整页与快聊浮层是同一个页面对象的两种呈现模式，不会同时存在，所以共用
/// 一个标识；分成两个会让「发送」找不到自己登记的那一面。
const String kPartnerInputSurfaceId = 'partner:chat';

/// 远控输入面的标识。远控一次只看一条会话，所以也是固定一个面。
const String kRemoteInputSurfaceId = 'remote:composer';

/// 把一个输入框接到输入闸门上。
///
/// 只做转发与计数，不持有业务状态：正文控制器与焦点仍归页面所有。
class TtsInputSurface {
  TtsInputSurface({
    required this.surfaceId,
    required this.controller,
    required this.focusNode,
  });

  /// 输入面标识（伙伴 `partner:chat`、远控 `remote:<会话>`）。
  final String surfaceId;

  /// 正文控制器（页面持有）。
  final TextEditingController controller;

  /// 输入焦点（页面持有）。
  final FocusNode focusNode;

  /// 上一次看到的正文长度，用来算单次编辑增量。
  int _length = 0;

  /// 已登记的会话；切会话时据此再登记一次（代次自增，旧挂起条作废）。
  String? _sessionId;

  /// 挂上监听并登记本面。页面出现时调一次。
  void attach({String? sessionId}) {
    _length = controller.text.length;
    controller.addListener(_onComposing);
    focusNode.addListener(_onFocus);
    _sessionId = sessionId;
    TtsInputGate.shared.noteSurfaceAlive(surfaceId, sessionId: sessionId);
  }

  /// 摘掉监听并注销本面。页面销毁时调一次。
  void detach() {
    TtsInputGate.shared.noteSurfaceGone(surfaceId);
    controller.removeListener(_onComposing);
    focusNode.removeListener(_onFocus);
  }

  /// 会话变了就重新登记一次；没变不动。
  void syncSession(String? sessionId) {
    if (_sessionId == sessionId) return;
    _sessionId = sessionId;
    TtsInputGate.shared.noteSurfaceAlive(surfaceId, sessionId: sessionId);
  }

  /// 用户真的改了正文（只由 `TextField.onChanged` 调）。
  ///
  /// 程序写入（引用插入、草稿回填、补全、发送清空）不经过它。
  void noteEdit() {
    final int length = controller.text.length;
    final int delta = (length - _length).abs();
    _length = length;
    TtsInputGate.shared.noteUserEdit(surfaceId, deltaChars: delta);
  }

  /// 发送是强结束信号：与清空正文同一同步帧调。
  void noteSubmitted() => TtsInputGate.shared.noteSubmitted(surfaceId);

  /// 输入法组合态也算输入活动：语音识别中正文可能一个字都没变。
  void _onComposing() {
    if (!controller.value.composing.isValid) return;
    TtsInputGate.shared.noteUserEdit(surfaceId, composing: true);
  }

  /// 失焦是强结束信号：输入时段就地结束，朗读可以马上恢复。
  void _onFocus() {
    if (focusNode.hasFocus) return;
    TtsInputGate.shared.noteFocusLost(surfaceId);
  }
}