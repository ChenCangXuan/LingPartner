part of 'session_window_session.dart';

/// 写库被拒：回填还没完成，窗口里没有任何可信的 seq 起点。
///
/// 它**不是**「写失败」的泛称：抛它说明「现在根本不许写」，而不是
/// 「写了一次但没成」。两者在 `PartnerReply.writeBackStatusCode` 上是两个
/// 稳定码（`session-history-write-blocked` / `session-history-write-failed`），
/// 因为处置完全不同：前者要重试回填，后者要重试写库。
class SessionHistoryWriteBlocked implements Exception {
  const SessionHistoryWriteBlocked();

  /// 稳定码（进日志、进返回值，不做文案）。
  static const String code = 'session-history-write-blocked';

  @override
  String toString() => 'SessionHistoryWriteBlocked($code)';
}

/// 写库门禁的判定面：调用方在**取号之前**问一句「现在能不能写」。
///
/// 只有「回填未完成 + 窗口为空」这一种状态算阻塞：那时窗口里没有可信的
/// 起点，取号只能从 1 起——而 1 在库里多半已经有原始行。
abstract interface class SessionHistoryWriteGate {
  /// true = 回填未完成且窗口为空：既不许写库，也不许取号。
  bool get historyWriteBlocked;
}

/// 写回链路的**进程内状态**：待重试条目与「已知在库里」的行键。
///
/// ## 为什么它必须挂在窗口持有物上，而不是 runner 里
///
/// 重复的会话写入（重试表 / 已写行键 / 库里已有行键缓存）原本是
/// `PartnerConversationRunner` 的实例字段，而轻量层入口**每提交一次就新建一个
/// runner**（`lib/main.dart::_handleLightweightSubmit`）。实例字段随实例归零，
/// 于是第一轮写失败的 user / assistant 两行在第二轮没有任何人记得：库里从此
/// 留下永久空洞，而第二轮照报 `writeBackFailed=false`，上层看不出缺行。
///
/// 窗口持有物是**进程内只构造一次**的载体（[PartnerSessionWindowCache] 按会话
/// 缓存它），所以「待重试」与「已写」这两张表挂在这里才跨得过 runner 的生命周期。
///
/// **不做跨进程持久化**：进程重启后「哪些行没写进去」这件事由
/// 「库里有哪几行」（session_history）本身回答，另存一份反而会与库分叉。
class SessionWriteBackState {
  /// 本进程确认**已在库里**的行键（普通条目是正 seq，digest 是 `-startSeq`）。
  final Set<int> writtenRowKeys = <int>{};

  /// 库里已有行键的缓存（`null` = 还没读过）。
  Set<int>? storedRowKeys;

  /// 写失败、**还没进库**的条目（下一轮随新条目一起重试）。
  final List<SessionEntry> pendingRetryEntries = <SessionEntry>[];
}
