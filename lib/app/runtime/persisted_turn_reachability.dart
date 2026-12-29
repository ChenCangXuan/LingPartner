/// 进程级回合落库完成后的分层触达分发器（脱离 UI 控制器生命周期）。
library;

import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;

import '../../core/logging/app_logger.dart';
import '../../core/partner/partner_copy.dart';
import '../../core/time/testable_clock.dart';
import '../../observe/care/care_delivery_handoff.dart';
import '../../present/bridge_impl.dart' show MethodChannelPresentBridge;
import '../../present/bridge_protocol.dart' show EnhancedBubblePayload;
import '../../present/bubble_action_normalizer.dart';
import '../../present/inline_emotion_encoder.dart';
import '../../present/lock_screen_redactor.dart';
import '../../present/outreach_dispatcher.dart';
import '../../present/overlay_presence_control.dart';
import '../../present/presence_coordinator.dart';
import '../../router/conversation_runner.dart'
    show PersistedTurnNotice, PartnerReply, PartnerReplyOrigin;
import '../../services/reminder/reminder_service.dart';
import '../bootstrap.dart' as boot;
import '../speak_card_host.dart' show SpeakCardHost;
import './app_runtime_container.dart';
import './emotion_dispatch.dart' show dispatchEmotionIds;

/// 两条模型回复入口只接管确定属于到点事件的一轮，审批、用户输入和混合回合原路放行。
Future<bool> consumeReminderReply(PartnerReply reply, InlineEmotionEncoding inline) async {
  final ReminderService? reminders = ReminderService.instance;
  if (reminders == null || !reply.isReminderOnly || !reply.ok ||
      reply.cancelled || reply.silent || reply.hiddenReply || reply.proposalIds.isNotEmpty) {
    return false;
  }
  final bool handled = await reminders.presentModelReminder(
    occurrenceIds: reply.reminderOccurrenceIds,
    text: inline.text,
    emotions: inline.emotions,
  );
  if (handled) dispatchEmotionIds(inline.markerIds);
  return handled;
}

/// 到点与模型回复复用同一投递器。沿用现有四路在场策略，不为兜底另开窗口。
Future<void> deliverReminderCard(EnhancedBubblePayload payload) async {
  final PresenceCoordinator? coordinator = AppRuntimeContainer.instance.presenceCoordinator;
  final bool locked = AppRuntimeContainer.instance.observationRuntime?.keyguardLocked ?? false;
  final ExternalDeliveryRoute route =
      coordinator?.resolveExternalDeliveryRoute(screenLockedOrOff: locked) ??
      PresenceCoordinator.routeExternalDelivery(
        fullPageVisible: false,
        quickOverlayVisible: false,
        overlayMode: overlayPresenceController.value.mode,
        tempPeekActive: overlayPresenceController.value.tempPeekActive,
        screenLockedOrOff: locked,
      );
  if (route == ExternalDeliveryRoute.inStreamOnly) return;
  if (route == ExternalDeliveryRoute.unreadBadgeOnly) {
    coordinator?.incrementUnread();
    return;
  }
  final bridge = boot.presentBridge;
  bool busy = false;
  if (route == ExternalDeliveryRoute.overlayBubble && bridge != null) {
    try {
      await bridge.showEnhancedBubble(payload);
      return;
    } on PlatformException catch (error) {
      busy = error.code == 'reminder-occupied';
    } catch (_) {
      // 旧包或桥未就绪：仍走原有通知兜底，不假定窗口忙碌。
    }
  }
  final result = await outreachPortForTools()?.sendNotification(
    title: payload.category ?? PartnerCopy.name,
    body: LockScreenRedactor.redact(payload.text).text,
    dedupeKey: 'reminder:${payload.occurrenceId}',
  );
  if (busy && bridge != null &&
      result?['outcome'] != 'delivered' && result?['outcome'] != 'deduped') {
    throw ReminderSurfaceBusy(bridge.bubbleInteractions);
  }
  if (result?['outcome'] != 'delivered' && result?['outcome'] != 'deduped') {
    throw StateError('reminder delivery unavailable');
  }
}

/// 只接收程序已确认的分类，不从正文或模型自填标签推断来源。
enum ExternalBubbleCategory {
  workReport('工作汇报'),
  pendingApproval('待确认'),
  reminder('待办提醒'),
  care('计划关心');

  const ExternalBubbleCategory(this.label);
  final String label;

  String eyebrowAt(DateTime at) {
    final String hh = at.hour.toString().padLeft(2, '0');
    final String mm = at.minute.toString().padLeft(2, '0');
    return '$label · $hh:$mm';
  }
}

ExternalBubbleCategory? externalBubbleCategoryFor(
  PartnerReply reply, {
  bool userInitiated = false,
}) {
  if (!reply.ok || reply.silent || reply.cancelled || reply.hiddenReply) {
    return null;
  }
  if (reply.proposalIds.isNotEmpty) return ExternalBubbleCategory.pendingApproval;
  if (userInitiated) return null;
  return switch (reply.origin) {
    PartnerReplyOrigin.approvalRequest => ExternalBubbleCategory.pendingApproval,
    PartnerReplyOrigin.workReport => ExternalBubbleCategory.workReport,
    PartnerReplyOrigin.ordinary =>
      reply.isReminderOnly ? ExternalBubbleCategory.reminder : null,
  };
}

/// 严格四路外部触达分发器（主对话落库与事件通知已在调用前无条件完成）。
Future<ExternalDeliveryRoute> deliverExternalMessage({
  required String text,
  List<String> emotions = const <String>[],
  required bool streamed,
  required MethodChannelPresentBridge? bridge,
  bool screenLockedOrOff = false,
  bool forceOverlayIfAvailable = false,
  bool hasPendingProposal = false,
  ExternalBubbleCategory? bubbleCategory,
  bool carePresentationCard = false,
  String? careDecisionId,
  int? carePlanVersion,
  String? careTaskId,
  String? careTaskTitle,
}) async {
  final PresenceCoordinator? coordinator =
      AppRuntimeContainer.instance.presenceCoordinator;
  final ExternalDeliveryRoute route = forceOverlayIfAvailable
      ? ExternalDeliveryRoute.overlayBubble
      : (coordinator?.resolveExternalDeliveryRoute(
              screenLockedOrOff: screenLockedOrOff,
            ) ??
            PresenceCoordinator.routeExternalDelivery(
              fullPageVisible: false,
              quickOverlayVisible: false,
              overlayMode: overlayPresenceController.value.mode,
              tempPeekActive: overlayPresenceController.value.tempPeekActive,
              screenLockedOrOff: screenLockedOrOff,
            ));

  switch (route) {
    case ExternalDeliveryRoute.inStreamOnly:
      return route;
    case ExternalDeliveryRoute.overlayBubble:
      bool deliveredOverlay = false;
      bool shownProven = false;
      try {
        if (streamed && bridge != null) {
          final bool settled = await bridge.composerStreamFinish(
            text,
            emotions: emotions,
          );
          if (settled) {
            shownProven = carePresentationCard || careDecisionId != null;
            return route;
          }
        }
        if (bridge != null) {
          final bool isCare =
              carePresentationCard ||
              (careDecisionId != null && careDecisionId.isNotEmpty);
          final ExternalBubbleCategory? category = isCare
              ? ExternalBubbleCategory.care
              : (hasPendingProposal
                    ? ExternalBubbleCategory.pendingApproval
                    : bubbleCategory);
          if (category == null) {
            await bridge.appendPartnerBubble(text, emotions: emotions);
            shownProven = true;
          } else {
            final String prefix = hasPendingProposal ? 'proposal' : 'reply';
            await bridge.showEnhancedBubble(
              EnhancedBubblePayload(
                bubbleId: '$prefix-${DateTime.now().microsecondsSinceEpoch}',
                category: isCare ? '计划关心' : category.label,
                text: text,
                emotions: emotions,
                important: isCare,
                taskId: careTaskId,
                actions: isCare
                    ? BubbleActionNormalizer.planDeviationActions(
                        taskId: careTaskId ?? '',
                        taskTitle: careTaskTitle ?? careTaskId ?? '',
                        decisionId: careDecisionId,
                        planVersion: carePlanVersion,
                      )
                    : (hasPendingProposal
                          ? const <BubbleActionButton>[
                              BubbleActionButton(
                                id: 'review',
                                label: '查看请求',
                                kind: BubbleActionKind.openFullPage,
                              ),
                              BubbleActionButton(
                                id: 'later',
                                label: '稍后查看',
                                kind: BubbleActionKind.dismiss,
                              ),
                            ]
                          : const <BubbleActionButton>[]),
              ),
            );
            shownProven = true;
          }
          deliveredOverlay = true;
        }
      } on PlatformException catch (error) {
        AppLogger.instance.w(
          '外部悬浮气泡投递跳过 code=${error.code}，回落系统通知',
          tag: LogTag.ui,
        );
      } on MissingPluginException {
        // 纯 Dart 单测环境无原生窗口。
      }
      if (!deliveredOverlay) {
        if (carePresentationCard ||
            (careDecisionId != null && careDecisionId.isNotEmpty)) {
          coordinator?.incrementUnread();
          return ExternalDeliveryRoute.unreadBadgeOnly;
        }
        try {
          await outreachPortForTools()?.sendNotification(
            title: PartnerCopy.name,
            body: text,
          );
        } catch (error) {
          AppLogger.instance.w(
            '悬浮气泡回落系统通知失败 type=${error.runtimeType}',
            tag: LogTag.ui,
          );
        }
      }
      if ((carePresentationCard ||
              (careDecisionId != null && careDecisionId.isNotEmpty)) &&
          !shownProven) {
        return ExternalDeliveryRoute.unreadBadgeOnly;
      }
      return route;
    case ExternalDeliveryRoute.unreadBadgeOnly:
      coordinator?.incrementUnread();
      return route;
    case ExternalDeliveryRoute.lockScreenOrNotification:
      try {
        await outreachPortForTools()?.sendNotification(
          title: PartnerCopy.name,
          body: text,
        );
      } catch (error) {
        AppLogger.instance.w(
          '锁屏/通知回落发送失败 type=${error.runtimeType}',
          tag: LogTag.ui,
        );
      }
      return route;
  }
}

/// 进程级回合落库完成触达兜底：快聊发完即关、切他页或退后台时均不丢回复触达。
Future<ExternalDeliveryRoute> dispatchPersistedTurnReachability(
  PersistedTurnNotice notice,
) async {
  final PresenceCoordinator? coordinator =
      AppRuntimeContainer.instance.presenceCoordinator;
  final bool screenLockedOrOff =
      AppRuntimeContainer.instance.observationRuntime?.keyguardLocked ?? false;
  final ExternalDeliveryRoute route =
      coordinator?.resolveExternalDeliveryRoute(
        screenLockedOrOff: screenLockedOrOff,
      ) ??
      PresenceCoordinator.routeExternalDelivery(
        fullPageVisible: false,
        quickOverlayVisible: false,
        overlayMode: overlayPresenceController.value.mode,
        tempPeekActive: overlayPresenceController.value.tempPeekActive,
        screenLockedOrOff: screenLockedOrOff,
      );
  if (!notice.userInitiated && notice.reply.isReminderOnly) {
    final InlineEmotionEncoding inline = InlineEmotionEncoder.encode(
      notice.displayText,
      pack: coordinator?.pack,
    );
    if (await consumeReminderReply(notice.reply, inline)) return route;
  }
  final List<CarePendingHandoff> careHandoffs =
      CareDeliveryHandoff.instance.takeForReply(notice.reply.replySeq);
  if (careHandoffs.isNotEmpty) {
    return deliverCareReplyExternally(
      reply: notice.reply,
      text: notice.displayText,
      handoffs: careHandoffs,
      bridge: boot.presentBridge,
      routeOverride: route,
      screenLockedOrOff: screenLockedOrOff,
    );
  }
  if (route == ExternalDeliveryRoute.inStreamOnly) {
    return route;
  }
  if (route == ExternalDeliveryRoute.unreadBadgeOnly) {
    coordinator?.incrementUnread();
    return route;
  }

  final ExternalBubbleCategory? bubbleCategory = externalBubbleCategoryFor(
    notice.reply,
    userInitiated: notice.userInitiated,
  );
  final String displayText = notice.reply.proposalIds.isNotEmpty &&
          notice.reply.finalText.trim().isEmpty && notice.reply.text.trim().isEmpty
      ? '有一项请求需要你在对话里确认。'
      : notice.displayText;
  AppLifecycleState? lifecycle;
  try {
    lifecycle = WidgetsBinding.instance.lifecycleState;
  } catch (_) {
    lifecycle = null;
  }
  final bool appInForeground =
      lifecycle == AppLifecycleState.resumed && !screenLockedOrOff;
  if (appInForeground) {
    // 应用前台他页（含内层压栈页）改弹伙伴说话卡·应用内态；提示条已整体退役。
    final bool shown = await SpeakCardHost.show(
      body: displayText,
      displayName: coordinator?.nameLine,
      eyebrow: bubbleCategory?.eyebrowAt(TestableClock.now().toLocal()),
    );
    if (shown) {
      return route;
    }
    AppLogger.instance.w('应用内说话卡未上屏，回落系统通知', tag: LogTag.ui);
  }

  final InlineEmotionEncoding inline = InlineEmotionEncoder.encode(
    displayText,
    pack: coordinator?.pack,
  );
  final ExternalDeliveryRoute delivered = await deliverExternalMessage(
    text: inline.text,
    emotions: inline.emotions,
    streamed: false,
    bridge: boot.presentBridge,
    hasPendingProposal: notice.reply.proposalIds.isNotEmpty,
    bubbleCategory: bubbleCategory,
    screenLockedOrOff: screenLockedOrOff,
  );
  dispatchEmotionIds(inline.markerIds);
  return delivered;
}

Future<ExternalDeliveryRoute> deliverCareReplyExternally({
  required PartnerReply reply,
  required String text,
  required List<CarePendingHandoff> handoffs,
  required MethodChannelPresentBridge? bridge,
  ExternalDeliveryRoute? routeOverride,
  bool screenLockedOrOff = false,
  List<String> emotions = const <String>[],
}) async {
  final PresenceCoordinator? coordinator =
      AppRuntimeContainer.instance.presenceCoordinator;
  final ExternalDeliveryRoute route = routeOverride ??
      coordinator?.resolveExternalDeliveryRoute(
        screenLockedOrOff: screenLockedOrOff,
      ) ??
      PresenceCoordinator.routeExternalDelivery(
        fullPageVisible: false,
        quickOverlayVisible: false,
        overlayMode: overlayPresenceController.value.mode,
        tempPeekActive: overlayPresenceController.value.tempPeekActive,
        screenLockedOrOff: screenLockedOrOff,
      );
  if (route == ExternalDeliveryRoute.inStreamOnly && !screenLockedOrOff) {
    CareDeliveryHandoff.instance.confirmAllHandoffs(
      handoffs,
      'in-stream-reply:${reply.replySeq}',
    );
    return route;
  }
  if (route == ExternalDeliveryRoute.unreadBadgeOnly || screenLockedOrOff) {
    coordinator?.incrementUnread();
    CareDeliveryHandoff.instance.restore(handoffs);
    return route;
  }
  final CarePendingHandoff primary = handoffs.first;
  final ExternalDeliveryRoute delivered = await deliverExternalMessage(
    text: text,
    emotions: emotions,
    streamed: false,
    bridge: bridge,
    screenLockedOrOff: screenLockedOrOff,
    carePresentationCard: true,
    careDecisionId: primary.decisionId,
    carePlanVersion: primary.planVersion,
    careTaskId: primary.occurrenceId,
    careTaskTitle: primary.occurrenceId,
  );
  if (delivered == ExternalDeliveryRoute.overlayBubble ||
      delivered == ExternalDeliveryRoute.inStreamOnly) {
    CareDeliveryHandoff.instance.confirmAllHandoffs(
      handoffs,
      'care-bubble:${primary.decisionId}',
    );
  } else {
    if (delivered != ExternalDeliveryRoute.unreadBadgeOnly) {
      coordinator?.incrementUnread();
    }
    CareDeliveryHandoff.instance.restore(handoffs);
  }
  return delivered;
}

/// 轻量层收件箱唤醒后的关怀回复出口（返回 true 表示已接管，不再走普通气泡分支）。
Future<bool> handleCareInboxReply(
  PartnerReply reply,
  MethodChannelPresentBridge? bridge,
) async {
  final CareDeliveryHandoff handoff = CareDeliveryHandoff.instance;
  if (reply.hiddenReply) {
    handoff.closeReply(reply.replySeq, 'hidden-reply');
    return false;
  }
  if (!handoff.hasForReply(reply.replySeq)) return false;
  final List<CarePendingHandoff> careHandoffs = handoff.takeForReply(
    reply.replySeq,
  );
  final InlineEmotionEncoding inline = InlineEmotionEncoder.encode(
    reply.text,
    pack: AppRuntimeContainer.instance.presenceCoordinator?.pack,
  );
  await deliverCareReplyExternally(
    reply: reply,
    text: inline.text,
    emotions: inline.emotions,
    handoffs: careHandoffs,
    bridge: bridge,
  );
  dispatchEmotionIds(inline.markerIds);
  return true;
}
