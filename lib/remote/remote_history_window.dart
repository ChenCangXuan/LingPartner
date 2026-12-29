/// 首屏与翻页的窗口大小（契约 07 §7.2.4）。
///
/// 上游默认是 500 条 / 50 轮（官方 Web 客户端的选择），对手机壳太重：
/// 冷启动要多等一屏 500 条，重连时又是一波流量。
/// 本项目改成**首屏 100 条 / 20 轮、翻页 20 条 / 2 轮**。
///
/// 纪律：**不改上游默认值**，只在调用点传参。改默认值等于把选择
/// 塞进 vendored 包，升级时会静默覆盖，而且影响所有使用者。
library;

import 'package:dsh_client/dsh_client.dart';

import 'remote_session_cache.dart';

class RemoteHistoryWindow {
  const RemoteHistoryWindow._();

  /// 首屏：最近 100 条消息 / 20 轮。
  static const int firstScreenMessages = 100;
  static const TurnWindow firstScreenTurns = TurnWindow(20, 2);

  /// 往上翻一页：20 条 / 2 轮。
  static const int pageMessages = 20;
  static const TurnWindow pageTurns = TurnWindow(2, 2);

  /// 首屏的 watch 参数。
  ///
  /// [initialLastSeq] 是本地已持久化的最大 seq（B1）。非负时上游从该游标续接，
  /// 服务端仍会发尾部窗口，本地已有的 seq 不再重灌——这是「本地已有的不重灌」，
  /// 不是「零重复」：每次开流服务端照样发一屏。
  static WatchOptions buildWatchOptions({
    int maxMessages = firstScreenMessages,
    TurnWindow? turnWindow = firstScreenTurns,
    int initialLastSeq = -1,
  }) {
    return WatchOptions(
      maxMessages: maxMessages,
      turnWindow: turnWindow,
      initialLastSeq: initialLastSeq,
    );
  }

  /// 从缓存取首屏参数：本地游标非负时带上它。
  static Future<WatchOptions> buildWatchOptionsFor(
    RemoteSessionCache cache,
    String sessionId, {
    int maxMessages = firstScreenMessages,
    TurnWindow turnWindow = firstScreenTurns,
  }) async {
    final int? cursor = await cache.cursorOf(sessionId);
    return buildWatchOptions(
      maxMessages: maxMessages,
      turnWindow: turnWindow,
      initialLastSeq: cursor ?? -1,
    );
  }
}
