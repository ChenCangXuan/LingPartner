/// T9 触达（契约 `02` §2.2.2B T9；仲裁规则见 `07` §7.13）。
///
/// 三个能力：发主动气泡、发通知、排锁屏唤醒。
///
/// **仲裁在端口侧，不在工具层**（§7.13）：能不能发、压不压、走哪个信道、
/// 是否与别的触达冲突，是 `07` 在场包判定的一部分。工具层如果自己做抑制，
/// 就会出现两套判定——而这两套一定会分叉（一套知道用户在打字，另一套不知道）。
/// 所以这里只做参数形状校验 + 把端口的裁决**原样**交回模型，包括被压制的情形。
///
/// 被压制不是失败：返回 `ToolResult.ok` 带 `outcome: 'suppressed'`。
/// 把它做成 fail 会诱导模型重试，而重试正是触达最不该做的事。
library;

import 'dart:async';

import '../../business/reminder_schedule.dart';
import '../../present/bubble_action_normalizer.dart';
import '../event_batch.dart';
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

abstract final class OutreachToolNames {
  static const String sendBubble = 'outreach_send_bubble';
  static const String sendNotification = 'outreach_send_notification';
  static const String scheduleWake = 'outreach_schedule_wake';
}

String? admittedReminderKey(AttentionItem item) {
  const String prefix = 'reminder_due:';
  if (item.kind != AttentionKind.reminderDue || !item.id.startsWith(prefix)) {
    return null;
  }
  final String key = item.id.substring(prefix.length);
  if (!ReminderSlot.isLedgerKey(key)) return null;
  // 按原键往返，拒绝隐式修正的越界日期、前导零、空白等非规范键。
  final DateTime? at = DateTime.tryParse('${key.split('@').last}Z');
  if (at == null) return null;
  final int? taskId = ReminderSlot.taskIdOfKey(key);
  return ReminderSlot.keyForAt(taskId: taskId, at: at) == key ? key : null;
}

/// 跟随本次已准入的模型调用，既不改提示词，也没有跨会话共享的“上一条提醒”。
final Object _reminderZone = Object();
Future<T> withSingleReminder<T>(
  List<AttentionItem> admitted,
  Future<T> Function() run,
) {
  final String? key = admitted.length == 1 ? admittedReminderKey(admitted.single) : null;
  if (key == null) return run();
  return runZoned(run, zoneValues: <Object?, Object?>{_reminderZone: key});
}

const String kPromiseDeliveryReceiptKey = '_promiseDelivery';
const String kPromiseDeliveryAppendix =
    '这是一条到点承诺。请先真正兑现它，并调用现有触达工具'
    '（outreach_send_bubble 或 outreach_send_notification）把内容发到实际渠道；'
    '只有工具返回送达或去重回执、且本轮回复成功保存并可见后，系统才会记作已兑现。'
    '只回复正文、没有触达回执不算兑现。';
final Object _promiseDeliveryZone = Object();

class _PromiseCallScope {
  const _PromiseCallScope({
    required this.autoBindId,
    required this.promiseIds,
  });

  final String? autoBindId;
  final Set<String> promiseIds;
}

/// 给本轮唯一的到期承诺建立工具回执作用域。
///
/// 只有本轮确实只准入这一条承诺时，才允许模型不知道内部编号也把触达工具
/// 绑定到它；混入用户输入、报告或紧急事项时不自动绑定，必须由工具参数明确
/// 指向该承诺，避免把回复别的事误算成兑现承诺。
Future<T> withPromiseDelivery<T>(
  List<AttentionItem> admitted,
  Future<T> Function() run,
) {
  final Set<String> ids = <String>{
    for (final AttentionItem item in admitted)
      if (item.kind == AttentionKind.promiseOrSilence &&
          item.id.startsWith('promise:') &&
          item.id.length > 'promise:'.length)
        item.id,
  };
  if (ids.isEmpty) return run();
  final String? autoBindId =
      admitted.length == 1 && ids.length == 1 ? ids.single : null;
  return runZoned(
    run,
    zoneValues: <Object?, Object?>{
      _promiseDeliveryZone: _PromiseCallScope(
        autoBindId: autoBindId,
        promiseIds: Set<String>.unmodifiable(ids),
      ),
    },
  );
}

_PromiseCallScope? _currentPromiseScope() =>
    Zone.current[_promiseDeliveryZone] as _PromiseCallScope?;

String _trimmed(Object? value) => value?.toString().trim() ?? '';

Map<String, Object?> _withPromiseReceipt(
  DomainRecord result,
  String promiseId, {
  String? requestedChannelKey,
}) {
  final String outcome = _trimmed(result['outcome']);
  final String surface = _trimmed(result['surface']);
  if (outcome != 'delivered' && outcome != 'deduped') return result;
  if (surface != 'overlay-bubble' && surface != 'outreach-notification') {
    return result;
  }
  final String returnedChannel = _trimmed(result['channelKey']);
  final String requested = requestedChannelKey?.trim() ?? '';
  if (requested.isNotEmpty &&
      returnedChannel.isNotEmpty &&
      requested != returnedChannel) {
    return result;
  }
  final String channelKey = returnedChannel.isNotEmpty
      ? returnedChannel
      : requested;
  return <String, Object?>{
    ...result,
    kPromiseDeliveryReceiptKey: <String, Object?>{
      'promiseId': promiseId,
      'channel': surface,
      if (channelKey.isNotEmpty) 'channelKey': channelKey,
      'outcome': outcome,
    },
  };
}

String? reminderBubbleKey(Map<String, Object?> args, String? single) {
  final String? explicit = args['occurrenceId']?.toString().trim();
  if (explicit != null && explicit.isNotEmpty) return explicit;
  if (single == null) return null;
  // 明确指定其它事件、会话或任务时不能擅自消费这次提醒。
  if (['sessionId', 'dedupeKey'].any((k) => (args[k]?.toString().trim() ?? '').isNotEmpty)) {
    return null;
  }
  final String task = (args['taskId']?.toString().trim() ?? '').replaceFirst(RegExp(r'^task:'), '');
  if (task.isNotEmpty && task != (ReminderSlot.taskIdOfKey(single) ?? 0).toString()) return null;
  return single;
}

/// 主动气泡正文上限（字符）。
///
/// 气泡是**悬浮层**上的一两行字，不是对话。超了就该改写成一句话或走对话消息，
/// 而不是让它把界面撑爆——这个数值是给模型的硬提醒，不是软建议。
const int kBubbleTextLimit = 160;

/// 构建 T9 族。
List<RouterTool> buildOutreachTools({required OutreachPort port}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: OutreachToolNames.sendBubble,
          family: RouterToolFamilies.outreach,
          description: '发一条主动气泡（悬浮层）。正文 ≤$kBubbleTextLimit 字符。'
              '是否真发由触达仲裁定，返回 outcome: delivered | suppressed(+原因)。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'text': param('string', '气泡正文；仅引用原话时用行首 > ，重点用 **加粗**'),
              'sessionId': param('string', '落进哪个会话；不给是主对话'),
              'priority': param('integer', '优先级，默认 0'),
              'dedupeKey': param('string', '幂等键：同键在窗口内只发一条'),
              'category': param('string', '气泡分类标签（如 提醒 / 计划关心）'),
              'taskId': param('string', '关联任务 id'),
              'occurrenceId': param('string', '关联提醒触发实例 id'),
              'durationMs': param('integer', '停留毫秒数（可选，不给按默认时长）'),
              'important': param('boolean', '是否重要气泡'),
              'actions': param(
                'array',
                '按钮列表（至多3个，标签≤6字）[{id, label, kind, payload}]。'
                'kind 只可用 ${BubbleActionKind.values.map((e) => e.wire).join(", ")}。'
                '任务动作带 payload.taskId，延后带 minutes；打开完整对话不是批准操作。',
              ),
            },
            required: const <String>['text'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String text = ToolArgs.needStringNamed(args, 'text', 'text');
          if (text.length > kBubbleTextLimit) {
            return ToolResult.fail(
              'bad_argument:text(气泡正文 ≤$kBubbleTextLimit 字符，本次 ${text.length}；'
              '长内容请走对话消息)',
            );
          }
          final List<DomainRecord> rawActions = args['actions'] == null
              ? const <DomainRecord>[]
              : ToolArgs.needMapList(args, 'actions');
          final List<BubbleActionButton> normalizedButtons =
              BubbleActionNormalizer.normalizeList(rawActions);
          final List<DomainRecord> normalizedActions = <DomainRecord>[
            for (final BubbleActionButton b in normalizedButtons) b.toJson(),
          ];
          final _PromiseCallScope? promiseScope = _currentPromiseScope();
          final String explicitOccurrence =
              _trimmed(ToolArgs.optString(args, 'occurrenceId'));
          final String explicitDedupe =
              _trimmed(ToolArgs.optString(args, 'dedupeKey'));
          String? promiseId;
          String? autoOccurrence;
          if (promiseScope != null) {
            final bool matchesOccurrence = explicitOccurrence.isNotEmpty &&
                promiseScope.promiseIds.contains(explicitOccurrence);
            final bool matchesDedupe = explicitOccurrence.isEmpty &&
                explicitDedupe.isNotEmpty &&
                promiseScope.promiseIds.contains(explicitDedupe);
            final bool noConflict = explicitOccurrence.isEmpty &&
                explicitDedupe.isEmpty &&
                _trimmed(ToolArgs.optString(args, 'sessionId')).isEmpty &&
                _trimmed(ToolArgs.optString(args, 'taskId')).isEmpty;
            if (matchesOccurrence) {
              promiseId = explicitOccurrence;
            } else if (matchesDedupe) {
              promiseId = explicitDedupe;
            } else if (noConflict && promiseScope.autoBindId != null) {
              promiseId = promiseScope.autoBindId;
              autoOccurrence = promiseId;
            }
          }
          final String? reminderOccurrence = reminderBubbleKey(
            args,
            Zone.current[_reminderZone] as String?,
          );
          final String? occurrenceId = explicitOccurrence.isNotEmpty
              ? explicitOccurrence
              : (reminderOccurrence ?? autoOccurrence);
          final DomainRecord result = await port.sendBubble(
            text: text,
            sessionId: ToolArgs.optString(args, 'sessionId'),
            priority: ToolArgs.optInt(args, 'priority') ?? 0,
            dedupeKey: ToolArgs.optString(args, 'dedupeKey'),
            category: ToolArgs.optString(args, 'category'),
            taskId: ToolArgs.optString(args, 'taskId'),
            occurrenceId: occurrenceId,
            durationMs: ToolArgs.optInt(args, 'durationMs'),
            important: ToolArgs.optBool(args, 'important', false),
            actions: normalizedActions.isEmpty ? null : normalizedActions,
          );
          return ToolResult.ok(
            promiseId == null
                ? result
                : _withPromiseReceipt(result, promiseId),
          );
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: OutreachToolNames.sendNotification,
          family: RouterToolFamilies.outreach,
          description: '发一条系统通知（灭屏/回落信道）。同样经触达仲裁；'
              '能力不可用时端口按 §7.8.9 回落并显示原因，不静默双发。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'title': param('string', '通知标题'),
              'body': param('string', '通知正文'),
              'channelKey': param('string', '通知通道；不给用伙伴默认通道'),
              'dedupeKey': param('string', '幂等键'),
            },
            required: const <String>['title', 'body'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final _PromiseCallScope? promiseScope = _currentPromiseScope();
          final String explicitDedupe =
              _trimmed(ToolArgs.optString(args, 'dedupeKey'));
          String? promiseId;
          String? effectiveDedupe =
              explicitDedupe.isEmpty ? null : explicitDedupe;
          if (promiseScope != null) {
            if (explicitDedupe.isNotEmpty &&
                promiseScope.promiseIds.contains(explicitDedupe)) {
              promiseId = explicitDedupe;
            } else if (explicitDedupe.isEmpty &&
                promiseScope.autoBindId != null) {
              promiseId = promiseScope.autoBindId;
              effectiveDedupe = promiseId;
            }
          }
          final String? requestedChannelKey = ToolArgs.optString(
            args,
            'channelKey',
          );
          final DomainRecord result = await port.sendNotification(
            title: ToolArgs.needStringNamed(args, 'title', 'title'),
            body: ToolArgs.needStringNamed(args, 'body', 'body'),
            channelKey: requestedChannelKey,
            dedupeKey: effectiveDedupe,
          );
          return ToolResult.ok(
            promiseId == null
                ? result
                : _withPromiseReceipt(
                    result,
                    promiseId,
                    requestedChannelKey: requestedChannelKey,
                  ),
          );
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: OutreachToolNames.scheduleWake,
          family: RouterToolFamilies.outreach,
          description: '排一次锁屏唤醒（精确闹钟 → 锁屏卡，§7.8.8）。'
              '**只排到未来**；过去时刻拒。这是提醒的投递侧，不产出排程本身'
              '（排程由 T4 的求值器决定）。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'at': param('string', '唤醒时刻（ISO-8601）'),
              'reason': param('string', '为什么唤醒（进锁屏卡与审计）'),
              'taskId': param('string', '关联任务'),
              'now': param('string', '判「是否未来」的基准时刻（不给由端口取）'),
            },
            required: const <String>['at', 'reason'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final DateTime at = ToolArgs.needIso(args, 'at');
          final DateTime? now = ToolArgs.optIso(args, 'now');
          if (now != null && !at.isAfter(now)) {
            return ToolResult.fail(
              'bad_argument:at 必须晚于 now($now 起，给了 $at)',
            );
          }
          final DomainRecord result = await port.scheduleWake(
            at: at,
            reason: ToolArgs.needStringNamed(args, 'reason', 'reason'),
            taskId: ToolArgs.optString(args, 'taskId'),
            now: now,
          );
          return ToolResult.ok(result);
        },
      ),
    ];
