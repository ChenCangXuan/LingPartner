/// 任务详情页的执行步骤侧：把会话事件压成步骤行、读远程步骤、渲染时间轴一行。
///
/// 从 `worker_detail_page.dart` 拆出，页面只保留「上果」的结论与活目标板；
/// 对外符号与拆分前完全一致，调用点无需改动。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../remote/remote_session_port.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../worker/dsh_session_port.dart';
import '../worker/worker_step.dart';
import 'worker_list_widgets.dart' show formatWorkerClock;

/// 远程 Worker 的步骤分组标题。
const String kRemoteStepGroup = '远程执行';

/// 把 DSH 会话事件压成步骤行（§8.5.2 末段、§8.5.3）。
List<WorkerStep> workerStepsFromDshEvents(Iterable<DshEvent> events) {
  final List<WorkerStep> steps = <WorkerStep>[];
  final Map<String, int> callIndex = <String, int>{};
  final Set<int> seenSeqs = <int>{};

  void consume(DshEvent event) {
    if (event is SessionSnapshotEvent) {
      for (final SessionLogEvent inner in event.events) {
        consume(inner);
      }
      return;
    }
    if (event is! SessionLogEvent) return;
    if (event.seq >= 0 && !seenSeqs.add(event.seq)) return;
    if (event is ToolCallEvent) {
      final Map<String, Object?> arguments =
          event.decodedArguments ?? const <String, Object?>{};
      final String title = event.name == 'report_to_orchestrator'
          ? event.name
          : describeToolStep(event.name, arguments);
      callIndex[event.callId] = steps.length;
      steps.add(
        WorkerStep(
          group: kRemoteStepGroup,
          title: title,
          at: event.time.toLocal(),
        ),
      );
      return;
    }
    if (event is ToolResultEvent) {
      final int? index = callIndex[event.callId];
      if (index == null || index >= steps.length) return;
      final String? reason = event.failure?.reason;
      steps[index] = steps[index].copyWith(
        ok: !event.isError,
        detail: event.isError
            ? (reason == null || reason.trim().isEmpty ? '调用失败' : reason)
            : '调用完成',
      );
    }
  }

  for (final DshEvent event in events) {
    consume(event);
  }
  return List<WorkerStep>.unmodifiable(steps);
}

/// 从 DSH 会话事件流读一段步骤。
Future<List<WorkerStep>> loadRemoteWorkerSteps({
  required DshSessionTransport transport,
  required String sessionId,
  Duration settle = const Duration(milliseconds: 300),
  Duration limit = const Duration(seconds: 5),
}) {
  return _collectRemoteWorkerSteps(
    open: () => transport.watch(sessionId),
    settle: settle,
    limit: limit,
  );
}

/// 从远控端口读一段步骤。
Future<List<WorkerStep>> loadRemoteWorkerStepsFromPort({
  required RemoteSessionPort port,
  required String sessionId,
  Duration settle = const Duration(milliseconds: 300),
  Duration limit = const Duration(seconds: 5),
}) {
  return _collectRemoteWorkerSteps(
    open: () => port.watchFirstScreen(sessionId),
    settle: settle,
    limit: limit,
  );
}

Future<List<WorkerStep>> _collectRemoteWorkerSteps({
  required Stream<DshEvent> Function() open,
  required Duration settle,
  required Duration limit,
}) async {
  final List<DshEvent> events = <DshEvent>[];
  final Completer<List<WorkerStep>> completer = Completer<List<WorkerStep>>();
  Timer? settleTimer;
  Timer? limitTimer;
  StreamSubscription<DshEvent>? subscription;

  void finish() {
    if (completer.isCompleted) return;
    completer.complete(workerStepsFromDshEvents(events));
  }

  void onEvent(DshEvent event) {
    events.add(event);
    if (event is TurnEndedEvent) {
      finish();
      return;
    }
    settleTimer?.cancel();
    settleTimer = Timer(settle, finish);
  }

  limitTimer = Timer(limit, finish);
  try {
    subscription = open().listen(
      onEvent,
      onError: (Object error, StackTrace stack) => finish(),
      onDone: finish,
    );
  } on Object {
    finish();
  }
  final List<WorkerStep> steps = await completer.future;
  await subscription?.cancel();
  settleTimer?.cancel();
  limitTimer.cancel();
  return steps;
}

/// 一行时间轴步骤：左侧细竖线节点 + 标题 + 等宽时间戳 + 可选补充（§8.5.2 末段）。
class WorkerStepRow extends StatelessWidget {
  const WorkerStepRow({super.key, required this.step, this.isLast = true});

  final WorkerStep step;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String? detail = step.detail;
    final Color nodeColor = step.ok
        ? tokens.primary
        : Theme.of(context).colorScheme.error;

    return Stack(
      children: <Widget>[
        if (!isLast)
          Positioned(
            left: AppSpacing.s1_5 + AppSpacing.hairline,
            top: AppIconSize.sm,
            bottom: AppSpacing.none,
            width: PartnerTheme.guideLineWidth,
            child: ColoredBox(color: tokens.dividerLine),
          ),
        Padding(
          padding: EdgeInsets.only(
            bottom: isLast ? AppSpacing.xs : AppSpacing.md,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.half),
                child: Icon(
                  step.ok ? AppIcons.checkCircle : AppIcons.close,
                  size: AppIconSize.xs,
                  color: nodeColor,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            step.title,
                            style: TextStyle(
                              fontSize: PartnerTypography.bodySmall,
                              fontWeight: FontWeight.w500,
                              color: tokens.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Text(
                          formatWorkerClock(step.at.toLocal()),
                          style: PartnerTypography.monoNum(
                            tokens.textTertiary,
                            size: PartnerTypography.label,
                          ),
                        ),
                      ],
                    ),
                    if (detail != null && detail.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: AppSpacing.xs),
                        child: partnerRichMarkdownText(
                          context,
                          detail.trim(),
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            color: tokens.textTertiary,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
