part of 'partner_chat_runner_bridge.dart';

/// 桥往控制器发的事件。
///
/// **为什么是事件而不是回调字段**：一轮里流式前缀、过程段、终态三件事会以
/// 任意顺序穿插出现，字段式回调一旦漏摘就会把上一轮的回调留给下一轮
/// （屏上「上一轮的半句尾巴还在长」）。事件是一条单向流，控制器自己决定
/// 怎么落。
sealed class PartnerChatEvent {
  const PartnerChatEvent();
}

/// 末格气泡正在长的半句；null 表示这一格该收起。
class PartnerChatStreamDelta extends PartnerChatEvent {
  const PartnerChatStreamDelta(this.prefix);

  final String? prefix;
}

/// 一条已经说完并落成正式气泡的过程段。
class PartnerChatProcessSegment extends PartnerChatEvent {
  const PartnerChatProcessSegment(this.segment);

  final String segment;
}

/// 一轮结束。终态怎么上屏（三级回退、卡片、表情）由控制器决定。
class PartnerChatTurnFinished extends PartnerChatEvent {
  const PartnerChatTurnFinished({
    required this.reply,
    required this.processSegments,
    this.fromInbox = false,
    this.sentText,
  });

  final PartnerReply reply;

  /// 本轮已经上屏的过程气泡条数。
  final int processSegments;

  /// 是不是收件箱起的那一轮（那条路径没有用户气泡）。
  final bool fromInbox;

  /// 这一轮用户实际发出去的原文（未裁剪，含引用块），失败时按它回填。
  ///
  /// 随轮走而不是记在控制器上：控制器只有一个字段，A→B→A 之后它可能已经
  /// 被另一轮发送覆盖，回填就会把别人的话塞进当前输入框。收件箱轮次为 null。
  final String? sentText;
}

/// 装配失败 / 不能说话的可读原因；null 表示恢复可说话。
class PartnerChatBlocked extends PartnerChatEvent {
  const PartnerChatBlocked(this.reason);

  final String? reason;
}

/// 从历史窗口重建出来的消息。
class PartnerChatMessagesRestored extends PartnerChatEvent {
  const PartnerChatMessagesRestored(this.messages, {this.overlay = false});

  final List<PartnerMessage> messages;

  /// 轻量层那一轮结束后的重投影（要合并屏上活卡），与首次恢复区分开。
  final bool overlay;
}

/// 在飞轮数变化：控制器据此拨 sending。
class PartnerChatTurnActivity extends PartnerChatEvent {
  const PartnerChatTurnActivity(this.busy);

  final bool busy;
}

/// 忙就先记欠账（true 表示已延后）。
///
/// 池 `release` 归零会 `dispose()`，而它 `await cancelCurrentUserTurn()`——
/// 用户那句话的回答直接丢。所以忙时不还，等这一轮真跑完再还。
bool _deferIfBusy(
  PartnerChatRunnerBridge bridge,
  String pk,
  String sid,
  PartnerConversationRunner? runner,
) {
  if (runner == null || runner.isDisposed) return false;
  if (bridge._inFlightUserTurns == 0 && !runner.busySnapshot.isUserTurnBusy) {
    return false;
  }
  final int owed = bridge._deferredReleases[runner]?.owed ?? 0;
  bridge._deferredReleases[runner] = (pk: pk, sid: sid, owed: owed + 1);
  _bridgesWithDeferred.add(bridge);
  return true;
}

Future<void> _releaseRecorded(
  String pk,
  String sid,
  PartnerConversationRunner? runner,
) =>
    PartnerRunnerPool.shared.release(pk, sid, expectedRunner: runner);

/// 还掉已经不忙的欠账；按 expectedRunner 精确匹配，不误还新会话的引用。
///
/// [only] 非空时只处理这一个运行器：用户按停止只该收掉自己这一页的引用，
/// 已切走那一页的旧轮还在别人名下跑着，替它归还就会把回答掐掉。
void _flushDeferredPoolRelease(
  PartnerChatRunnerBridge bridge, {
  PartnerConversationRunner? only,
}) {
  final List<MapEntry<PartnerConversationRunner,
      ({String pk, String sid, int owed})>>
  ready = bridge._deferredReleases.entries
      .where((e) => only == null || identical(e.key, only))
      .where((e) => e.key.isDisposed || !e.key.busySnapshot.isUserTurnBusy)
      .toList(growable: false);
  for (final e in ready) {
    bridge._deferredReleases.remove(e.key);
    // 借过几次就还几次：每次借都让池计数 +1，少还就永久漏一份。
    for (int i = 0; i < e.value.owed; i += 1) {
      unawaited(_releaseRecorded(e.value.pk, e.value.sid, e.key));
    }
  }
}

/// 记在某个桥上的欠账，别的页面跑完了也不会来替它还。
///
/// 这一轮可能是别的页面发起的（同一实例被两处共用），收尾发生在那个页面的
/// `deliver` 里，本页既没有那次 finally 也不会再被叫醒，欠账就永远挂着。
/// 所以每个桥的欠账同时挂一份到全局账上，谁先看到它跑完谁来还。
final Set<PartnerChatRunnerBridge> _bridgesWithDeferred =
    <PartnerChatRunnerBridge>{};

/// 全局兜底：所有桥里已经跑完的欠账都还掉。
void _flushAllDeferredPoolReleases() {
  for (final PartnerChatRunnerBridge bridge
      in _bridgesWithDeferred.toList(growable: false)) {
    _flushDeferredPoolRelease(bridge);
    if (bridge._deferredReleases.isEmpty) {
      _bridgesWithDeferred.remove(bridge);
    }
  }
}

/// 某个桥的欠账已经全部还清，从全局账上摘掉。
void _forgetDeferredBridge(PartnerChatRunnerBridge bridge) {
  if (bridge._deferredReleases.isEmpty) _bridgesWithDeferred.remove(bridge);
}
