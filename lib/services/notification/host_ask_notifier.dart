/// 宿主待答提问的通知同步器（W4 P0）。
///
/// **为什么独立成类**：通知服务只负责「发一条通知」，「此刻该有几条通知」
/// 是消费侧的事。协调层给的是待答快照，这里把它折成通知的增删，并用
/// eventId 做幂等键——宿主重投同一请求时通知栏不该叠出好几条。
library;

import '../../remote/host_ask_bridge.dart' show HostAskEntry, HostAskKind;
import 'notification_service.dart' show NotificationService;

class HostAskNotifier {
  HostAskNotifier({NotificationService? service})
    : _service = service ?? NotificationService();

  final NotificationService _service;

  /// 通知正文的截断长度：通知栏展不开整段提问，截太长反而看不到重点。
  static const int maxBodyLength = 120;

  /// 把待答快照折成通知：新增待答显示，已不待答的撤销。
  Future<void> syncPending(List<HostAskEntry> entries) async {
    final Set<String> pendingIds = <String>{};
    final Set<String> tracked = Set<String>.of(_service.trackedHostAskEventIds);

    for (final HostAskEntry entry in entries) {
      if (!entry.isPending) continue;
      final String eventId = entry.request.eventId;
      pendingIds.add(eventId);
      if (tracked.contains(eventId)) continue;
      final String summary = entry.request.summary;
      await _service.showHostAsk(
        eventId: eventId,
        sessionId: entry.request.sessionId,
        title: switch (entry.request.kind) {
          HostAskKind.approval => '有一件事等你批准',
          HostAskKind.question => '有一个问题等你回答',
        },
        body: summary.length > maxBodyLength
            ? summary.substring(0, maxBodyLength)
            : summary,
      );
      tracked.add(eventId);
    }

    for (final String eventId in tracked) {
      if (pendingIds.contains(eventId)) continue;
      await _service.cancelHostAsk(eventId);
    }
  }

  /// 单条撤销（终态事件到达时调用）。
  Future<void> cancel(String eventId) => _service.cancelHostAsk(eventId);

  /// 全部撤销（宿主连接断开时调用）。
  Future<void> cancelAll() => _service.cancelAllHostAsks();
}
