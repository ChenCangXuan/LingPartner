/// 历史下载的流量闸与计数器（`loadBefore` 用，契约 `07` §7.3.2）。
///
/// ## 为什么单独成文件
///
/// `remote_session_port.dart` 里还有另一条施工线在改订阅租约逻辑，把纯数据的
/// 预算/退避/计数拆出来，既能被单测直接构造，也能避免两边在同一个文件里打架。
///
/// ## 三条硬约束（来自实测与宿主插件事实）
///
/// 1. 宿主插件 `ds-harness-remote` 的 `DIRECT_REMOTE_CALL_BYTES` 是 2 MB：单次
///    响应超过它就改走 replay，重连/恢复时**再拉一遍**。所以任何一页都要留在
///    这个阈值之下（这里按 1.5 MB 收口，留出信封与编码余量）。
/// 2. 服务端**会忽略**我们传的 `maxMessages`：实测单页最大 12.3 MB / 468 条。
///    因此不能只靠条数限流，必须在收到之后按字节再截一刀。
/// 3. 缓存命中不该再发网络：旧实现命中缓存后仍然无条件请求，等于白缓存。
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:dsh_client/dsh_client.dart' show SessionLogEvent;

/// 一页历史的体积与条数上限。
class HistoryPageBudget {
  const HistoryPageBudget._();

  /// 宿主插件直返阈值（2 MB）。超过它就会走 replay，等于一次请求拉两遍。
  static const int directReturnBytes = 2 * 1024 * 1024;

  /// 我们给自己定的单页字节上限：比直返阈值低 25%，留给信封与 JSON 编码余量。
  static const int maxPageBytes = directReturnBytes * 3 ~/ 4;

  /// 单页最多要多少条（无论调用方传多大）。
  static const int maxPageMessages = 100;

  /// 把调用方要的条数夹到上限内。
  static int clampMaxMessages(int requested) {
    if (requested <= 0) return 1;
    return requested > maxPageMessages ? maxPageMessages : requested;
  }

  /// 估算一批事件的字节数（抽样放大，口径与 `payload_bytes.dart` 一致）。
  static int bytesOf(List<SessionLogEvent> events) {
    if (events.isEmpty) return 0;
    int total = 0;
    int counted = 0;
    final int sample = math.min(events.length, 10);
    final int step = events.length <= sample ? 1 : events.length ~/ sample;
    for (int i = 0; i < events.length; i += step) {
      total += _one(events[i]);
      counted++;
      if (counted >= sample) break;
    }
    if (counted == 0) return 0;
    return total * events.length ~/ counted;
  }

  static int _one(SessionLogEvent event) {
    try {
      return utf8.encode(jsonEncode(<String, Object?>{
        'seq': event.seq,
        'type': event.type,
        'data': event.data,
      })).length;
    } catch (_) {
      return 0;
    }
  }

  /// 按字节上限截断：**保留序号较大的那一头**（离 `beforeSeq` 最近、
  /// 用户上滑紧接着要看的那些），丢掉更老的。
  ///
  /// 返回 null 表示整页都在预算内，不用截。
  static List<SessionLogEvent>? trimToBudget(
    List<SessionLogEvent> events, {
    int budget = maxPageBytes,
  }) {
    if (events.isEmpty) return null;
    if (bytesOf(events) <= budget) return null;
    // 从尾部（seq 最大）往前累计，装不下就停。
    int total = 0;
    int keepFrom = events.length;
    for (int i = events.length - 1; i >= 0; i--) {
      final int one = _one(events[i]);
      if (total + one > budget && keepFrom < events.length) break;
      total += one;
      keepFrom = i;
    }
    if (keepFrom <= 0) return null;
    return events.sublist(keepFrom);
  }
}

/// 历史下载的累计计数器（诊断快照与「还在不在偷跑流量」的判据）。
///
/// 只有计数：不记会话 id、不记正文、不记路径（`AGENTS` §3.3）。
class HistoryTrafficCounters {
  /// 真正发出去的 `session/page` 次数。
  int requests = 0;

  /// 缓存完整覆盖、一次网络都没发的次数。
  int cacheHits = 0;

  /// 同一 (sessionId, beforeSeq) 并发请求被合并掉的次数。
  int coalesced = 0;

  /// 处于退避期、直接返回本地（或如实失败）的次数。
  int backoffSkipped = 0;

  /// 累计下载字节（估算值）。
  int downloadedBytes = 0;

  /// 超过单页字节上限、被截断过的页数。
  int oversizedPages = 0;

  Map<String, Object?> snapshot() => <String, Object?>{
    'requests': requests,
    'cacheHits': cacheHits,
    'coalesced': coalesced,
    'backoffSkipped': backoffSkipped,
    'downloadedBytes': downloadedBytes,
    'oversizedPages': oversizedPages,
  };
}

/// 历史请求的失败退避（按会话）。
///
/// 旧实现失败即抛，用户一上滑就重撞同一个坏会话；这里按指数推迟，
/// 让「翻不动」变成可预期的短暂失败而不是连环请求。
class HistoryRequestBackoff {
  HistoryRequestBackoff({
    this.baseDelay = const Duration(seconds: 2),
    this.maxDelay = const Duration(seconds: 30),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration baseDelay;
  final Duration maxDelay;
  final DateTime Function() _clock;

  final Map<String, int> _failures = <String, int>{};
  final Map<String, DateTime> _nextAllowed = <String, DateTime>{};

  /// 成功：清掉该会话的退避。
  void recordSuccess(String sessionId) {
    _failures.remove(sessionId);
    _nextAllowed.remove(sessionId);
  }

  /// 失败：按失败次数指数推迟。
  void recordFailure(String sessionId) {
    final int failures = (_failures[sessionId] ?? 0) + 1;
    _failures[sessionId] = failures;
    final int shift = failures > 6 ? 6 : failures;
    final Duration delay = baseDelay * (1 << shift);
    final Duration capped = delay > maxDelay ? maxDelay : delay;
    _nextAllowed[sessionId] = _clock().add(capped);
  }

  /// 现在能不能请求这个会话。
  bool isAllowed(String sessionId) {
    final DateTime? next = _nextAllowed[sessionId];
    if (next == null) return true;
    return !_clock().isBefore(next);
  }

  /// 当前处于退避中的会话数（诊断用）。
  int get backingOffCount => _nextAllowed.length;

  /// 清空（测试隔离）。
  void clear() {
    _failures.clear();
    _nextAllowed.clear();
  }
}