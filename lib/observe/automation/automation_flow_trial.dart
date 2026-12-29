import 'automation_flow.dart';
import 'automation_flow_exchange.dart';
import 'automation_flow_executor.dart';
import 'automation_flow_ports.dart';
import 'automation_flow_store.dart';

typedef TrialReminder = ({
  DateTime at,
  int dayOffset,
  String title,
  String body,
});

/// Runs the same branches and waits on a virtual clock with a private store.
/// No events, permission grants or notification payloads come from the device.
Future<List<TrialReminder>> rehearseReminders(
  AutomationFlow source, {
  bool showParcelExample = true,
  bool confirmed = false,
}) async {
  final flow = source.copyWith(
    enabled: true,
    revision: source.revision == 0 ? 1 : source.revision,
  );
  if (!AutomationFlowExchange.supported(flow)) throw const FormatException();
  final minute = flow.trigger.minuteOfDay!;
  // One synthetic day, without depending on the weekday or timezone of the PC.
  final day = DateTime.utc(2027, 1, 4);
  var now = day.add(Duration(minutes: minute));
  final store = InMemoryAutomationFlowStore();
  await store.saveFlow(flow);
  final notices = <TrialReminder>[];
  final executor = AutomationFlowExecutor(
    store: store,
    clock: () => now,
    waiter: (duration) async {
      now = now.add(duration);
    },
    onNotify: (notice) async {
      notices.add((
        at: now,
        dayOffset: now.difference(day).inDays,
        title: notice.title,
        body: notice.body,
      ));
      return true;
    },
    onCollect: (params) async {
      final since = collectSinceOf(params, now);
      if (since == null) return null;
      return collectParcelsFromNotifications(
        notifications: [
          if (showParcelExample)
            {
              'title': '示例驿站',
              'text': '快件已到菜鸟驿站，取件码 8842',
              'app': 'sms',
              'postedAt': now
                  .subtract(const Duration(minutes: 1))
                  .toIso8601String(),
            },
        ],
        since: since,
      );
    },
  );
  try {
    final result = await executor.start(
      flow,
      instanceKey: 'trial',
      initialVariables: {'ack.confirmed': confirmed.toString()},
    );
    if (result.status != AutomationFlowRunStatuses.succeeded) {
      throw const FormatException();
    }
    return notices;
  } finally {
    executor.dispose();
  }
}
