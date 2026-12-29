/// 电脑端用户自开顶层根会话的原生系统通知中心（W4A / 裁定五）。
///
/// ## 职责边界（双轨通知硬隔离）
///
/// 1. 仅面向「电脑端用户自开顶层根会话」（非伙伴派发、非派发子会话、未在掌控看板静音、
///    且用户当前未在远控页前台查看该会话）产出实质性完成结论或待处理 `HostAsk` 时触发；
/// 2. 只经原生系统通知通道（[OutreachNotificationSink] / [NotificationService]）发一条简洁
///    系统通知，点击后引导进入远控/看板；
/// 3. **物理隔离**：绝不向 `AttentionInbox` 投递任何条目，绝不唤醒伙伴大模型。
library;

import '../core/logging/app_logger.dart';
import '../services/notification/notification_service.dart';
import '../worker/host_session_observer.dart' show hostSessionIdleCheck;
import 'bridge_protocol.dart'
    show
        ChannelOutreachNotificationSink,
        OutreachNotificationResult,
        OutreachNotificationSink;

/// 电脑自开根会话原生通知投递结论（用于诊断与单测断言）。
enum HostSessionNotificationOutcome {
  /// 已成功投递至原生系统通知通道。
  posted,

  /// 子会话 / 子代理仅折叠在根事项下，不单独发通知。
  suppressedSubSession,

  /// 伙伴派发的工作线归伙伴汇报/触达轨道，不走自开会话原生通知轨。
  suppressedPartnerAssigned,

  /// 用户已在掌控看板显式静音该根事项。
  suppressedMuted,

  /// 用户当前正在远控工作台前台查看该会话，无需重复打扰。
  suppressedForeground,

  /// 低信息量闲聊/短客套（无工具调用、无实质目标板且非提问），静默跳过。
  suppressedLowSignal,

  /// 同一会话同一轮次已通知过，幂等去重跳过。
  suppressedDuplicate,

  /// 原生通知通道当前不可用（无权限或测试环境无插件实现）。
  unavailable,
}

/// 原生系统通知下行口抽象（生产默认走 Kotlin `PartnerNotificationCenter` 通道并回落本地通知）。
abstract interface class HostSessionNativeNotificationSink {
  Future<bool> showHostSessionNotice({
    required String itemId,
    required String sessionId,
    required String title,
    required String body,
    required bool isHostAsk,
  });
}

/// 生产默认实现：优先走 Kotlin `PartnerNotificationCenter` 原生通道，不可用时回落 `NotificationService`。
final class DefaultHostSessionNativeNotificationSink
    implements HostSessionNativeNotificationSink {
  DefaultHostSessionNativeNotificationSink({
    OutreachNotificationSink? outreachSink,
    this.localService,
  }) : _outreachSink = outreachSink ?? const ChannelOutreachNotificationSink();

  final OutreachNotificationSink _outreachSink;
  final NotificationService? localService;

  @override
  Future<bool> showHostSessionNotice({
    required String itemId,
    required String sessionId,
    required String title,
    required String body,
    required bool isHostAsk,
  }) async {
    try {
      final OutreachNotificationResult res = await _outreachSink.postOutreach(
        itemId: itemId,
        title: title,
        body: body,
      );
      if (res.isPosted) return true;
    } on Object catch (error) {
      AppLogger.instance.w(
        '原生系统通知通道投递异常 type=${error.runtimeType}',
        tag: LogTag.worker,
      );
    }
    final NotificationService? fallback = localService;
    if (fallback == null) return false;
    try {
      await fallback.showHostAsk(
        eventId: itemId,
        sessionId: sessionId,
        title: title,
        body: body,
      );
      return true;
    } on Object catch (error) {
      AppLogger.instance.w(
        '本地通知兜底投递异常 type=${error.runtimeType}',
        tag: LogTag.worker,
      );
      return false;
    }
  }
}

/// 电脑自开顶层根会话的原生系统通知调度中心（零 `AttentionInbox`、零大模型调用）。
class PartnerNotificationCenter {
  PartnerNotificationCenter({
    HostSessionNativeNotificationSink? sink,
    this.isViewingForeground,
  }) : _sink = sink ?? DefaultHostSessionNativeNotificationSink();

  static PartnerNotificationCenter _instance = PartnerNotificationCenter();

  /// 进程级唯一实例。
  static PartnerNotificationCenter get instance => _instance;

  /// 测试替换进程级实例。
  static void setInstanceForTesting(PartnerNotificationCenter center) {
    _instance = center;
  }

  /// 测试重置进程级实例。
  static void resetForTesting() {
    _instance = PartnerNotificationCenter();
  }

  final HostSessionNativeNotificationSink _sink;
  final bool Function(String sessionId)? isViewingForeground;

  /// 当前正在远控页前台查看的电脑会话 id（离开远控页时清空为 null）。
  ///
  /// 只服务旧调用方与既有单测；投递前的真判定走 [isViewingEvent]。
  String? _foregroundRemoteSessionId;

  /// 一次前台查看的完整身份；null = 没有可证实的查看。
  ForegroundViewing? _viewing;

  /// 看过的同一事件（主机 + 会话 + 序号），离开后不再转述。
  final Set<String> _seenWhileViewing = <String>{};
  static const int _kMaxSeenKeys = 512;

  /// 幂等去重表（有界 FIFO，避免重复弹窗）。
  final Set<String> _notifiedKeys = <String>{};
  static const int _kMaxDedupeKeys = 512;

  /// 记录远控工作台前台当前正在查看的会话（传入 null 表示已离开远控页）。
  void setForegroundRemoteSession(String? sessionId) {
    final String? clean = sessionId?.trim();
    _foregroundRemoteSessionId = (clean == null || clean.isEmpty)
        ? null
        : clean;
  }

  /// 查询用户当前是否在远控页前台查看 [sessionId]。
  bool isViewingSessionInForeground(String sessionId) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return false;
    final bool Function(String)? custom = isViewingForeground;
    if (custom != null) return custom(sid);
    return _foregroundRemoteSessionId == sid;
  }

  /// 开始一次前台查看（导航层）：正文还没上屏，[isViewingEvent] 此时一律为假。
  void beginForegroundViewing({
    required String hostId,
    required String sessionId,
    required int generation,
    required int viewEpoch,
  }) {
    final String h = hostId.trim();
    final String s = sessionId.trim();
    if (h.isEmpty || s.isEmpty) return;
    _viewing = ForegroundViewing(
      hostId: h,
      sessionId: s,
      generation: generation,
      viewEpoch: viewEpoch,
    );
  }

  /// 正文已上屏：只有同一页面代次才认。
  void markForegroundBodyRendered({required int viewEpoch}) {
    final ForegroundViewing? v = _viewing;
    if (v == null || v.viewEpoch != viewEpoch) return;
    _viewing = ForegroundViewing(
      hostId: v.hostId,
      sessionId: v.sessionId,
      generation: v.generation,
      viewEpoch: v.viewEpoch,
      bodyRendered: true,
      covered: v.covered,
    );
  }

  /// 被别的页面盖住 / 恢复（只有同一页面代次才认）。
  void setForegroundCovered({required int viewEpoch, required bool covered}) {
    final ForegroundViewing? v = _viewing;
    if (v == null || v.viewEpoch != viewEpoch) return;
    _viewing = ForegroundViewing(
      hostId: v.hostId,
      sessionId: v.sessionId,
      generation: v.generation,
      viewEpoch: v.viewEpoch,
      bodyRendered: v.bodyRendered,
      covered: covered,
    );
  }

  /// 离开：只有同一页面代次才清，旧实例销毁不会清掉新实例的查看状态。
  void endForegroundViewing({required int viewEpoch}) {
    final ForegroundViewing? v = _viewing;
    if (v == null || v.viewEpoch != viewEpoch) return;
    _viewing = null;
  }

  /// 这条事件此刻是不是「用户正在看」。
  ///
  /// 同主机、同会话、同一连接代次、正文已上屏、没被盖住，缺一不可；
  /// 任一不成立都按「没在看」处理（安全方向：宁可多一条通知，不漏一条）。
  bool isViewingEvent({
    required String hostId,
    required String sessionId,
    required int generation,
    required int seq,
  }) {
    final ForegroundViewing? v = _viewing;
    if (v == null || !v.bodyRendered || v.covered) return false;
    if (v.hostId != hostId.trim() ||
        v.sessionId != sessionId.trim() ||
        v.generation != generation) {
      return false;
    }
    _rememberSeen(hostId: v.hostId, sessionId: v.sessionId, seq: seq);
    return true;
  }

  /// 这条事件是不是在查看期间已经看过（离开后不再转述）。
  bool wasSeenWhileViewing({
    required String hostId,
    required String sessionId,
    required int seq,
  }) => _seenWhileViewing.contains('$hostId|$sessionId|$seq');

  void _rememberSeen({
    required String hostId,
    required String sessionId,
    required int seq,
  }) {
    if (_seenWhileViewing.length >= _kMaxSeenKeys) _seenWhileViewing.clear();
    _seenWhileViewing.add('$hostId|$sessionId|$seq');
  }

  /// 对符合条件的电脑自开顶层根会话投递一条简洁的原生系统通知。
  ///
  /// 严守双轨隔离：本方法只触达系统通知栏，**绝不**写入 `AttentionInbox`，
  /// **绝不**触发任何伙伴大模型轮次。
  Future<HostSessionNotificationOutcome> notifyUserStartedHostSession({
    required String sessionId,
    required String eventKey,
    required String title,
    required String summary,
    required bool isHostAsk,
    bool isSubSession = false,
    bool hasPartnerAssignment = false,
    bool mutedOnBoard = false,
    int toolCallCount = 0,
    String lastReplyText = '',
    bool hasMeaningfulWorkpad = false,
    String hostId = '',
    int generation = -1,
    int eventSeq = 0,
  }) async {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return HostSessionNotificationOutcome.suppressedLowSignal;
    if (isSubSession) {
      return HostSessionNotificationOutcome.suppressedSubSession;
    }
    if (hasPartnerAssignment) {
      return HostSessionNotificationOutcome.suppressedPartnerAssigned;
    }
    if (mutedOnBoard) {
      return HostSessionNotificationOutcome.suppressedMuted;
    }
    // 严格判定：同主机 + 同会话 + 同连接代次 + 正文已上屏 + 没被盖住。
    // 旧回调（不传主机与代次）按「没在看」处理，只多一条通知，不漏一条。
    if (hostId.trim().isNotEmpty &&
        generation >= 0 &&
        isViewingEvent(
          hostId: hostId,
          sessionId: sid,
          generation: generation,
          seq: eventSeq,
        )) {
      return HostSessionNotificationOutcome.suppressedForeground;
    }
    if (!isHostAsk &&
        !hasMeaningfulWorkpad &&
        hostSessionIdleCheck(
          toolCallCount: toolCallCount,
          lastReplyText: lastReplyText,
        )) {
      return HostSessionNotificationOutcome.suppressedLowSignal;
    }

    final String dedupeKey = '$hostId#$sid#${eventKey.trim()}';
    if (_notifiedKeys.contains(dedupeKey)) {
      return HostSessionNotificationOutcome.suppressedDuplicate;
    }

    final String cleanTitle = _buildNoticeTitle(
      rawTitle: title,
      isHostAsk: isHostAsk,
    );
    final String cleanBody = _buildNoticeBody(
      rawSummary: summary,
      rawLastReply: lastReplyText,
      isHostAsk: isHostAsk,
    );
    final String itemId = 'host-session:$sid:${eventKey.trim()}';

    final bool posted = await _sink.showHostSessionNotice(
      itemId: itemId,
      sessionId: sid,
      title: cleanTitle,
      body: cleanBody,
      isHostAsk: isHostAsk,
    );
    if (!posted) {
      return HostSessionNotificationOutcome.unavailable;
    }
    if (_notifiedKeys.length >= _kMaxDedupeKeys) {
      _notifiedKeys.clear();
    }
    _notifiedKeys.add(dedupeKey);
    return HostSessionNotificationOutcome.posted;
  }

  static String _buildNoticeTitle({
    required String rawTitle,
    required bool isHostAsk,
  }) {
    final String clean = rawTitle.replaceAll(RegExp(r'\s+'), ' ').trim();
    final String clipped = _clipText(clean, 36);
    if (isHostAsk) {
      return clipped.isEmpty ? '电脑任务等你确认' : '电脑任务等你确认：$clipped';
    }
    return clipped.isEmpty ? '电脑任务已完成' : '电脑任务已完成：$clipped';
  }

  static String _buildNoticeBody({
    required String rawSummary,
    required String rawLastReply,
    required bool isHostAsk,
  }) {
    final String candidate = rawSummary.trim().isNotEmpty
        ? rawSummary.trim()
        : rawLastReply.trim();
    final String flat = candidate.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.isNotEmpty) {
      return _clipText(flat, 100);
    }
    return isHostAsk ? '点开查看并答复电脑端提问' : '点开看板或远控查看最新结果';
  }

  static String _clipText(String input, int maxChars) {
    final List<int> runes = input.runes.toList(growable: false);
    if (runes.length <= maxChars) return input;
    return '${String.fromCharCodes(runes.take(maxChars - 1))}…';
  }
}

/// 一次前台查看的身份：主机、会话、连接代次、页面代次，以及正文是否真的上了屏。
///
/// 只有五项同时成立才算「用户正在看这一条」：主机一致防串台，连接代次防重连后的
/// 旧回调，页面代次防旧页面销毁清掉新页面的状态，正文上屏防「导航了但还没加载」。
class ForegroundViewing {
  const ForegroundViewing({
    required this.hostId,
    required this.sessionId,
    required this.generation,
    required this.viewEpoch,
    this.bodyRendered = false,
    this.covered = false,
  });

  final String hostId;
  final String sessionId;

  /// 连接代次（`RemoteSessionPort.generation`）。
  final int generation;

  /// 页面代次（远控控制器的 `_openEpoch`）：旧页面不能撤销新页面。
  final int viewEpoch;

  /// 正文是否已经上屏（未加载正文不算在看）。
  final bool bodyRendered;

  /// 是否被别的页面盖住（路由不是当前路由）。
  final bool covered;

  @override
  String toString() =>
      'ForegroundViewing($hostId|$sessionId, gen=$generation, epoch=$viewEpoch, '
      'body=$bodyRendered, covered=$covered)';
}
