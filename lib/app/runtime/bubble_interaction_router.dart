/// 原生悬浮气泡交互与按钮点击的单写 Dart 路由器（V1.6-W2）。
///
/// Kotlin 侧只管展示卡片与把点击通过 `onBubbleInteraction` 上报，绝不碰业务表。
/// 本路由器统一收敛：
/// - `complete_task`：强制走 `TaskRepository.readTask`（ReadGuard）后再调 `completeTaskWithSuccession`，并刷新提醒与观察计划窗缓存；
/// - `snooze_reminder`：转调 `ReminderService.scheduleSnooze` 重排系统闹钟；
/// - `back_to_task` / `take_break`：通知 `ObservationRuntime` 清理冷却或暂停该计划窗；
/// - `open_quick_chat` / `body_tap`：触发路线 B 统一快聊（携带可选气泡上下文）；
/// - `open_full_page`：唤起完整会话界面；
/// - `dismiss` / `swipe_dismiss` / `timeout`：仅结构化记日志，不改任务表。
library;

import 'dart:async';

import '../../business/task_repository.dart';
import '../../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../../data/partner_data_layer.dart';
import '../../observe/care/care_models.dart';
import '../../observe/observation_runtime.dart';
import '../../present/bridge_impl.dart' show MethodChannelPresentBridge;
import '../../present/bridge_protocol.dart';
import '../../present/bubble_action_normalizer.dart';
import '../../services/reminder/reminder_service.dart';
import '../app.dart';
import '../bootstrap.dart' as boot;
import 'app_runtime_container.dart';
import 'home_shell_drafts.dart' as home_shell_drafts;
import 'observation_bootstrap.dart' as observation_bootstrap;

class BubbleInteractionRouter {
  BubbleInteractionRouter({
    TaskRepository Function()? resolveTaskRepository,
    ReminderService? Function()? resolveReminderService,
    ObservationRuntime? Function()? resolveObservationRuntime,
    Future<void> Function()? refreshPlannedWindows,
    void Function({required bool external, String? contextNote})?
    onOpenQuickChat,
    void Function(String? draft)? onOpenFullConversation,
  }) : _resolveTaskRepo = resolveTaskRepository ?? _defaultTaskRepo,
       _resolveReminders =
           resolveReminderService ?? (() => ReminderService.instance),
       _resolveObsRuntime =
           resolveObservationRuntime ??
           (() => AppRuntimeContainer.instance.observationRuntime),
       _refreshPlannedWindows =
           refreshPlannedWindows ??
           observation_bootstrap.refreshPlannedWindowsIfAvailable,
       _onOpenQuickChat = onOpenQuickChat ?? _defaultOpenQuickChat,
       _onOpenFullConversation =
           onOpenFullConversation ??
           ((String? draft) =>
               home_shell_drafts.openFullConversationFromNative(draft ?? ''));

  static final BubbleInteractionRouter instance = BubbleInteractionRouter();

  final TaskRepository? Function() _resolveTaskRepo;
  final ReminderService? Function() _resolveReminders;
  final ObservationRuntime? Function() _resolveObsRuntime;
  final Future<void> Function() _refreshPlannedWindows;
  final void Function({required bool external, String? contextNote})
  _onOpenQuickChat;
  final void Function(String? draft) _onOpenFullConversation;

  StreamSubscription<BubbleInteractionReport>? _sub;

  /// 幂等绑定通道上的气泡交互事件流。
  void attach(MethodChannelPresentBridge bridge) {
    _sub?.cancel();
    _sub = bridge.bubbleInteractions.listen((BubbleInteractionReport report) {
      unawaited(handle(report));
    });
  }

  Future<void> dispose() async {
    await _sub?.cancel();
    _sub = null;
  }

  /// 处理单条气泡交互事件，返回是否执行了有效动作。
  Future<bool> handle(BubbleInteractionReport report) async {
    try {
      if (report.event == 'swipe_dismiss' || report.event == 'timeout') {
        AppLogger.instance.d('气泡收起 event=${report.event}', tag: LogTag.ui);
        final String? dismissId = report.payload['decisionId']?.trim();
        if (dismissId != null && dismissId.isNotEmpty) {
          final ObservationRuntime? dismissRt = _resolveObsRuntime();
          if (dismissRt != null) {
            _applyCareResponse(
              dismissRt,
              decisionId: dismissId,
              response: const CareResponse(kind: CareResponseKind.dismissIgnore),
              payload: report.payload,
            );
          }
        }
        return true;
      }
      if (report.event == 'body_tap') {
        final String? tapDecision = report.payload['decisionId']?.trim();
        if (tapDecision != null && tapDecision.isNotEmpty) {
          _ensureCareAcknowledged(
            _resolveObsRuntime(),
            decisionId: tapDecision,
            payload: report.payload,
          );
        }
        final String note = report.bubbleText.trim();
        _onOpenQuickChat(
          external: report.external,
          contextNote: note.isEmpty ? null : note,
        );
        return true;
      }

      final BubbleActionKind? kind = report.actionKind;
      if (kind == null) {
        return false;
      }
      switch (kind) {
        case BubbleActionKind.dismiss:
          final ObservationRuntime? dismissRuntime = _resolveObsRuntime();
          final String? dismissDecision = report.payload['decisionId']?.trim();
          if (dismissRuntime != null &&
              dismissDecision != null &&
              dismissDecision.isNotEmpty) {
            _applyCareResponse(
              dismissRuntime,
              decisionId: dismissDecision,
              response: const CareResponse(
                kind: CareResponseKind.dismissIgnore,
              ),
              payload: report.payload,
            );
          }
          return true;

        case BubbleActionKind.completeTask:
          final int? taskId = _parseTaskId(report.payload);
          if (taskId == null) return false;
          final TaskRepository? repo = _resolveTaskRepo();
          if (repo == null) return false;
          // 强制先过 ReadGuard，未读即拒。
          final TaskRow? existing = await repo.readTask(taskId);
          if (existing == null) return false;
          final CompletionResult result = await repo.completeTaskWithSuccession(
            taskId,
          );
          if (!result.ok) return false;
          await _resolveReminders()?.onTaskChanged(now: DateTime.now());
          await _refreshPlannedWindows();
          AppLogger.instance.i(
            '气泡快捷完成任务 task=$taskId code=${result.code}',
            tag: LogTag.db,
          );
          return true;

        case BubbleActionKind.snoozeReminder:
          final int taskId = _parseTaskId(report.payload) ?? -1;
          final String occurrenceId =
              report.payload['occurrenceId']?.trim().isNotEmpty == true
              ? report.payload['occurrenceId']!.trim()
              : (report.bubbleId.isNotEmpty
                    ? report.bubbleId
                    : 'snooze_${DateTime.now().millisecondsSinceEpoch}');
          final String title =
              report.payload['title']?.trim().isNotEmpty == true
              ? report.payload['title']!.trim()
              : '待办提醒';
          final int minutes =
              (int.tryParse(report.payload['minutes'] ?? '') ?? 10).clamp(
                1,
                180,
              );
          final ReminderService? reminders = _resolveReminders();
          if (reminders == null) return false;
          final String result = await reminders.scheduleSnooze(
            taskId: taskId,
            occurrenceId: occurrenceId,
            title: title,
            delay: Duration(minutes: minutes),
          );
          return result == 'ok';

        case BubbleActionKind.backToTask:
          final String? rawTaskId = report.payload['taskId']?.trim();
          final ObservationRuntime? runtime = _resolveObsRuntime();
          if (runtime == null) return true;
          final String? decisionId = report.payload['decisionId']?.trim();
          if (decisionId != null && decisionId.isNotEmpty) {
            _applyCareResponse(
              runtime,
              decisionId: decisionId,
              response: const CareResponse(kind: CareResponseKind.backToTask),
              payload: report.payload,
            );
          } else if (rawTaskId != null && rawTaskId.isNotEmpty) {
            runtime.clearWindowCooldown(rawTaskId);
          }
          return true;

        case BubbleActionKind.takeBreak:
          final String? rawTaskId = report.payload['taskId']?.trim();
          final int minutes =
              (int.tryParse(report.payload['minutes'] ?? '') ?? 10).clamp(
                1,
                120,
              );
          final ObservationRuntime? runtime = _resolveObsRuntime();
          if (runtime == null) return true;
          final String? decisionId = report.payload['decisionId']?.trim();
          if (decisionId != null && decisionId.isNotEmpty) {
            _applyCareResponse(
              runtime,
              decisionId: decisionId,
              response: CareResponse(
                kind: CareResponseKind.restOnly,
                restSeconds: minutes * 60,
              ),
              payload: report.payload,
            );
          } else if (rawTaskId != null && rawTaskId.isNotEmpty) {
            runtime.pauseWindow(rawTaskId, Duration(minutes: minutes));
          }
          return true;

        case BubbleActionKind.thisIsCourse:
          final ObservationRuntime? runtime = _resolveObsRuntime();
          if (runtime == null) return false;
          final CareResponse response = CareResponse(
            kind: CareResponseKind.thisResourceIsCourse,
            resourceTopicKey: report.payload['resourceTopicKey']?.trim(),
          );
          final String? decisionId = report.payload['decisionId']?.trim();
          if (decisionId != null && decisionId.isNotEmpty) {
            _applyCareResponse(
              runtime,
              decisionId: decisionId,
              response: response,
              payload: report.payload,
            );
          } else {
            runtime.respondToCare(
              occurrenceId: report.payload['taskId']?.trim() ?? '',
              response: response,
            );
          }
          return true;

        case BubbleActionKind.remindAfter:
          final ObservationRuntime? runtime = _resolveObsRuntime();
          if (runtime == null) return false;
          final int seconds = report.payload['seconds'] != null
              ? (int.tryParse(report.payload['seconds']!) ?? 600).clamp(1, 3600)
              : ((int.tryParse(report.payload['minutes'] ?? '') ?? 10).clamp(
                      1,
                      60,
                    ) *
                    60);
          final CareResponse response = CareResponse(
            kind: CareResponseKind.remindAfter,
            remindAfterSeconds: seconds,
            actionId: report.payload['actionId']?.trim(),
          );
          final String? decisionId = report.payload['decisionId']?.trim();
          final CareResponseOutcome outcome =
              decisionId != null && decisionId.isNotEmpty
              ? _applyCareResponse(
                  runtime,
                  decisionId: decisionId,
                  response: response,
                  payload: report.payload,
                )
              : runtime.respondToCare(
                  occurrenceId: report.payload['taskId']?.trim() ?? '',
                  response: response,
                );
          final CareScheduledAlarm? alarm = outcome.alarm;
          if (outcome.applied && outcome.alarmCreated && alarm != null) {
            final ReminderService? reminders = _resolveReminders();
            if (reminders != null) {
              await reminders.coordinator.sink.schedule(
                alarmKey: 0x40000000 | (alarm.alarmId.hashCode & 0x0fffffff),
                triggerAt: DateTime.fromMillisecondsSinceEpoch(
                  alarm.triggerAtMs,
                ),
                occurrenceId: 'care:${alarm.alarmId}',
                title: report.payload['title']?.trim().isNotEmpty == true
                    ? report.payload['title']!.trim()
                    : '计划提醒',
                body: '说好到点回来继续，别错过。',
                alarmKind: 'promise_wake',
              );
            }
          }
          return true;

        case BubbleActionKind.openQuickChat:
          final String? ctx = report.payload['title']?.trim().isNotEmpty == true
              ? report.payload['title']!.trim()
              : (report.bubbleText.trim().isNotEmpty
                    ? report.bubbleText.trim()
                    : null);
          _onOpenQuickChat(external: report.external, contextNote: ctx);
          return true;

        case BubbleActionKind.openFullPage:
          _onOpenFullConversation(null);
          if (report.external) {
            await boot.presentBridge?.expandQuickChatToFull();
          }
          return true;
      }
    } catch (error) {
      AppLogger.instance.w(
        '气泡交互路由失败 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
      return false;
    }
  }

  static int? _parseTaskId(Map<String, String> payload) {
    final String? raw = payload['taskId']?.trim();
    if (raw == null || raw.isEmpty) return null;
    final String stripped = raw.startsWith('task:') ? raw.substring(5) : raw;
    final int? parsed = int.tryParse(stripped);
    return (parsed != null && parsed > 0) ? parsed : null;
  }

  static CareResponseOutcome _applyCareResponse(
    ObservationRuntime runtime, {
    required String decisionId,
    required CareResponse response,
    required Map<String, String> payload,
  }) {
    _ensureCareAcknowledged(
      runtime,
      decisionId: decisionId,
      payload: payload,
    );
    final String? occurrence = runtime.careCoordinator
            .decision(decisionId)
            ?.occurrenceId ??
        payload['taskId']?.trim();
    final String ref = occurrence == null ? '' : occurrence.trim();
    final int expectedPlanVersion =
        int.tryParse(payload['planVersion'] ?? '') ??
        (ref.isEmpty ? null : runtime.careCoordinator.planState(ref)?.planVersion) ??
        1;
    return runtime.applyCareResponse(
      decisionId: decisionId,
      response: response,
      expectedPlanVersion: expectedPlanVersion,
    );
  }

  static void _ensureCareAcknowledged(
    ObservationRuntime? runtime, {
    required String decisionId,
    required Map<String, String> payload,
  }) {
    if (runtime == null) return;
    final CareEpisodeRecord? record = runtime.careCoordinator.decision(decisionId);
    if (record == null || record.state != CareDecisionState.prepared) return;
    runtime.ackCarePresentation(
      decisionId: decisionId,
      deviceId: runtime.careCoordinator
              .planState(record.occurrenceId)
              ?.sourceDevice ??
          'android-main',
      shownAt: runtime.careCoordinator.now(),
      presentationRef: 'bubble-action:${payload['actionId'] ?? 'tap'}',
      now: runtime.careCoordinator.now(),
    );
  }

  static TaskRepository? _defaultTaskRepo() {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    return DshPartnerApp.sharedTaskRepository(layer);
  }

  static void _defaultOpenQuickChat({
    required bool external,
    String? contextNote,
  }) {
    if (contextNote != null && contextNote.trim().isNotEmpty) {
      AppRuntimeContainer.instance.quickChatBubbleContext = contextNote.trim();
    }
    AppRuntimeContainer.instance.openQuickChat(external: external);
  }
}
