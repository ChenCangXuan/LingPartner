/// 伙伴侧轮末自动朗读与停播入口（波次 C「语音朗读上线」）。
///
/// ## 为什么单独成文件
///
/// 伙伴对话控制器 `partner_chat_controller.dart` 属逻辑文件，按
/// `scripts/check_layering.py` 的规矩不得依赖任何视图；而长按菜单那份共用工具
/// `partner_read_aloud_action.dart` 恰好登记在视图清单里。自动播又必须与长按
/// 点播念同一条、共用同一个来源标识，所以这里只依赖 core 层的朗读门面与清洗器，
/// 自己拼 `partner:<稳定键>` / `quick:<稳定键>`（与那两个工具函数逐字一致）。
///
/// ## 只念「结论 + 卡点」
///
/// 一轮回复里有工具过程、代码块、表格与补丁，念出来是噪音。正文交给
/// [TtsTextSanitizer.cleanAssistant] 折叠；卡点只念卡片标题那一句——卡片详情
/// 留在屏幕上，听的人只需要知道「有事要你确认」。
///
/// ## 朗读不得反向影响对话
///
/// 这里是 fire-and-forget：异常只记日志、不上抛。用户点发送的主流程不能因为
/// 朗读引擎没装好而卡住或报错。
library;

import 'dart:async';

import '../../core/logging/app_logger.dart';
import '../../core/tts/tts_models.dart';
import '../../core/tts/tts_read_aloud_controller.dart';
import '../../core/tts/tts_text_sanitizer.dart';
import '../partner_write_flow.dart' show ConfirmCardState;
import 'partner_chat_view_models.dart' show PartnerMessage;

/// 伙伴侧自动朗读的唯一入口（完整对话页与快聊浮窗共用）。
abstract final class PartnerReadAloudAuto {
  /// 卡点那句提示。与控制器追加气泡时的正文共用同一份，避免两处措辞漂移。
  static const String confirmPrompt = '请确认以下事项：';

  static const TtsTextSanitizer _sanitizer = TtsTextSanitizer();

  /// 已经自动播过的来源标识：同一轮绝不重播。
  static final Set<String> _spoken = <String>{};

  /// 去重表上限。长会话几十轮之后旧键已不可能再回来，留住只会白占内存。
  static const int _spokenLimit = 96;

  /// 切会话 / 清空对话 / 换伙伴时停播：只停属于这个会话的那一条。
  ///
  /// 控制器不能 import 视图层，所以停播也收在这里，调用方只写一行。
  static void stop(String? sessionId) {
    unawaited(
      TtsReadAloudController.shared
          .stopForSession(sessionId)
          .catchError((Object _, StackTrace _) {}),
    );
  }

  /// 轮末自动念这一轮的结论与卡点。
  ///
  /// [message] 必须是**已经真的追加进消息列表**的那一条：来源标识由它的
  /// [PartnerMessage.stableTimestampKey] 拼出，长按菜单点同一条才能对上「停止」。
  /// [quick] 决定前缀与来源端（快聊浮窗收起即停，与整页分开）。
  ///
  /// 开关关闭时直接返回；仅连耳机自动朗读这类判断在门面内部做，这里不重复判断。
  static Future<void> announceTurn(
    PartnerMessage message, {
    required String? sessionId,
    required bool quick,
    String? personaKey,
  }) async {
    final TtsReadAloudController tts = TtsReadAloudController.shared;
    try {
      // 冷启后第一次轮末才走到这里，设置还没读盘时 enabled 会是默认的 false。
      await tts.initialize();
      if (!tts.settings.value.enabled) return;
      final String sourceId =
          '${quick ? TtsPlayOrigin.quick.wire : TtsPlayOrigin.partner.wire}:'
          '${message.stableTimestampKey}';
      if (!_remember(sourceId)) return;
      final String text = spokenTextOf(message);
      if (text.isEmpty) return;
      await tts.speak(
        TtsPlayRequest(
          text: text,
          sourceId: sourceId,
          sessionId: sessionId,
          kind: TtsPlayKind.auto,
          presentationPersonaKey: personaKey,
          origin: quick ? TtsPlayOrigin.quick : TtsPlayOrigin.partner,
        ),
      );
    } catch (error) {
      AppLogger.instance.w(
        'tts-auto-speak ${AppLogger.summarizeError(error)}',
        tag: LogTag.model,
      );
    }
  }

  /// 预告开启自动朗读时，必须听到同一次播放自然结束才能启动计时。
  /// 挂起、手动停止、切页、引擎不可用均保留手动核对。
  static Future<bool> announceTodo(
    String body, {
    required bool quick,
    required String source,
    required int seconds,
  }) async {
    final tts = TtsReadAloudController.shared;
    final origin = quick ? TtsPlayOrigin.quick : TtsPlayOrigin.partner;
    final id = '${origin.wire}:todo:$source';
    var playing = false;
    var finished = false;
    void observe() {
      final state = tts.playback.value;
      if (state == TtsPlaybackState.playing && tts.currentSourceId == id) {
        playing = true;
      } else if (playing) {
        finished = state == TtsPlaybackState.idle;
        playing = false;
      }
    }

    try {
      await tts.initialize();
      if (!tts.settings.value.enabled) return true;
      tts.playback.addListener(observe);
      await tts.speak(
        TtsPlayRequest(
          sourceId: id,
          origin: origin,
          sessionId: 'desktop',
          kind: TtsPlayKind.auto,
          text: '准备记下，$body。$seconds 秒后记下。',
        ),
      );
      return finished;
    } on Object {
      return false;
    } finally {
      tts.playback.removeListener(observe);
    }
  }

  /// 这一条要念出来的话：结论正文，有卡时再接一句「请确认」加卡片标题。
  static String spokenTextOf(PartnerMessage message) {
    final StringBuffer buffer = StringBuffer();
    final String body = _sanitizer.cleanAssistant(message.text).trim();
    if (body.isNotEmpty && body != confirmPrompt) buffer.write(body);
    final List<ConfirmCardState> cards = message.effectiveCards;
    if (cards.isNotEmpty) {
      final String titles = <String>[
        for (final ConfirmCardState card in cards)
          if (card.summary.title.trim().isNotEmpty) card.summary.title.trim(),
      ].join('、');
      if (titles.isNotEmpty) {
        if (buffer.isNotEmpty) buffer.write('\n');
        buffer.write('$confirmPrompt$titles');
      }
    }
    return buffer.toString().trim();
  }

  /// 记一笔；同一个来源标识再来一次返回 false。
  static bool _remember(String sourceId) {
    if (!_spoken.add(sourceId)) return false;
    if (_spoken.length > _spokenLimit) _spoken.remove(_spoken.first);
    return true;
  }
}
