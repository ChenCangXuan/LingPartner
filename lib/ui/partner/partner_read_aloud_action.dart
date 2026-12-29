/// 长按菜单「朗读」入口的共用实现（契约 `08` §8.20.3）。
///
/// 三端（伙伴完整对话页、快聊浮窗、远控工作台）的长按菜单都从这里取：
/// 来源标识怎么拼、按下去念什么、菜单文案怎么切换，只有这一份。分开写三份
/// 的结果是同一条消息在三个页面里念出三种东西。
///
/// ## 送进引擎之前必过清洗
///
/// 原文一律先经 [TtsTextSanitizer]：思考过程、工具命令与输出、补丁、裸链接、
/// Markdown 标记都不能念出来。这里的入口不接受「调用方已经清洗过」的假设——
/// 调用方传原文，清洗只在这一层做一次。
///
/// ## 来源标识决定「朗读 / 停止」的切换
///
/// 控制器用 [TtsReadAloudController.isSpeakingSource] 比对来源标识：同一条
/// 正在念时按钮变「停止」，否则是「朗读」。所以标识必须在同一条消息上稳定，
/// 且三端互不撞车，前缀按 [TtsPlayOrigin] 约定拼。
library;

import 'package:flutter/widgets.dart';

import '../../core/partner/companion_profile.dart';
import '../../core/tts/tts_models.dart';
import '../../core/tts/tts_read_aloud_controller.dart';
import '../../core/tts/tts_text_sanitizer.dart';
import '../../widgets/common/app_toast.dart';

/// 清洗器无状态，全库共用一个实例。
const TtsTextSanitizer _sanitizer = TtsTextSanitizer();

/// 伙伴完整对话页的来源标识：`partner:<消息稳定键>`。
String partnerReadAloudSourceId(String stableKey) => 'partner:$stableKey';

/// 快聊浮窗的来源标识：`quick:<消息稳定键>`（与伙伴页同源，但停播时机不同）。
String quickReadAloudSourceId(String stableKey) => 'quick:$stableKey';

/// 远控工作台的来源标识：`remote:<会话标识>:<消息标识>`。
String remoteReadAloudSourceId(String sessionId, String messageKey) =>
    'remote:$sessionId:$messageKey';

/// 伙伴侧按呈现形态取来源标识（快聊浮窗收起即停播，须与整页区分）。
String partnerReadAloudSourceIdFor(String stableKey, {required bool quick}) =>
    quick ? quickReadAloudSourceId(stableKey) : partnerReadAloudSourceId(stableKey);

/// 这一条是否正在念（菜单文案据此在「朗读」与「停止」间切换）。
bool isReadingAloud(String sourceId) =>
    TtsReadAloudController.shared.isSpeakingSource(sourceId);

/// 长按菜单「朗读」项的文案。
String readAloudLabel(String sourceId) => isReadingAloud(sourceId) ? '停止' : '朗读';

/// 整条朗读项的文案（「更多」面板里，读的是整条而不是当前选区）。
String readAloudWholeLabel(String sourceId) =>
    isReadingAloud(sourceId) ? '停止朗读' : '朗读整条';

/// 远控「朗读结论」项的文案。
String readAloudConclusionLabel(String sourceId) =>
    isReadingAloud(sourceId) ? '停止朗读' : '朗读结论';

/// 按来源标识推断这一次朗读来自哪一端（前缀已由上面几个函数定死）。
TtsPlayOrigin _originOf(String sourceId) {
  if (sourceId.startsWith('quick:')) return TtsPlayOrigin.quick;
  if (sourceId.startsWith('remote:')) return TtsPlayOrigin.remote;
  return TtsPlayOrigin.partner;
}

/// 开关朗读：正在念同一条就停，否则清洗后开念。
///
/// [rawText] 传**原文**（未清洗）。清洗后为空说明这条全是代码 / 命令 / 标签，
/// 没有可念的人话，此时给一句提示而不是静默——按下去没反应比念错更难懂。
Future<void> toggleReadAloud({
  required BuildContext context,
  required String rawText,
  required String sourceId,
  String? sessionId,
  bool assistant = true,
}) async {
  final String spoken = (assistant
          ? _sanitizer.cleanAssistant(rawText)
          : _sanitizer.clean(rawText))
      .trim();
  if (spoken.isEmpty) {
    if (context.mounted) {
      AppToast.show(context, message: '这条没有可朗读的内容');
    }
    return;
  }
  await TtsReadAloudController.shared.toggle(
    TtsPlayRequest(
      text: spoken,
      sourceId: sourceId,
      sessionId: sessionId,
      kind: TtsPlayKind.manual,
      origin: _originOf(sourceId),
      presentationPersonaKey: assistant &&
              (sourceId.startsWith('partner:') || sourceId.startsWith('quick:'))
          ? CompanionProfileStore.activePersonaKey
          : null,
    ),
  );
}

/// 远控「朗读结论」要念的那一段。
///
/// 远控一轮的正文常常是「先讲过程、末尾给结论」，整条念会把过程也念出来。
/// 这里取清洗后的最后一段：结论句在末尾是模型写长回复的稳定习惯，而按关键词
/// 切句子既不可靠又会在中文里切错。清洗后只剩一段时就是它本身。
String readAloudConclusionOf(String rawText) {
  final String cleaned = _sanitizer.cleanAssistant(rawText).trim();
  if (cleaned.isEmpty) return '';
  final List<String> paragraphs = cleaned
      .split(RegExp(r'\n\s*\n'))
      .map((String p) => p.trim())
      .where((String p) => p.isNotEmpty)
      .toList(growable: false);
  return paragraphs.isEmpty ? cleaned : paragraphs.last;
}
